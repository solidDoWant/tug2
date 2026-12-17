package main

import (
	"context"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// Heatmaps (map_heatmap) draw where things happen on a map over its floor
// plan. Everything comes from the stats database: the floor plan from the map's
// nav mesh (map_versions, map_nav_areas), the objectives and spawn zones a
// round was played with (objective_layouts), and the positions every kill, hit
// and explosion recorded. See stats_13_maps.sql.

const (
	heatmapStatementTimeout = 8 * time.Second
	heatmapDeadline         = 15 * time.Second
	// maxHeatEvents caps the rows read per kind of event; a longer window
	// draws the most recent ones and says so.
	maxHeatEvents = 200000
)

// heatEventKind is what an event is, from the players' side.
type heatEventKind uint8

const (
	// A bot killed by a human (an enemy kill).
	evBotKilled heatEventKind = iota
	// A human killed by a bot.
	evPlayerKilledByBot
	// A human's other deaths: team kills, suicides, the world.
	evPlayerDiedOther
	// A hit on a human that did not kill.
	evPlayerHit
	// A grenade, rocket or other explosive going off.
	evExplosion
	// A bot's death with no human on either side: a slay, a fall, fire,
	// another bot (recorded since issue #123).
	evBotDiedOther
)

// heatEvent is one kill, hit or explosion: where the victim (or the
// explosion) was, and where the killer was when there is one.
type heatEvent struct {
	Round   int64
	At      float64 // Unix seconds
	Kind    heatEventKind
	VX, VY  float32
	VZ      float32
	KX, KY  float32
	KZ      float32
	HasK    bool
	KHuman  bool   // the killer (or thrower) is a human
	Phase   int    // the objective under attack (control point), or -1 if unknown
	Counter bool   // during a counterattack
	What    string // the weapon of a kill, the explosive of an explosion (for playback labels)
}

type navArea struct {
	X0, Y0, X1, Y1 float32
	Z              float32 // mean of the four corners
}

type layoutObjective struct {
	CP      int
	Name    string
	Cache   bool
	X, Y, Z float32
	Zone    *[6]float32 // min x, y, z, max x, y, z
}

type layoutZone struct {
	CP       int
	Security bool
	Box      [6]float32
}

// heatData is everything one heatmap request draws from. It is read once and
// kept while the map's buttons are in use.
type heatData struct {
	Server, Map, Mode string
	From, To          time.Time
	Version           int
	MinX, MinY        float64
	MaxX, MaxY        float64
	MinZ, MaxZ        float64
	Areas             []navArea
	Events            []heatEvent
	Objectives        []layoutObjective
	Zones             []layoutZone
	// Phased is set when the mode plays its objectives in order (checkpoint),
	// so events have a phase.
	Phased bool
	// Candidates is set when the objectives are the possible locations the
	// mode chooses among each round (outpost, survival).
	Candidates bool
	Rounds     int
	// Truncated names the kinds of event cut at maxHeatEvents.
	Truncated []string
	// Filter describes a player or weapon filter, for the image's subtitle.
	Filter string
	// Phases is each round's completed objectives and counterattacks
	// (checkpoint only), for playback's "attacking" label.
	Phases objectiveRounds
	// Traces is each round's uploaded trace, when the query asked (rounds
	// without one are left out).
	Traces map[int64]traceObject
}

// heatQuery selects the events of one map.
type heatQuery struct {
	Map      string // as the user wrote it; matched against recorded maps
	Mode     string // game mode; empty for the map's most played one
	From, To time.Time
	Player   int64  // SteamID64; 0 for everyone
	Weapon   string // part of a weapon name; empty for all
	// An incident (issue #150): only these rounds, only these kills, only
	// kills of this kind (v_kills.kind: enemy, team_kill, suicide, world).
	// Kill IDs or a kind leave only kills: no hits, explosions or bots' other
	// deaths.
	Rounds   []int64
	Kills    []int64
	KillKind string
	// NoHits leaves out hits that didn't kill (playback doesn't draw them).
	NoHits bool
	// Traces asks for the rounds' uploaded trace objects (playback's
	// movement), for at most maxTraceRounds rounds.
	Traces bool
}

// maxTraceRounds is the most rounds whose traces playback reads.
const maxTraceRounds = 10

// traceObject is one round's trace in the trace bucket.
type traceObject struct {
	Key   string
	Bytes int64
}

// killsOnly is set when the query picks kills (by ID or kind), so the other
// kinds of event are left out.
func (q heatQuery) killsOnly() bool { return len(q.Kills) > 0 || q.KillKind != "" }

// heatKillKinds are the kinds a kill_kind filter takes (stats_kill_kind).
var heatKillKinds = []string{"enemy", "team_kill", "suicide", "world"}

var errNoFloorPlans = errors.New("map floor plans aren't recorded on this server yet")

// matchMapName picks the recorded map a user means: an exact name (any case),
// then the only one containing what they wrote, then the only one whose
// letters and digits contain it.
func matchMapName(query string, maps []string) (string, error) {
	q := strings.ToLower(strings.TrimSpace(query))
	if q == "" {
		return "", errors.New("name a map")
	}
	for _, m := range maps {
		if strings.ToLower(m) == q {
			return m, nil
		}
	}
	squash := func(s string) string {
		return strings.Map(func(r rune) rune {
			if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
				return r
			}
			return -1
		}, strings.ToLower(s))
	}
	for _, match := range []func(string) bool{
		func(m string) bool { return strings.HasPrefix(strings.ToLower(m), q) },
		func(m string) bool { return strings.Contains(strings.ToLower(m), q) },
		func(m string) bool { return strings.Contains(squash(m), squash(q)) },
	} {
		var found []string
		for _, m := range maps {
			if match(m) {
				found = append(found, m)
			}
		}
		// Prefer the coop version of a map when there is exactly one.
		if len(found) > 1 {
			var coop []string
			for _, m := range found {
				if strings.Contains(strings.ToLower(m), "coop") {
					coop = append(coop, m)
				}
			}
			if len(coop) == 1 {
				return coop[0], nil
			}
		}
		switch {
		case len(found) == 1:
			return found[0], nil
		case len(found) > 1:
			slices.Sort(found)
			if len(found) > 8 {
				found = append(found[:8], "...")
			}
			return "", fmt.Errorf("%q matches several maps: %s; say which", query, strings.Join(found, ", "))
		}
	}
	return "", fmt.Errorf("no floor plan is recorded for a map called %q; recorded maps include %s", query, sampleMaps(maps))
}

