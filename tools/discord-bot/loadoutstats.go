package main

import (
	"context"
	"fmt"
	"log/slog"
	"math"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
)

// What suggest_loadout learns from play (issue #27): how lives carrying an
// item went, from gg2_stats2's per-spawn loadouts (spawns, spawn_items,
// spawn_upgrades) and the event tables. The model built from it is in
// loadoutmodel.go.
//
// A life is a spawn until the player's death, their next spawn or the round's
// end. Each life gets six measures (lifeMetrics): enemy kills, seconds alive,
// damage to enemies, objective captures it took part in, revives and heals it
// gave, and team kills. Each is divided by that player's own average over the
// window, with a little smoothing so a zero average isn't a division by zero.
// Those ratios, the "lifts", average 1 for every player, so a good player's
// favourite gun gets no credit for the player.
//
// Lives are weighted by age (half the weight every loadoutHalfLifeDays), and
// an item's lives only count from when it was last changed: a life's item is
// left out if the item's theater row in that life's version differs from the
// current version's (cost, slot, rate of fire, magazine...).
//
// Everything is summed at four scopes per mode: the whole mode, each class,
// each class on maps of one engagement range (close, medium or long, from the
// median distance of player kills on the map), and each class on each map.
// For the joint model the query also sums, per scope, the weight of lives
// carrying each pair of items.
//
// Only lives on the mode's player team with a known class count, in rounds
// that ended. A scope with fewer than minStatPlayers players counts as no
// data, so nothing is learned from, or shown about, one or two people's
// loadouts.

const (
	loadoutStatsDays    = 120
	loadoutHalfLifeDays = 60.0
	// Players with fewer lives than this have no meaningful average; their
	// lives are left out.
	minPlayerLives = 5
	minStatPlayers = 3
	// minRangeKills is how many player kills a map needs for its range.
	minRangeKills = 20

	// The query reads every spawn and event of the window, so it gets longer
	// than the model's queries, and its result is cached.
	loadoutStatsStatementTimeout = 20 * time.Second
	loadoutStatsDeadline         = 30 * time.Second
	loadoutStatsTTL              = time.Hour
)

// The per-life measures, in the order the query returns them.
const (
	mKills = iota
	mSurvival
	mDamage
	mObjectives
	mTeamwork
	mTeamKills
	nMetrics
)

var metricNames = [nMetrics]string{"kills", "survival", "damage", "objectives", "teamwork", "team_kills"}

// Engagement ranges, by a map's median player kill distance in metres.
const (
	closeRangeMetres = 10.0
	longRangeMetres  = 20.0
)

// statKey is a scope: lower case, "" for any. A Map scope always has its Range.
type statKey struct{ Class, Range, Map string }

// lifeStat sums one scope's lives (or the lives carrying one item there).
type lifeStat struct {
	Lives, Players int
	// W is the summed age weight; Y the weighted sums of each lift; Q the
	// weighted sums of each (lift - 1)^2.
	W    float64
	Y, Q [nMetrics]float64
}

func (s lifeStat) minus(o lifeStat) lifeStat {
	out := lifeStat{Lives: s.Lives - o.Lives, W: s.W - o.W}
	for m := range nMetrics {
		out.Y[m] = s.Y[m] - o.Y[m]
		out.Q[m] = s.Q[m] - o.Q[m]
	}
	return out
}

// mean is the weighted mean lift of each measure.
func (s lifeStat) mean() (out [nMetrics]float64) {
	for m := range nMetrics {
		out[m] = 1
		if s.W > 0 {
			out[m] = s.Y[m] / s.W
		}
	}
	return out
}

type upgradeKey struct{ Weapon, Upgrade string }

// pairKey is two items, A < B.
type pairKey struct{ A, B string }

func newPairKey(a, b string) pairKey {
	if b < a {
		a, b = b, a
	}
	return pairKey{a, b}
}

type scopeStats struct {
	Totals   lifeStat
	Items    map[string]lifeStat
	Upgrades map[upgradeKey]lifeStat
	// Pairs is the summed weight of lives carrying both weapons or gear items.
	Pairs map[pairKey]float64
}

// mapInfo is a map's engagement range.
type mapInfo struct {
	Range       string
	MedianKillM float64
	Kills       int
}

