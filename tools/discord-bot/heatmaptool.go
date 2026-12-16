package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// heatmapReply is a map image to post after the answer.
type heatmapReply struct {
	ID    string
	PNG   []byte
	State heatState
}

// heatEntry is one request's data, kept while its buttons are in use.
type heatEntry struct {
	data    *heatData
	asker   string // Discord user ID; set when the image is posted
	created time.Time
}

// heatStore keeps recent requests in memory for their buttons. A click after
// a restart, or on a map older than heatTTL, gets "ask again".
type heatStore struct {
	mu      sync.Mutex
	entries map[string]*heatEntry
	order   []string
}

const (
	heatTTL        = 6 * time.Hour
	heatMaxEntries = 40
)

func newHeatStore() *heatStore { return &heatStore{entries: map[string]*heatEntry{}} }

func (s *heatStore) put(d *heatData) string {
	b := make([]byte, 5)
	_, _ = rand.Read(b)
	id := strings.ToLower(strconv.FormatUint(uint64(b[0])<<32|uint64(b[1])<<24|uint64(b[2])<<16|uint64(b[3])<<8|uint64(b[4]), 36))
	s.mu.Lock()
	defer s.mu.Unlock()
	s.entries[id] = &heatEntry{data: d, created: time.Now()}
	s.order = append(s.order, id)
	for len(s.order) > heatMaxEntries {
		delete(s.entries, s.order[0])
		s.order = s.order[1:]
	}
	return id
}

func (s *heatStore) get(id string) *heatEntry {
	s.mu.Lock()
	defer s.mu.Unlock()
	e := s.entries[id]
	if e == nil || time.Since(e.created) > heatTTL {
		return nil
	}
	return e
}

func (s *heatStore) setAsker(id, user string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if e := s.entries[id]; e != nil {
		e.asker = user
	}
}

// heatWindow turns period/since/until into a time range; no window is all
// time.
func heatWindow(p periodInput, now time.Time) (time.Time, time.Time, error) {
	from, to := time.Unix(0, 0).UTC(), now.Add(time.Hour)
	if p.Period != "" {
		if p.Since != "" {
			return from, to, fmt.Errorf("use period or since/until, not both")
		}
		m := regexp.MustCompile(`^(\d{1,4})\s*d$`).FindStringSubmatch(strings.ToLower(strings.TrimSpace(p.Period)))
		if m == nil {
			return from, to, fmt.Errorf("period must be a number of days such as 7d or 30d")
		}
		days, _ := strconv.Atoi(m[1])
		from = now.AddDate(0, 0, -days)
	}
	var err error
	if p.Since != "" {
		if from, err = parseToolTime(p.Since); err != nil {
			return from, to, err
		}
	}
	if p.Until != "" {
		if to, err = parseToolTime(p.Until); err != nil {
			return from, to, err
		}
	}
	if !to.After(from) {
		return from, to, fmt.Errorf("until must be after since")
	}
	return from, to, nil
}

func parseShow(s string, fallback heatShow) (heatShow, error) {
	if s == "" {
		return fallback, nil
	}
	for _, h := range heatShows {
		if string(h) == s {
			return h, nil
		}
	}
	return "", fmt.Errorf("unknown show %q", s)
}

// parsePhase reads "A".."Z" or "counterattacks" into the state's phase.
func parsePhase(s string) (string, error) {
	s = strings.TrimSpace(s)
	switch strings.ToLower(s) {
	case "", "all", "whole", "game":
		return "", nil
	case "counterattack", "counterattacks", "ca":
		return "!", nil
	}
	if len(s) == 1 && strings.ToUpper(s)[0] >= 'A' && strings.ToUpper(s)[0] <= 'Z' {
		return strings.ToUpper(s), nil
	}
	return "", fmt.Errorf("phase is an objective letter (A, B, ...) or counterattacks")
}