func sampleMaps(maps []string) string {
	s := slices.Clone(maps)
	slices.Sort(s)
	if len(s) > 12 {
		return strings.Join(s[:12], ", ") + " and more"
	}
	if len(s) == 0 {
		return "none yet (a map's floor plan is recorded the first time it loads)"
	}
	return strings.Join(s, ", ")
}

// objectiveRounds is what a round's phases come from: the objectives it
// completed, in order, and its counterattacks.
type objectiveRounds map[int64]*roundPhases

type roundPhases struct {
	done     []phaseMark // completions, by time
	counters []counterSpan
}

type phaseMark struct {
	At float64
	CP int
}

type counterSpan struct {
	From, To float64
	CP       int
}

// phaseAt is the objective under attack at t (0 before the first completes)
// and whether a counterattack was on.
func (r *roundPhases) phaseAt(t float64) (int, bool) {
	if r == nil {
		return -1, false
	}
	for _, c := range r.counters {
		if t >= c.From && t <= c.To {
			return c.CP, true
		}
	}
	phase := 0
	for _, d := range r.done {
		if d.At > t {
			break
		}
		phase = d.CP + 1
	}
	return phase, false
}

// assignPhases sets each event's phase from its round's objective events.
func assignPhases(events []heatEvent, rounds objectiveRounds) {
	for _, r := range rounds {
		sort.Slice(r.done, func(i, j int) bool { return r.done[i].At < r.done[j].At })
	}
	for i := range events {
		events[i].Phase, events[i].Counter = rounds[events[i].Round].phaseAt(events[i].At)
	}
}