// loadoutStats is one server's stats for one mode.
type loadoutStats struct {
	From, To time.Time
	Scopes   map[statKey]*scopeStats
	Maps     map[string]mapInfo

	mu     sync.Mutex
	models map[string]*itemModel // fitted models by chain, see loadoutmodel.go
}

func newLoadoutStats(from, to time.Time) *loadoutStats {
	return &loadoutStats{From: from, To: to, Scopes: map[statKey]*scopeStats{}, Maps: map[string]mapInfo{}, models: map[string]*itemModel{}}
}

func (s *loadoutStats) scope(k statKey) *scopeStats {
	sc := s.Scopes[k]
	if sc == nil {
		sc = &scopeStats{Items: map[string]lifeStat{}, Upgrades: map[upgradeKey]lifeStat{}, Pairs: map[pairKey]float64{}}
		s.Scopes[k] = sc
	}
	return sc
}

// get returns a scope's stats, or empty ones.
func (s *loadoutStats) get(k statKey) *scopeStats {
	if s == nil {
		return &scopeStats{}
	}
	if sc := s.Scopes[k]; sc != nil {
		return sc
	}
	return &scopeStats{}
}

// maps lists the maps with lives in the mode, sorted.
func (s *loadoutStats) maps() []string {
	set := map[string]bool{}
	for k := range s.Scopes {
		if k.Map != "" {
			set[k.Map] = true
		}
	}
	return sortedKeys(set)
}

// findMap matches a map by name, whole or in part, among maps with lives or a
// range. "" with no error when nothing matches: a map with no lives yet is
// still a fine request.
func (s *loadoutStats) findMap(query string) (string, error) {
	q := strings.ToLower(strings.TrimSpace(query))
	set := map[string]bool{}
	for _, m := range s.maps() {
		set[m] = true
	}
	for m := range s.Maps {
		set[m] = true
	}
	maps := sortedKeys(set)
	if slices.Contains(maps, q) {
		return q, nil
	}
	var matches []string
	for _, m := range maps {
		if strings.Contains(m, q) {
			matches = append(matches, m)
		}
	}
	switch len(matches) {
	case 0:
		return "", nil
	case 1:
		return matches[0], nil
	}
	return "", fmt.Errorf("map %q matches %s; which one?", query, strings.Join(matches, ", "))
}

func rangeOf(medianMetres float64) string {
	switch {
	case medianMetres < closeRangeMetres:
		return "close"
	case medianMetres > longRangeMetres:
		return "long"
	}
	return "medium"
}

// ---------------------------------------------------------------------------
// SQL
// ---------------------------------------------------------------------------