func (ts *Toolset) addHeatmapTool(cfg *Config, servers []string, db statsDB) {
	shows := make([]string, len(heatShows))
	for i, s := range heatShows {
		shows[i] = string(s)
	}
	views := make([]string, len(heatViews))
	for i, v := range heatViews {
		views[i] = string(v)
	}
	props := periodProps(map[string]any{
		"server": enumProp("Which game server's games to draw. Default "+servers[0]+".", servers),
		"map":    prop("string", "The map, by name or part of it (e.g. ministry, mountain_lake)."),
		"show": enumProp("What the heat shows: bots_killed (where players killed bots, at the bot), player_deaths (where players died), "+
			"players_killing_from (where players stood when killing bots), bots_killing_from (where bots stood when killing players: dangerous angles), "+
			"damage_taken (players' deaths plus hits they survived), explosions (where grenades and rockets went off), bots_died_other (where bots died with no player involved: "+
			"admin slays, falls, fire, other bots; recorded since December 2026). Default bots_killed.", shows),
		"view": enumProp("heat (default); compare: two heats side by side (show and compare_with); difference: where players die more or less than "+
			"their share of the map's kills (needs a few hundred player deaths to mean much).", views),
		"compare_with": enumProp("The right-hand panel of view=compare. Default player_deaths (bots_killed when show is player_deaths).", shows),
		"kill_lines":   prop("boolean", "Draw a line from each killer to each victim (main flows instead when there are over 100 kills). Not for explosions."),
		"contours":     prop("boolean", "Outline where players died over a bots' heat (bots_killed or bots_killing_from)."),
		"phase":        prop("string", "Only while one objective was being attacked (its letter: A, B, ...), or counterattacks. Checkpoint only. Omit for the whole game."),
		"game_mode":    prop("string", "Game mode, e.g. checkpoint or hunt. Default: the mode the map was played in most."),
		"steam_id":     prop("string", "Only kills, deaths, hits and explosions involving this player (SteamID64 from find_players)."),
		"weapon":       prop("string", "Only kills and hits with weapons whose name contains this (e.g. m4a1, rpg)."),
		// An incident (issue #150): exactly the kills an admin is looking into.
		"round_ids": map[string]any{"type": "array", "items": map[string]any{"type": "integer"},
			"description": "Only these rounds (rounds.round_id / v_kills.round_id). With round_ids or kill_ids the map may be omitted: it is the one they were played on."},
		"kill_ids": map[string]any{"type": "array", "items": map[string]any{"type": "integer"},
			"description": "Only these kills (v_kills.kill_id), for an incident such as a player's team kills: find their IDs with query_stats first. Draws only kills, with kill lines unless kill_lines is false."},
		"kill_kind": enumProp("Only kills of this kind (v_kills.kind), e.g. team_kill. Draws only kills, with kill lines unless kill_lines is false.", heatKillKinds),
	})
	// Down to the second here, to pick out an incident.
	props["since"] = prop("string", "Only from this UTC time, inclusive: YYYY-MM-DD, YYYY-MM-DD HH:MM or YYYY-MM-DD HH:MM:SS. Omit for all time.")
	props["until"] = prop("string", "Only before this UTC time, exclusive (same formats as since). Defaults to now.")
	ts.add("map_heatmap",
		"Draw a map of where things happened in a server's games: heat over the map's floor plan, with its objectives (lettered in play order) "+
			"and spawn zones (where players resupply). Use it for questions like where people die on a map, where bots kill players from, "+
			"how fights go at an objective, or comparing two of those. The image is posted below your reply with buttons and menus to switch layers, "+
			"what the heat shows and the objective phase, so keep the text short: say what stands out using the counts returned "+
			"(busiest objectives, totals), not the colours or buttons. Maps whose floor plan isn't recorded yet can't be drawn; "+
			"positions are only recorded since late November 2026. For an admin investigation of particular kills (a team kill spree, "+
			"a suspicious kill), pass their kill_ids (or round_ids, a kill_kind and a since/until to the second) to draw just those, with killer-to-victim lines.",
		props, nil,
		func(ctx context.Context, tc *toolContext, raw json.RawMessage) (any, error) {
			var in struct {
				Server, Map, Show, View, Phase, Weapon string
				CompareWith                            string  `json:"compare_with"`
				KillLines                              *bool   `json:"kill_lines"`
				RoundIDs                               []int64 `json:"round_ids"`
				KillIDs                                []int64 `json:"kill_ids"`
				KillKind                               string  `json:"kill_kind"`
				Contours                               bool
				GameMode                               string `json:"game_mode"`
				SteamID                                string `json:"steam_id"`
				periodInput
			}
			if err := decode(raw, &in); err != nil {
				return nil, err
			}
			server := pickServer(in.Server, servers[0])
			if !slices.Contains(servers, server) {
				return nil, fmt.Errorf("unknown server %q", in.Server)
			}
			schema := cfg.Servers[server].StatsDBSchema
			if strings.TrimSpace(in.Map) == "" && len(in.RoundIDs) == 0 && len(in.KillIDs) == 0 {
				return nil, fmt.Errorf("name a map (or give round_ids or kill_ids)")
			}
			if in.KillKind != "" && !slices.Contains(heatKillKinds, in.KillKind) {
				return nil, fmt.Errorf("kill_kind is one of %s", strings.Join(heatKillKinds, ", "))
			}
			if len(in.RoundIDs) > 100 || len(in.KillIDs) > 500 {
				return nil, fmt.Errorf("at most 100 round_ids and 500 kill_ids")
			}
			q := heatQuery{Map: in.Map, Mode: strings.TrimSpace(in.GameMode), Weapon: strings.TrimSpace(in.Weapon),
				Rounds: in.RoundIDs, Kills: in.KillIDs, KillKind: in.KillKind}
			// Picked kills get their killer-to-victim lines unless asked not to.
			lines := q.killsOnly()
			if in.KillLines != nil {
				lines = *in.KillLines
			}
			st := heatState{Obj: true, Spawn: true, Rings: true, Lines: lines, Contours: in.Contours, View: viewHeat}
			var err error
			if st.Show, err = parseShow(in.Show, showBotsKilled); err != nil {
				return nil, err
			}
			if st.Compare, err = parseShow(in.CompareWith, ""); err != nil {
				return nil, err
			}
			if in.View != "" {
				st.View = heatView(in.View)
			}
			if st.Phase, err = parsePhase(in.Phase); err != nil {
				return nil, err
			}
			if q.From, q.To, err = heatWindow(in.periodInput, time.Now().UTC()); err != nil {
				return nil, err
			}
			if in.SteamID != "" {
				if err := checkSteamID(in.SteamID); err != nil {
					return nil, err
				}
				q.Player, _ = strconv.ParseInt(in.SteamID, 10, 64)
			}
			d, err := db.HeatmapData(ctx, schema, q)
			if err != nil {
				return nil, err
			}
			d.Server = server
			// With an incident and no show asked for, show the layer that holds its events.
			if in.Show == "" && (q.killsOnly() || len(q.Rounds) > 0) {
				st.Show = busiestShow(d, st)
			}
			if st.Phase != "" && st.Phase != "!" && !d.Phased {
				return nil, fmt.Errorf("objective phases are only known in checkpoint, and %s was played in %s", d.Map, d.Mode)
			}
			img, err := renderHeatmap(d, st)
			if err != nil {
				return nil, err
			}
			id := ts.heatmaps.put(d)
			tc.heatmap = &heatmapReply{ID: id, PNG: img, State: st}
			return heatSummary(d, st), nil
		})
}