// HeatmapData reads one map's floor plan, objectives and events.
func (d *PostgresStatsDB) HeatmapData(ctx context.Context, schema string, q heatQuery) (*heatData, error) {
	var out *heatData
	err := d.inReadOnlyTxFor(ctx, schema, heatmapStatementTimeout, heatmapDeadline, func(ctx context.Context, tx pgx.Tx) error {
		var err error
		out, err = loadHeatData(ctx, tx, q)
		return err
	})
	if err != nil {
		if isQueryError(err) {
			return nil, fmt.Errorf("reading the map: %w", describeQueryError(err))
		}
		return nil, err
	}
	return out, nil
}

func loadHeatData(ctx context.Context, tx pgx.Tx, q heatQuery) (*heatData, error) {
	var have, haveExplosions, haveHits bool
	if err := tx.QueryRow(ctx, `SELECT to_regclass('map_versions') IS NOT NULL AND to_regclass('objective_layouts') IS NOT NULL,
		to_regclass('explosions') IS NOT NULL, to_regclass('hits') IS NOT NULL`).Scan(&have, &haveExplosions, &haveHits); err != nil {
		return nil, err
	}
	if !have {
		return nil, errNoFloorPlans
	}

	var maps []string
	rows, err := tx.Query(ctx, `SELECT DISTINCT map_name FROM map_versions`)
	if err != nil {
		return nil, err
	}
	maps, err = pgx.CollectRows(rows, pgx.RowTo[string])
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(q.Map) == "" && (len(q.Rounds) > 0 || len(q.Kills) > 0) {
		if q.Map, q.Mode, err = incidentMap(ctx, tx, q, maps); err != nil {
			return nil, err
		}
	}
	name, err := matchMapName(q.Map, maps)
	if err != nil {
		return nil, err
	}
	d := &heatData{Map: name, From: q.From, To: q.To, Mode: q.Mode}

	if d.Mode == "" {
		// The mode the map was played in most in the window, else ever.
		err = tx.QueryRow(ctx, `SELECT game_mode FROM map_runs WHERE map_name = $1 GROUP BY game_mode
			ORDER BY count(*) FILTER (WHERE started_at >= $2 AND started_at < $3) DESC, count(*) DESC, game_mode
			LIMIT 1`, name, q.From, q.To).Scan(&d.Mode)
		if errors.Is(err, pgx.ErrNoRows) {
			d.Mode = "checkpoint"
		} else if err != nil {
			return nil, err
		}
	}
	d.Phased = d.Mode == "checkpoint"
	d.Candidates = d.Mode == "outpost" || d.Mode == "survival"

	// The floor plan the window's games were played on, else the latest.
	err = tx.QueryRow(ctx, `SELECT COALESCE(
			(SELECT map_version_id FROM map_runs WHERE map_name = $1 AND map_version_id IS NOT NULL AND started_at < $3
			 ORDER BY (started_at >= $2) DESC, started_at DESC LIMIT 1),
			(SELECT map_version_id FROM map_versions WHERE map_name = $1 ORDER BY recorded_at DESC LIMIT 1))`,
		name, q.From, q.To).Scan(&d.Version)
	if err != nil {
		return nil, err
	}
	if err := tx.QueryRow(ctx, `SELECT min_x, min_y, max_x, max_y, min_z, max_z FROM map_versions WHERE map_version_id = $1`,
		d.Version).Scan(&d.MinX, &d.MinY, &d.MaxX, &d.MaxY, &d.MinZ, &d.MaxZ); err != nil {
		return nil, err
	}
	rows, err = tx.Query(ctx, `SELECT nw_x, nw_y, se_x, se_y, (nw_z + se_z + ne_z + sw_z) / 4 FROM map_nav_areas WHERE map_version_id = $1`, d.Version)
	if err != nil {
		return nil, err
	}
	d.Areas, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (navArea, error) {
		var a navArea
		err := r.Scan(&a.X0, &a.Y0, &a.X1, &a.Y1, &a.Z)
		return a, err
	})
	if err != nil {
		return nil, err
	}

	if q.Player != 0 {
		var player string
		if err := tx.QueryRow(ctx, `SELECT name FROM name_changes WHERE steam_id = $1 ORDER BY changed_at DESC LIMIT 1`, q.Player).Scan(&player); err == nil {
			d.Filter = player
		} else {
			d.Filter = "one player"
		}
	}
	if q.Weapon != "" {
		if d.Filter != "" {
			d.Filter += ", "
		}
		d.Filter += q.Weapon
	}
	for _, part := range incidentFilter(q) {
		if d.Filter != "" {
			d.Filter += ", "
		}
		d.Filter += part
	}
	rounds, killIDs := q.Rounds, q.Kills
	if rounds == nil {
		rounds = []int64{}
	}
	if killIDs == nil {
		killIDs = []int64{}
	}

	// Kills with a human on either side; positions are recorded for every kill
	// since positions were added. Bots' deaths with no human come after, capped
	// on their own so they never crowd out the players' kills.
	args := []any{name, d.Mode, q.From, q.To, q.Player, q.Weapon, maxHeatEvents + 1, rounds}
	// Only the incident's rounds, when it names any ($8).
	const inRounds = ` AND (cardinality($8::bigint[]) = 0 OR %[1]s.round_id = ANY($8::bigint[]))`
	const scope = `JOIN rounds r USING (round_id) JOIN map_runs m USING (map_run_id)
		WHERE m.map_name = $1 AND m.game_mode = $2`
	rows, err = tx.Query(ctx, `SELECT k.round_id, extract(epoch FROM k.killed_at)::float8, k.victim_x, k.victim_y, k.victim_z,
			k.attacker_x, k.attacker_y, k.attacker_z, k.victim_steam_id IS NOT NULL, k.attacker_steam_id IS NOT NULL,
			k.attacker_bot_name IS NOT NULL, k.victim_team IS NOT DISTINCT FROM k.attacker_team, COALESCE(k.weapon_name, '')
		FROM kills k `+scope+` AND k.killed_at >= $3 AND k.killed_at < $4 AND k.victim_x IS NOT NULL
		  AND num_nonnulls(k.victim_steam_id, k.attacker_steam_id) > 0
		  AND ($5::bigint = 0 OR k.attacker_steam_id = $5::bigint OR k.victim_steam_id = $5::bigint)
		  AND ($6::text = '' OR k.weapon_name ILIKE '%' || $6::text || '%')`+fmt.Sprintf(inRounds, "k")+`
		  AND (cardinality($9::bigint[]) = 0 OR k.kill_id = ANY($9::bigint[]))
		  AND ($10::text = '' OR stats_kill_kind(k.attacker_steam_id, k.attacker_bot_name, k.victim_steam_id, k.attacker_team, k.victim_team) = $10::text)
		ORDER BY k.killed_at DESC LIMIT $7::int`, append(args, killIDs, q.KillKind)...)
	if err != nil {
		return nil, err
	}
	kills, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (heatEvent, error) {
		var e heatEvent
		var kx, ky, kz *float32
		var victimHuman, attackerHuman, attackerBot, sameTeam bool
		if err := r.Scan(&e.Round, &e.At, &e.VX, &e.VY, &e.VZ, &kx, &ky, &kz, &victimHuman, &attackerHuman, &attackerBot, &sameTeam, &e.What); err != nil {
			return e, err
		}
		if kx != nil && ky != nil && kz != nil {
			e.KX, e.KY, e.KZ, e.HasK = *kx, *ky, *kz, true
		}
		e.KHuman = attackerHuman
		switch {
		case victimHuman && attackerBot:
			e.Kind = evPlayerKilledByBot
		case victimHuman:
			e.Kind = evPlayerDiedOther
		case attackerHuman && !sameTeam:
			e.Kind = evBotKilled
		default:
			e.Kind = 255 // a bot team kill by a human, or the like: not drawn
		}
		return e, nil
	})
	if err != nil {
		return nil, err
	}
	if len(kills) > maxHeatEvents {
		kills, d.Truncated = kills[:maxHeatEvents], append(d.Truncated, "kills")
	}
	d.Events = append(d.Events, kills...)

	// A player filter leaves none of these: no player is involved.
	if q.Player == 0 && !q.killsOnly() {
		rows, err = tx.Query(ctx, `SELECT k.round_id, extract(epoch FROM k.killed_at)::float8, k.victim_x, k.victim_y, k.victim_z
			FROM kills k `+scope+` AND k.killed_at >= $3 AND k.killed_at < $4 AND k.victim_x IS NOT NULL
			  AND k.victim_bot_name IS NOT NULL AND k.attacker_steam_id IS NULL
			  AND ($5::text = '' OR k.weapon_name ILIKE '%' || $5::text || '%')
			  AND (cardinality($7::bigint[]) = 0 OR k.round_id = ANY($7::bigint[]))
			ORDER BY k.killed_at DESC LIMIT $6::int`, name, d.Mode, q.From, q.To, q.Weapon, maxHeatEvents+1, rounds)
		if err != nil {
			return nil, err
		}
		other, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (heatEvent, error) {
			e := heatEvent{Kind: evBotDiedOther}
			return e, r.Scan(&e.Round, &e.At, &e.VX, &e.VY, &e.VZ)
		})
		if err != nil {
			return nil, err
		}
		if len(other) > maxHeatEvents {
			other, d.Truncated = other[:maxHeatEvents], append(d.Truncated, "bots' other deaths")
		}
		d.Events = append(d.Events, other...)
	}

	if haveHits && !q.killsOnly() && !q.NoHits {
		rows, err = tx.Query(ctx, `SELECT h.round_id, extract(epoch FROM h.hit_at)::float8, h.victim_x, h.victim_y, h.victim_z,
				h.attacker_x, h.attacker_y, h.attacker_z, h.attacker_steam_id IS NOT NULL
			FROM hits h `+scope+` AND h.hit_at >= $3 AND h.hit_at < $4 AND h.victim_steam_id IS NOT NULL AND h.victim_x IS NOT NULL
			  AND ($5::bigint = 0 OR h.attacker_steam_id = $5::bigint OR h.victim_steam_id = $5::bigint)
			  AND ($6::text = '' OR h.weapon_name ILIKE '%' || $6::text || '%')`+fmt.Sprintf(inRounds, "h")+`
			ORDER BY h.hit_at DESC LIMIT $7::int`, args...)
		if err != nil {
			return nil, err
		}
		hits, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (heatEvent, error) {
			e := heatEvent{Kind: evPlayerHit}
			var kx, ky, kz *float32
			if err := r.Scan(&e.Round, &e.At, &e.VX, &e.VY, &e.VZ, &kx, &ky, &kz, &e.KHuman); err != nil {
				return e, err
			}
			if kx != nil && ky != nil && kz != nil {
				e.KX, e.KY, e.KZ, e.HasK = *kx, *ky, *kz, true
			}
			return e, nil
		})
		if err != nil {
			return nil, err
		}
		if len(hits) > maxHeatEvents {
			hits, d.Truncated = hits[:maxHeatEvents], append(d.Truncated, "hits")
		}
		d.Events = append(d.Events, hits...)
	}

	if haveExplosions && !q.killsOnly() {
		rows, err = tx.Query(ctx, `SELECT x.round_id, extract(epoch FROM x.exploded_at)::float8, x.x, x.y, x.z, x.thrower_steam_id IS NOT NULL,
				COALESCE(x.explosive, '')
			FROM explosions x `+scope+` AND x.exploded_at >= $3 AND x.exploded_at < $4
			  AND ($5::bigint = 0 OR x.thrower_steam_id = $5::bigint)
			  AND ($6::text = '' OR x.explosive ILIKE '%' || $6::text || '%')`+fmt.Sprintf(inRounds, "x")+`
			ORDER BY x.exploded_at DESC LIMIT $7::int`, args...)
		if err != nil {
			return nil, err
		}
		exps, err := pgx.CollectRows(rows, func(r pgx.CollectableRow) (heatEvent, error) {
			e := heatEvent{Kind: evExplosion}
			err := r.Scan(&e.Round, &e.At, &e.VX, &e.VY, &e.VZ, &e.KHuman, &e.What)
			return e, err
		})
		if err != nil {
			return nil, err
		}
		if len(exps) > maxHeatEvents {
			exps, d.Truncated = exps[:maxHeatEvents], append(d.Truncated, "explosions")
		}
		d.Events = append(d.Events, exps...)
	}

	// The objectives: the layout the window's latest game used, else the latest
	// recorded for the map and mode (recorded at map load, so a map can have
	// one before anyone has played it).
	var layout *int
	err = tx.QueryRow(ctx, `SELECT COALESCE(
			(SELECT objective_layout_id FROM map_runs WHERE map_name = $1 AND game_mode = $2 AND objective_layout_id IS NOT NULL
			 AND started_at < $4 ORDER BY (started_at >= $3) DESC, started_at DESC LIMIT 1),
			(SELECT objective_layout_id FROM objective_layouts WHERE map_name = $1 AND game_mode = $2 ORDER BY recorded_at DESC, objective_layout_id DESC LIMIT 1))`,
		name, d.Mode, q.From, q.To).Scan(&layout)
	if err != nil {
		return nil, err
	}
	if layout != nil {
		rows, err = tx.Query(ctx, `SELECT control_point, COALESCE(name, ''), kind = 'cache', x, y, z,
				zone_min_x, zone_min_y, zone_min_z, zone_max_x, zone_max_y, zone_max_z
			FROM layout_objectives WHERE objective_layout_id = $1 ORDER BY control_point`, *layout)
		if err != nil {
			return nil, err
		}
		d.Objectives, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (layoutObjective, error) {
			var o layoutObjective
			var z [6]*float32
			if err := r.Scan(&o.CP, &o.Name, &o.Cache, &o.X, &o.Y, &o.Z, &z[0], &z[1], &z[2], &z[3], &z[4], &z[5]); err != nil {
				return o, err
			}
			if z[0] != nil && z[1] != nil && z[2] != nil && z[3] != nil && z[4] != nil && z[5] != nil {
				o.Zone = &[6]float32{*z[0], *z[1], *z[2], *z[3], *z[4], *z[5]}
			}
			return o, nil
		})
		if err != nil {
			return nil, err
		}
		rows, err = tx.Query(ctx, `SELECT control_point, team = 'security', min_x, min_y, min_z, max_x, max_y, max_z
			FROM layout_spawn_zones WHERE objective_layout_id = $1 ORDER BY control_point, team, zone`, *layout)
		if err != nil {
			return nil, err
		}
		d.Zones, err = pgx.CollectRows(rows, func(r pgx.CollectableRow) (layoutZone, error) {
			var z layoutZone
			err := r.Scan(&z.CP, &z.Security, &z.Box[0], &z.Box[1], &z.Box[2], &z.Box[3], &z.Box[4], &z.Box[5])
			return z, err
		})
		if err != nil {
			return nil, err
		}
	}

	// Phases: each round's completed objectives and counterattacks.
	roundIDs := map[int64]bool{}
	for _, e := range d.Events {
		roundIDs[e.Round] = true
	}
	d.Rounds = len(roundIDs)
	if d.Phased && len(roundIDs) > 0 {
		ids := make([]int64, 0, len(roundIDs))
		for id := range roundIDs {
			ids = append(ids, id)
		}
		phases := objectiveRounds{}
		for _, id := range ids {
			phases[id] = &roundPhases{}
		}
		rows, err = tx.Query(ctx, `SELECT round_id, extract(epoch FROM at)::float8, control_point FROM objective_events
			WHERE round_id = ANY($1) AND kind IN ('captured', 'cache_destroyed') AND control_point IS NOT NULL`, ids)
		if err != nil {
			return nil, err
		}
		var round int64
		var at float64
		var cp int
		if _, err := pgx.ForEachRow(rows, []any{&round, &at, &cp}, func() error {
			phases[round].done = append(phases[round].done, phaseMark{at, cp})
			return nil
		}); err != nil {
			return nil, err
		}
		var to *float64
		rows, err = tx.Query(ctx, `SELECT round_id, extract(epoch FROM started_at)::float8, extract(epoch FROM ended_at)::float8, control_point
			FROM counterattacks WHERE round_id = ANY($1)`, ids)
		if err != nil {
			return nil, err
		}
		if _, err := pgx.ForEachRow(rows, []any{&round, &at, &to, &cp}, func() error {
			end := at + 600
			if to != nil {
				end = *to
			}
			phases[round].counters = append(phases[round].counters, counterSpan{at, end, cp})
			return nil
		}); err != nil {
			return nil, err
		}
		assignPhases(d.Events, phases)
		d.Phases = phases
	} else {
		for i := range d.Events {
			d.Events[i].Phase = -1
		}
	}

	// The rounds' traces: the rounds asked for, else those with events.
	if q.Traces {
		ids := append([]int64(nil), q.Rounds...)
		if len(ids) == 0 {
			for id := range roundIDs {
				ids = append(ids, id)
			}
		}
		if len(ids) > 0 && len(ids) <= maxTraceRounds {
			rows, err = tx.Query(ctx, `SELECT round_id, json_key, json_bytes FROM trace_rounds
				WHERE round_id = ANY($1) AND json_key IS NOT NULL`, ids)
			if err != nil {
				return nil, err
			}
			d.Traces = map[int64]traceObject{}
			var round int64
			var o traceObject
			if _, err := pgx.ForEachRow(rows, []any{&round, &o.Key, &o.Bytes}, func() error {
				d.Traces[round] = o
				return nil
			}); err != nil {
				return nil, err
			}
		}
	}
	return d, nil
}