// loadoutLivesSQL defines the lives and their lifts. $1 mode, $2 team, $3 from,
// $4 to, $5 half-life days, $6 the current theater version (NULL: no item
// history is dropped). %[1]s is the upgrade CTE, empty without spawn_upgrades.
const loadoutLivesSQL = `
WITH r AS (
    SELECT r.round_id, r.ended_at, lower(m.map_name) AS map_name, m.theater_version_id
    FROM rounds r JOIN map_runs m ON m.map_run_id = r.map_run_id
    WHERE m.game_mode = $1 AND r.ended_at IS NOT NULL AND r.started_at >= $3 AND r.started_at < $4
), ranges AS (
    SELECT r.map_name, count(*) AS kills,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY sqrt((k.attacker_x - k.victim_x)^2 + (k.attacker_y - k.victim_y)^2 + (k.attacker_z - k.victim_z)^2) * 0.0254) AS median_m
    FROM kills k JOIN r USING (round_id)
    WHERE k.attacker_steam_id IS NOT NULL AND k.attacker_team IS DISTINCT FROM k.victim_team AND k.attacker_x IS NOT NULL AND k.victim_x IS NOT NULL
    GROUP BY r.map_name
), ev AS (
    SELECT s.round_id, s.steam_id, s.spawned_at AS t, 0 AS kind, s.spawn_id, 0::float8 AS val FROM spawns s JOIN r USING (round_id)
    UNION ALL
    SELECT k.round_id, k.attacker_steam_id, k.killed_at, 1, NULL, COALESCE(k.damage, 0) FROM kills k JOIN r USING (round_id)
    WHERE k.attacker_steam_id IS NOT NULL AND k.attacker_steam_id IS DISTINCT FROM k.victim_steam_id AND k.attacker_team IS DISTINCT FROM k.victim_team
    UNION ALL
    SELECT k.round_id, k.victim_steam_id, k.killed_at, 2, NULL, 0 FROM kills k JOIN r USING (round_id) WHERE k.victim_steam_id IS NOT NULL
    UNION ALL
    SELECT h.round_id, h.attacker_steam_id, h.hit_at, 3, NULL, h.damage FROM hits h JOIN r USING (round_id)
    WHERE h.attacker_steam_id IS NOT NULL AND h.attacker_team IS DISTINCT FROM h.victim_team
    UNION ALL
    SELECT e.round_id, p.steam_id, e.at, 4, NULL, 0 FROM objective_participants p JOIN objective_events e USING (objective_event_id) JOIN r USING (round_id)
    UNION ALL
    SELECT v.round_id, v.reviver_steam_id, v.revived_at, 5, NULL, 0 FROM revives v JOIN r USING (round_id)
    UNION ALL
    SELECT hl.round_id, hl.healer_steam_id, hl.ended_at, 5, NULL, 0 FROM heals hl JOIN r USING (round_id) WHERE hl.healer_steam_id <> hl.patient_steam_id
    UNION ALL
    SELECT k.round_id, k.attacker_steam_id, k.killed_at, 6, NULL, 0 FROM kills k JOIN r USING (round_id)
    WHERE k.attacker_steam_id IS NOT NULL AND k.attacker_team = k.victim_team AND k.attacker_steam_id IS DISTINCT FROM k.victim_steam_id
), numbered AS (
    -- Each event belongs to the life of the player's latest spawn before it.
    SELECT ev.*, count(*) FILTER (WHERE kind = 0) OVER (PARTITION BY round_id, steam_id ORDER BY t, kind ROWS UNBOUNDED PRECEDING) AS life
    FROM ev
), lives0 AS (
    SELECT round_id, steam_id, life, max(spawn_id) AS spawn_id, min(t) FILTER (WHERE kind = 0) AS spawned_at,
           count(*) FILTER (WHERE kind = 1) AS kills, COALESCE(sum(val) FILTER (WHERE kind IN (1, 3)), 0) AS damage,
           count(*) FILTER (WHERE kind = 4) AS objectives, count(*) FILTER (WHERE kind = 5) AS teamwork,
           count(*) FILTER (WHERE kind = 6) AS team_kills, min(t) FILTER (WHERE kind = 2) AS died_at
    FROM numbered WHERE life > 0 GROUP BY round_id, steam_id, life
), lives1 AS (
    SELECT l.*, lead(l.spawned_at) OVER (PARTITION BY l.round_id, l.steam_id ORDER BY l.life) AS next_at FROM lives0 l
), lives AS (
    SELECT l.spawn_id, l.steam_id, l.spawned_at, r.map_name, r.theater_version_id, lower(sp.class_template) AS class_template,
           l.kills, l.damage, l.objectives, l.teamwork, l.team_kills,
           greatest(0, extract(epoch FROM COALESCE(l.died_at, l.next_at, r.ended_at) - l.spawned_at)) AS secs
    FROM lives1 l JOIN r USING (round_id)
    CROSS JOIN LATERAL (SELECT p.class_template, p.team FROM player_spans p
                        WHERE p.round_id = l.round_id AND p.steam_id = l.steam_id AND p.started_at <= l.spawned_at
                        ORDER BY p.started_at DESC LIMIT 1) sp
    WHERE sp.team = $2::team AND sp.class_template IS NOT NULL
), players AS (
    SELECT steam_id, avg(kills) AS mk, avg(secs) AS ms, avg(damage) AS md, avg(objectives) AS mo, avg(teamwork) AS mt, avg(team_kills) AS mx
    FROM lives GROUP BY steam_id HAVING count(*) >= ` + "%[2]d" + `
), scored AS (
    SELECT l.spawn_id, l.steam_id, l.class_template, l.map_name, l.theater_version_id,
           CASE WHEN g.kills < %[3]d OR g.median_m IS NULL THEN 'unknown'
                WHEN g.median_m < %[4]v THEN 'close' WHEN g.median_m > %[5]v THEN 'long' ELSE 'medium' END AS range_band,
           power(0.5, greatest(0, extract(epoch FROM $4::timestamptz - l.spawned_at)) / 86400.0 / $5::float8) AS w,
           ARRAY[(l.kills + 0.5) / (p.mk + 0.5), (l.secs + 10) / (p.ms + 10), (l.damage + 50) / (p.md + 50),
                 (l.objectives + 0.25) / (p.mo + 0.25), (l.teamwork + 0.25) / (p.mt + 0.25), (l.team_kills + 0.1) / (p.mx + 0.1)]::float8[] AS lift
    FROM lives l JOIN players p USING (steam_id) LEFT JOIN ranges g USING (map_name)
), current_items AS (
    -- Each item as the current version has it, without what doesn't change play.
    SELECT 'w' AS k, lower(weapon_name) AS item, to_jsonb(t) - 'theater_version_id' - 'engine_id' - 'print_name' AS def, theater_version_id FROM theater_weapons t
    UNION ALL SELECT 'g', lower(gear_name), to_jsonb(t) - 'theater_version_id' - 'engine_id' - 'print_name', theater_version_id FROM theater_gear t
    UNION ALL SELECT 'u', lower(upgrade_name), to_jsonb(t) - 'theater_version_id' - 'engine_id' - 'print_name', theater_version_id FROM theater_upgrades t
), unchanged AS (
    -- The versions in which each item was as it is now.
    SELECT o.theater_version_id, o.item FROM current_items o JOIN current_items c ON c.k = o.k AND c.item = o.item AND c.theater_version_id = $6::int AND c.def = o.def
), life_items AS (
    SELECT s.*, lower(i.item_name) AS item
    FROM scored s JOIN spawn_items si ON si.spawn_id = s.spawn_id JOIN items i ON i.item_id = si.item_id
    WHERE $6::int IS NULL OR EXISTS (SELECT 1 FROM unchanged u WHERE u.theater_version_id = s.theater_version_id AND u.item = lower(i.item_name))
)%[1]s`