// busiestShow is the show with the most of d's events (the first of equals).
func busiestShow(d *heatData, st heatState) heatShow {
	best, bestN := st.Show, -1
	for _, s := range heatShows {
		if n := len(d.selected(st, s)); n > bestN {
			best, bestN = s, n
		}
	}
	return best
}

// heatSummary is what the model gets back: totals and the busiest
// objectives, for a short answer beside the image.
func heatSummary(d *heatData, st heatState) map[string]any {
	counts := map[string]int{}
	for _, s := range heatShows {
		counts[string(s)] = len(d.selected(st, s))
	}
	shown := d.selected(st, st.Show)
	out := map[string]any{
		"map":         d.Map,
		"game_mode":   d.Mode,
		"rounds":      d.Rounds,
		"counts":      counts,
		"shown":       string(st.Show),
		"shown_count": len(shown),
		"image":       "Posted below your reply, with buttons to switch layers. Don't describe its colours or buttons.",
	}
	if !d.From.IsZero() && d.From.Year() >= 2000 {
		out["window"] = map[string]any{"from": d.From.Format(time.RFC3339), "from_unix": d.From.Unix(), "to": d.To.Format(time.RFC3339), "to_unix": d.To.Unix()}
	}
	if st.Phase != "" {
		out["phase"] = phaseLabel(st.Phase)
	}
	if d.Filter != "" {
		out["filter"] = d.Filter
	}
	if len(d.Objectives) > 0 {
		near := nearestObjectives(d, shown, st.Show)
		objs := make([]map[string]any, 0, len(d.Objectives))
		for _, o := range d.Objectives {
			kind := "capture point"
			if o.Cache {
				kind = "weapons cache"
			}
			objs = append(objs, map[string]any{"objective": cpLetter(o.CP), "kind": kind, "shown_within_25m": near[o.CP]})
		}
		out["objectives"] = objs
		if d.Candidates {
			out["objectives_note"] = "In " + d.Mode + " these are the possible objective locations; the game picks among them each round."
		}
	} else {
		out["note"] = "No objective layout is recorded for this map and mode yet, so the image has no objectives."
	}
	if len(d.Truncated) > 0 {
		out["truncated"] = fmt.Sprintf("Only the latest %d %s are drawn; ask for a shorter period for all of them.", maxHeatEvents, strings.Join(d.Truncated, " and "))
	}
	if len(shown) == 0 {
		out["empty"] = "Nothing of this kind is recorded for this map, window and filter; positions are only recorded since late November 2026."
	}
	return out
}

// nearestObjectives counts events within 1000 units (~25 m) of each
// objective, each counted for the nearest one.
func nearestObjectives(d *heatData, events []*heatEvent, show heatShow) map[int]int {
	out := map[int]int{}
	for _, e := range events {
		x, y := show.pos(e)
		best, bestD := -1, 1000.0
		for _, o := range d.Objectives {
			if dist := math.Hypot(float64(x-o.X), float64(y-o.Y)); dist < bestD {
				best, bestD = o.CP, dist
			}
		}
		if best >= 0 {
			out[best]++
		}
	}
	return out
}