// incidentMap is the map (and mode) the given rounds and kills were played
// on, for a request that names them but no map. They must all be one map with
// a recorded floor plan.
func incidentMap(ctx context.Context, tx pgx.Tx, q heatQuery, maps []string) (string, string, error) {
	rounds, kills := q.Rounds, q.Kills
	if rounds == nil {
		rounds = []int64{}
	}
	if kills == nil {
		kills = []int64{}
	}
	rows, err := tx.Query(ctx, `SELECT DISTINCT m.map_name, m.game_mode FROM rounds r JOIN map_runs m USING (map_run_id)
		WHERE r.round_id = ANY($1::bigint[]) OR r.round_id IN (SELECT round_id FROM kills WHERE kill_id = ANY($2::bigint[]))
		ORDER BY 1, 2`, rounds, kills)
	if err != nil {
		return "", "", err
	}
	type mapMode struct{ Map, Mode string }
	found, err := pgx.CollectRows(rows, pgx.RowToStructByPos[mapMode])
	if err != nil {
		return "", "", err
	}
	switch {
	case len(found) == 0:
		return "", "", errors.New("no recorded round or kill has those IDs")
	case len(found) > 1:
		names := make([]string, len(found))
		for i, f := range found {
			names[i] = f.Map + " (" + f.Mode + ")"
		}
		return "", "", fmt.Errorf("those rounds and kills were on more than one map (%s); ask for one map at a time", strings.Join(names, ", "))
	}
	if !slices.Contains(maps, found[0].Map) {
		return "", "", fmt.Errorf("no floor plan is recorded for %s, where those were played", found[0].Map)
	}
	mode := q.Mode
	if mode == "" {
		mode = found[0].Mode
	}
	return found[0].Map, mode, nil
}

// incidentFilter describes an incident filter for the image's subtitle.
func incidentFilter(q heatQuery) []string {
	var out []string
	idList := func(what string, ids []int64) string {
		if len(ids) == 1 {
			return fmt.Sprintf("%s %d", what, ids[0])
		}
		parts := make([]string, 0, 4)
		for i, id := range ids {
			if i == 3 {
				parts = append(parts, fmt.Sprintf("+%d more", len(ids)-3))
				break
			}
			parts = append(parts, strconv.FormatInt(id, 10))
		}
		return what + "s " + strings.Join(parts, ", ")
	}
	if len(q.Rounds) > 0 {
		out = append(out, idList("round", q.Rounds))
	}
	if len(q.Kills) > 0 {
		out = append(out, idList("kill", q.Kills))
	}
	if q.KillKind != "" {
		out = append(out, strings.ReplaceAll(q.KillKind, "_", " ")+"s")
	}
	return out
}