const loadoutUpgradesCTE = `, life_upgrades AS (
    SELECT s.*, lower(w.item_name) AS weapon, lower(u.item_name) AS upgrade
    FROM scored s JOIN spawn_upgrades su ON su.spawn_id = s.spawn_id
    JOIN items w ON w.item_id = su.weapon_item_id JOIN items u ON u.item_id = su.upgrade_item_id
    WHERE $6::int IS NULL OR (EXISTS (SELECT 1 FROM unchanged x WHERE x.theater_version_id = s.theater_version_id AND x.item = lower(u.item_name))
                          AND EXISTS (SELECT 1 FROM unchanged x WHERE x.theater_version_id = s.theater_version_id AND x.item = lower(w.item_name)))
)`

// The sums one group of lives gives.
const loadoutSums = `count(*), count(DISTINCT steam_id), COALESCE(sum(w), 0)::float8,
       ARRAY[COALESCE(sum(w * lift[1]), 0), COALESCE(sum(w * lift[2]), 0), COALESCE(sum(w * lift[3]), 0),
             COALESCE(sum(w * lift[4]), 0), COALESCE(sum(w * lift[5]), 0), COALESCE(sum(w * lift[6]), 0)]::float8[],
       ARRAY[COALESCE(sum(w * (lift[1] - 1)^2), 0), COALESCE(sum(w * (lift[2] - 1)^2), 0), COALESCE(sum(w * (lift[3] - 1)^2), 0),
             COALESCE(sum(w * (lift[4] - 1)^2), 0), COALESCE(sum(w * (lift[5] - 1)^2), 0), COALESCE(sum(w * (lift[6] - 1)^2), 0)]::float8[]`

// loadoutStatsSelect is every scope's sums: kind 0 totals, 1 items, 2
// upgrades, 3 pairs (only the weight), 4 the maps' ranges.
func loadoutStatsSelect(withUpgrades bool) string {
	// The four scopes, each grouped also by extra (the item columns).
	scopes := func(extra string) string {
		var sets []string
		for _, cols := range []string{"", "class_template", "class_template, range_band", "class_template, range_band, map_name"} {
			sets = append(sets, "("+strings.Trim(extra+", "+cols, ", ")+")")
		}
		return "GROUPING SETS (" + strings.Join(sets, ", ") + ")"
	}
	parts := []string{
		`SELECT 0 AS kind, GROUPING(class_template, range_band, map_name) AS g, class_template, range_band, map_name, NULL::text AS a, NULL::text AS b, ` +
			loadoutSums + ` FROM scored GROUP BY ` + scopes(""),
		`SELECT 1, GROUPING(class_template, range_band, map_name), class_template, range_band, map_name, item, NULL, ` +
			loadoutSums + ` FROM life_items GROUP BY ` + scopes("item"),
		`SELECT 3, GROUPING(x.class_template, x.range_band, x.map_name), x.class_template, x.range_band, x.map_name, x.item, y.item,
		        count(*), count(DISTINCT x.steam_id), COALESCE(sum(x.w), 0)::float8, NULL, NULL
		 FROM life_items x JOIN life_items y ON y.spawn_id = x.spawn_id AND x.item < y.item
		 GROUP BY GROUPING SETS ((x.item, y.item), (x.item, y.item, x.class_template), (x.item, y.item, x.class_template, x.range_band),
		                         (x.item, y.item, x.class_template, x.range_band, x.map_name))`,
		`SELECT 4, 0, NULL, NULL, map_name, NULL, NULL, kills::int, 0, median_m::float8, NULL, NULL FROM ranges`,
	}
	if withUpgrades {
		parts = append(parts, `SELECT 2, GROUPING(class_template, range_band, map_name), class_template, range_band, map_name, weapon, upgrade, `+
			loadoutSums+` FROM life_upgrades GROUP BY `+scopes("weapon, upgrade"))
	}
	return "\n" + strings.Join(parts, "\nUNION ALL\n")
}

func loadoutLivesQuery(withUpgrades bool) string {
	upgrades := ""
	if withUpgrades {
		upgrades = loadoutUpgradesCTE
	}
	return fmt.Sprintf(loadoutLivesSQL, upgrades, minPlayerLives, minRangeKills, closeRangeMetres, longRangeMetres)
}

func loadoutStatsQuery(withUpgrades bool) string {
	return loadoutLivesQuery(withUpgrades) + loadoutStatsSelect(withUpgrades)
}

// loadoutWindow is what LoadoutStats reads: a mode played on a team, between
// two times, with the current theater version for item history (0: keep all).
type loadoutWindow struct {
	Mode, Team     string
	From, To       time.Time
	HalfLifeDays   float64
	CurrentVersion int
}

func defaultLoadoutWindow(mode, team string, version int) loadoutWindow {
	now := time.Now()
	return loadoutWindow{Mode: mode, Team: team, From: now.AddDate(0, 0, -loadoutStatsDays), To: now, HalfLifeDays: loadoutHalfLifeDays, CurrentVersion: version}
}

func (w loadoutWindow) args() []any {
	var version any
	if w.CurrentVersion > 0 {
		version = w.CurrentVersion
	}
	return []any{w.Mode, w.Team, w.From, w.To, w.HalfLifeDays, version}
}

// loadoutTables reports whether the schema has the spawn tables, and
// spawn_upgrades.
func loadoutTables(ctx context.Context, tx pgx.Tx) (spawns, upgrades bool, err error) {
	err = tx.QueryRow(ctx, `SELECT to_regclass('spawn_items') IS NOT NULL AND to_regclass('player_spans') IS NOT NULL
		AND to_regclass('theater_weapons') IS NOT NULL, to_regclass('spawn_upgrades') IS NOT NULL`).Scan(&spawns, &upgrades)
	return spawns, upgrades, err
}

// LoadoutStats reads the stats for one window. A schema without the spawn
// tables gives empty stats, not an error.
func (d *PostgresStatsDB) LoadoutStats(ctx context.Context, schema string, w loadoutWindow) (*loadoutStats, error) {
	return d.loadoutStatsFor(ctx, schema, w, loadoutStatsStatementTimeout)
}

// loadoutStatsFor is LoadoutStats with its own statement timeout (the backtest
// reads bigger windows).
func (d *PostgresStatsDB) loadoutStatsFor(ctx context.Context, schema string, w loadoutWindow, timeout time.Duration) (*loadoutStats, error) {
	st := newLoadoutStats(w.From, w.To)
	err := d.inReadOnlyTxFor(ctx, schema, timeout, timeout+loadoutStatsDeadline-loadoutStatsStatementTimeout, func(ctx context.Context, tx pgx.Tx) error {
		spawns, upgrades, err := loadoutTables(ctx, tx)
		if err != nil || !spawns {
			return err
		}
		rows, err := tx.Query(ctx, loadoutStatsQuery(upgrades), w.args()...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var kind, grouping int
			var class, rng, mapName, a, b *string
			var s lifeStat
			var y, q []float64
			if err := rows.Scan(&kind, &grouping, &class, &rng, &mapName, &a, &b, &s.Lives, &s.Players, &s.W, &y, &q); err != nil {
				return err
			}
			copy(s.Y[:], y)
			copy(s.Q[:], q)
			if kind == 4 {
				st.Maps[*mapName] = mapInfo{Range: rangeOf(s.W), MedianKillM: s.W, Kills: s.Lives}
				if s.Lives < minRangeKills {
					st.Maps[*mapName] = mapInfo{Range: "unknown", MedianKillM: s.W, Kills: s.Lives}
				}
				continue
			}
			// GROUPING bits: 4 = class rolled up, 2 = range, 1 = map.
			var k statKey
			if grouping&4 == 0 && class != nil {
				k.Class = *class
			}
			if grouping&2 == 0 && rng != nil {
				k.Range = *rng
			}
			if grouping&1 == 0 && mapName != nil {
				k.Map = *mapName
			}
			sc := st.scope(k)
			switch kind {
			case 0:
				sc.Totals = s
			case 1:
				sc.Items[*a] = s
			case 2:
				sc.Upgrades[upgradeKey{*a, *b}] = s
			case 3:
				sc.Pairs[newPairKey(*a, *b)] = s.W
			}
		}
		return rows.Err()
	})
	if err != nil {
		return nil, fmt.Errorf("reading the loadout stats: %w", err)
	}
	return st, nil
}

// coverage is how much of the mode the stats cover, for the result.
func (s *loadoutStats) coverage() map[string]any {
	t := s.get(statKey{}).Totals
	return map[string]any{"lives": t.Lives, "players": t.Players, "days": int(math.Round(s.To.Sub(s.From).Hours() / 24))}
}

// ---------------------------------------------------------------------------
// Cache
// ---------------------------------------------------------------------------

// loadoutStatsCache keeps each server and mode's stats for loadoutStatsTTL.
// A stale entry is served while one refresh runs in the background, so only
// the first request after a restart waits for the query.
type loadoutStatsCache struct {
	db      statsDB
	schemas map[string]string
	mu      sync.Mutex
	entries map[string]*loadoutStatsEntry
}

type loadoutStatsEntry struct {
	stats      *loadoutStats
	at         time.Time
	refreshing bool
}

func (c *loadoutStatsCache) get(ctx context.Context, server, mode, team string, version int) (*loadoutStats, error) {
	key := fmt.Sprint(server, "/", mode, "/", team, "/", version)
	load := func(ctx context.Context) (*loadoutStats, error) {
		return c.db.LoadoutStats(ctx, c.schemas[server], defaultLoadoutWindow(mode, team, version))
	}
	c.mu.Lock()
	e := c.entries[key]
	if e != nil && time.Since(e.at) < loadoutStatsTTL {
		c.mu.Unlock()
		return e.stats, nil
	}
	if e != nil {
		if !e.refreshing {
			e.refreshing = true
			go func() {
				st, err := load(context.Background())
				c.mu.Lock()
				defer c.mu.Unlock()
				e.refreshing = false
				if err != nil {
					slog.Warn("refreshing loadout stats", "server", server, "mode", mode, "err", err)
					return
				}
				c.entries[key] = &loadoutStatsEntry{stats: st, at: time.Now()}
			}()
		}
		c.mu.Unlock()
		return e.stats, nil
	}
	c.mu.Unlock()
	st, err := load(ctx)
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	c.entries[key] = &loadoutStatsEntry{stats: st, at: time.Now()}
	c.mu.Unlock()
	return st, nil
}

// weightedOrder returns ids in a random order where higher scores tend to
// come first (Efraimidis-Spirakis with weights exp(score/T)); T <= 0 is a
// plain shuffle.
func weightedOrder(rng interface{ Float64() float64 }, ids []string, score func(string) float64, temperature float64) []string {
	type keyed struct {
		id  string
		key float64
	}
	ks := make([]keyed, len(ids))
	for i, id := range ids {
		w := 0.0
		if temperature > 0 {
			w = score(id) / temperature
		}
		// log(u)/exp(w), largest first.
		ks[i] = keyed{id, math.Log(1-rng.Float64()) / math.Exp(w)}
	}
	sort.SliceStable(ks, func(a, b int) bool { return ks[a].key > ks[b].key })
	out := make([]string, len(ks))
	for i, k := range ks {
		out[i] = k.id
	}
	return out
}
