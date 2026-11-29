package main

import (
	"cmp"
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

// The loadout tools: suggest_loadout makes loadouts, check_loadout checks one
// a player describes and says what would improve it. Both read the rules
// (loadoutsdb.go) and the play stats (loadoutstats.go, loadoutmodel.go) of a
// server, and both are text only: nothing is applied in game.

// loadoutsOffered reports whether the loadout tools are in the toolset: they
// read the stats database, so they are offered wherever query_stats is.
func loadoutsOffered(cfg *Config) bool {
	return len(cfg.statsDBServers()) > 0
}

type loadoutTools struct {
	cfg     *Config
	servers []string
	rules   *loadoutRulesCache
	stats   *loadoutStatsCache
}

// loadoutArgs are the arguments both tools share.
type loadoutArgs struct {
	Server, Mode, Class, Map, Range, Focus string
	Budget                                 int
}

// loadoutContext is what the shared arguments resolve to.
type loadoutContext struct {
	server     string
	m          *loadoutMode
	class      *loadoutClass // nil: any
	stats      *loadoutStats // nil: unavailable
	mapName    string
	rangeBand  string
	focus      string
	budget     int
	costMatter bool
	codes      bool
	notes      []string
}

func (t *loadoutTools) resolve(ctx context.Context, in loadoutArgs) (*loadoutContext, error) {
	server := pickServer(in.Server, t.servers[0])
	if !slices.Contains(t.servers, server) {
		return nil, fmt.Errorf("no loadout rules for server %q (servers: %s)", in.Server, strings.Join(t.servers, ", "))
	}
	rules, err := t.rules.get(ctx, server)
	if err != nil {
		return nil, err
	}
	if len(rules.Modes) == 0 {
		return nil, fmt.Errorf("%s hasn't recorded a theater yet; loadouts are available once it has played a map with players since theater recording began", server)
	}
	lc := &loadoutContext{server: server, m: rules.Modes[0], codes: t.cfg.Servers[server].LoadoutCodes}
	if name := strings.ToLower(strings.TrimSpace(in.Mode)); name != "" {
		if lc.m = rules.mode(name); lc.m == nil {
			return nil, fmt.Errorf("%s has no recorded theater for mode %q (it has: %s)", server, in.Mode, strings.Join(rules.modeNames(), ", "))
		}
	}
	m := lc.m
	if len(m.Classes) == 0 {
		return nil, fmt.Errorf("%s %s: the recorded theater has no classes for the %s team", server, m.Mode, m.Team)
	}
	if strings.TrimSpace(in.Class) != "" {
		if lc.class, err = m.findClass(in.Class); err != nil {
			return nil, err
		}
	}
	lc.focus = cmp.Or(strings.ToLower(in.Focus), "balanced")
	if !slices.Contains(loadoutFocuses, lc.focus) {
		return nil, fmt.Errorf("focus must be one of %s", strings.Join(loadoutFocuses, ", "))
	}
	lc.rangeBand = strings.ToLower(strings.TrimSpace(in.Range))
	if lc.rangeBand != "" && !slices.Contains(loadoutRanges, lc.rangeBand) {
		return nil, fmt.Errorf("range must be one of %s", strings.Join(loadoutRanges, ", "))
	}
	lc.budget = m.StartingSupply
	if in.Budget > 0 && in.Budget < lc.budget {
		lc.budget, lc.costMatter = in.Budget, true
	} else if in.Budget > lc.budget {
		lc.notes = append(lc.notes, fmt.Sprintf("The budget was capped at the starting supply, %d.", lc.budget))
	}

	// Stats make the picks better but aren't needed for valid ones.
	if lc.stats, err = t.stats.get(ctx, server, m.Mode, m.Team, m.TheaterVersion); err != nil {
		slog.Warn("loadout stats unavailable", "server", server, "mode", m.Mode, "err", err)
		lc.notes = append(lc.notes, "Play stats couldn't be read just now, so these picks ignore them.")
		lc.stats = nil
	}
	if strings.TrimSpace(in.Map) != "" && lc.stats != nil {
		if lc.mapName, err = lc.stats.findMap(in.Map); err != nil {
			return nil, err
		}
		if lc.mapName == "" {
			lc.notes = append(lc.notes, fmt.Sprintf("No stats for a map matching %q in %s yet, so these use every map's.", in.Map, m.Mode))
		}
	}
	return lc, nil
}

func (lc *loadoutContext) scorer(c *loadoutClass, pick string, variety float64, cheap bool) *loadoutScorer {
	if lc.stats == nil {
		return nil
	}
	return newLoadoutScorer(lc.stats, lc.m, c, scorerOptions{mapName: lc.mapName, rangeBand: lc.rangeBand, pick: pick, focus: lc.focus,
		variety: variety, budget: lc.budget, costMatters: lc.costMatter || cheap})
}

// common is the part of both tools' results that describes the context.
func (lc *loadoutContext) common() map[string]any {
	m := lc.m
	out := map[string]any{
		"server": lc.server, "mode": m.Mode, "team": m.Team, "focus": lc.focus,
		"starting_supply": m.StartingSupply, "budget": lc.budget,
		"classes": m.classNames(), "categories": m.categories(),
		"rules_from": map[string]any{"theater_version_id": m.TheaterVersion, "map_started_at": m.PlayedAt.UTC().Format(time.RFC3339)},
	}
	if lc.stats != nil {
		out["stats_coverage"] = lc.stats.coverage()
		out["maps_with_stats"] = lc.stats.maps()
		if lc.mapName != "" {
			out["map"] = lc.mapName
			if info, ok := lc.stats.Maps[lc.mapName]; ok && info.Range != "unknown" {
				out["map_range"] = map[string]any{"range": info.Range, "median_kill_metres": int(info.MedianKillM + 0.5)}
			}
		}
		if lc.rangeBand != "" {
			out["range"] = lc.rangeBand
		}
	}
	if lc.codes {
		out["how_to_load"] = "Each loadout's code can be typed in game chat as !loadcode <code> to buy it for your current class (knives aren't in codes)."
	}
	if len(lc.notes) > 0 {
		out["notes"] = lc.notes
	}
	return out
}

func (ts *Toolset) addLoadoutTool(cfg *Config, db statsDB) {
	servers := cfg.statsDBServers()
	if db == nil || len(servers) == 0 {
		return
	}
	t := &loadoutTools{cfg: cfg, servers: servers,
		rules: &loadoutRulesCache{db: db, schemas: map[string]string{}, entries: map[string]loadoutRulesEntry{}}}
	t.stats = &loadoutStatsCache{db: db, schemas: t.rules.schemas, entries: map[string]*loadoutStatsEntry{}}
	for _, name := range servers {
		t.rules.schemas[name] = cfg.Servers[name].StatsDBSchema
	}
	t.addSuggest(ts)
	t.addCheck(ts)
}

// Arguments both tools take.
func (t *loadoutTools) sharedProps() map[string]any {
	return map[string]any{
		"server": enumProp("Which server. Default "+t.servers[0]+".", t.servers),
		"mode":   prop("string", "Game mode (checkpoint, survival, ...); classes, prices and stats differ by mode. Default: the mode the server played most recently."),
		"map":    prop("string", "Map to tailor it to, whole or in part, e.g. ministry: uses that map's lives, then its engagement range's, where there are enough. Omit for all maps."),
		"range":  enumProp("Engagement range to tailor it to when no map is named: maps are grouped by how far apart players and their kills typically are.", loadoutRanges),
		"focus": enumProp("What counts as doing well. balanced (default: kills, survival, objectives and damage, with revives and heals for medics, and team kills against), "+
			"or one of kills, survival, damage, objectives, teamwork (revives and heals given).", loadoutFocuses),
		"budget": intProp("Most supply to spend. Defaults to, and can't exceed, the mode's starting supply. A lower budget also makes cheaper items preferred when they do about as well.", 0, 1000),
	}
}

const loadoutStatsHelp = "Each life is compared with the same player's own average life (kills, time alive, damage, objective captures, revives and heals, team kills), so a strong player's favourite gun gets no credit for the player; " +
	"weapons and gear are rated together, so an item carried with a good one doesn't take its credit, and attachments against their weapon's lives. " +
	"Recent lives count more, and an item's lives from before it was last changed in the theater don't count. Little data means little effect: estimates are pulled toward the class's and mode's, " +
	"and an item used by fewer than 3 players counts as no data and has no stats shown. " +
	"Items with enough data carry stats: the scope they're from, lives, players, how those lives did against the players' own averages (+12% = 12% more), the model's estimated effect for the chosen focus, and how often it's carried. " +
	"Quote those when explaining (they compare lives; they don't prove an item causes anything). With no stats, say the item is untested rather than inventing a reason. " +
	"stats_coverage is how much play the stats cover; if it is small, say the picks are mostly guesses for now."

func (t *loadoutTools) addSuggest(ts *Toolset) {
	varieties := sortedKeys(loadoutVariety)
	props := t.sharedProps()
	props["class"] = prop("string", "Class (squad role) name, whole or in part, e.g. rifleman or medic. Omit for a random class per loadout.")
	props["category"] = prop("string", "A weapon category the loadout must include, e.g. sniper_rifle, lmg, shotgun, smg, launcher. Omit for any.")
	props["build"] = enumProp("How full: balanced (default); cheap (cost-0/1 items, free attachments only); loaded (fill every slot and attachment it can afford); minimal (armour, one primary and a pistol, nothing else).", loadoutBuilds)
	props["pick"] = enumProp("best (default): what has done best; popular: what that class carries most; underrated: does well but few carry it; random: ignore the stats.", loadoutPicks)
	props["variety"] = enumProp("How far from the surest picks to stray: low, normal (default), high. Higher also tries less-tested items more often.", varieties)
	props["count"] = intProp("How many loadouts (default 1).", 1, 5)

	ts.add("suggest_loadout",
		"Suggest loadouts for a class on a server, chosen from how lives with each item have gone there. Every suggestion is valid: items the class can buy, weapons that fit the slots its gear gives, "+
			"attachments that fit their weapon and each other, and a total within the starting supply or a budget (the rules are the theater the server last ran in that mode). "+
			loadoutStatsHelp+" "+
			"Use it for requests like \"best medic loadout\", \"a good cheap sniper build on Ministry\", \"something underrated for support\", \"a long-range kit\" or \"a random kit\". To judge or improve a loadout someone describes, use check_loadout instead. "+
			"These are only suggestions in text: nothing is applied in game, and players buy them themselves in the loadout menu (or with a code, see how_to_load). It knows nothing about who is asking, so never tie a suggestion to a player's account or saved loadouts. "+
			"Show each loadout as a short list (class, gear, each weapon with its attachments) with its total cost out of the starting supply, its code if it has one, and a short reason from the stats; names are the game's names. "+
			"The result lists the mode's classes, weapon categories and the maps with stats; an unknown class, category or mode is an error that lists the valid ones.",
		props, nil,
		func(ctx context.Context, _ *toolContext, raw json.RawMessage) (any, error) {
			var in struct {
				loadoutArgs
				Category, Build, Pick, Variety string
				Count                          int
			}
			if err := decode(raw, &in); err != nil {
				return nil, err
			}
			build := cmp.Or(in.Build, "balanced")
			if !slices.Contains(loadoutBuilds, build) {
				return nil, fmt.Errorf("build must be one of %s", strings.Join(loadoutBuilds, ", "))
			}
			pick, variety := cmp.Or(in.Pick, "best"), cmp.Or(in.Variety, "normal")
			if !slices.Contains(loadoutPicks, pick) {
				return nil, fmt.Errorf("pick must be one of %s", strings.Join(loadoutPicks, ", "))
			}
			scale, ok := loadoutVariety[variety]
			if !ok {
				return nil, fmt.Errorf("variety must be one of %s", strings.Join(varieties, ", "))
			}
			lc, err := t.resolve(ctx, in.loadoutArgs)
			if err != nil {
				return nil, err
			}
			category := strings.ToLower(strings.TrimSpace(in.Category))
			if category != "" && !slices.Contains(lc.m.categories(), category) {
				return nil, fmt.Errorf("no weapon category %q in %s %s; the categories are: %s", in.Category, lc.server, lc.m.Mode, strings.Join(lc.m.categories(), ", "))
			}
			scorers := map[*loadoutClass]*loadoutScorer{}
			scorerFor := func(c *loadoutClass) *loadoutScorer {
				if scorers[c] == nil {
					scorers[c] = lc.scorer(c, pick, scale, build == "cheap")
				}
				return scorers[c]
			}
			loadouts, err := suggestLoadouts(rand.New(rand.NewPCG(rand.Uint64(), rand.Uint64())), lc.m, lc.class, category, lc.budget, build, min(max(in.Count, 1), 5), scorerFor)
			if err != nil {
				return nil, err
			}
			if lc.codes {
				for i := range loadouts {
					loadouts[i].Code = loadoutCode(lc.m, loadouts[i])
				}
			}
			out := lc.common()
			out["pick"] = pick
			out["loadouts"] = loadouts
			return out, nil
		})
}

// ---------------------------------------------------------------------------
// check_loadout
// ---------------------------------------------------------------------------

var nonAlnum = regexp.MustCompile(`[^a-z0-9]+`)

func normItemName(s string) string { return nonAlnum.ReplaceAllString(strings.ToLower(s), "") }

// matchItem finds the one id among candidates (id -> display name) a player's
// name for it means: the id, the id without its weapon_ prefix, or the name,
// whole, then in part.
func matchItem(kind, query string, candidates map[string]string) (string, error) {
	q := normItemName(query)
	if q == "" {
		return "", fmt.Errorf("empty %s name", kind)
	}
	// The id, the id without its kind prefix (weapon_m4a1 -> m4a1, optic_aimpoint -> aimpoint), the name.
	forms := func(id, name string) []string {
		bare := strings.ToLower(id)
		if _, rest, ok := strings.Cut(bare, "_"); ok {
			bare = rest
		}
		return []string{normItemName(id), normItemName(bare), normItemName(name)}
	}
	ids := sortedKeys(candidates)
	var exact, partial []string
	for _, id := range ids {
		f := forms(id, candidates[id])
		if slices.Contains(f, q) {
			exact = append(exact, id)
		} else if slices.ContainsFunc(f, func(s string) bool { return strings.Contains(s, q) }) {
			partial = append(partial, id)
		}
	}
	switch {
	case len(exact) == 1:
		return exact[0], nil
	case len(exact) == 0 && len(partial) == 1:
		return partial[0], nil
	}
	options := append(exact, partial...)
	if len(options) == 0 {
		return "", fmt.Errorf("no %s called %q here", kind, query)
	}
	if len(options) > 8 {
		options = options[:8]
	}
	var named []string
	for _, id := range options {
		named = append(named, fmt.Sprintf("%s (%s)", candidates[id], id))
	}
	return "", fmt.Errorf("%s %q could be: %s", kind, query, strings.Join(named, ", "))
}

func item(id, name, slot string, cost int) LoadoutItem {
	return LoadoutItem{ID: id, Name: name, Slot: slot, Cost: cost}
}

func (m *loadoutMode) gearItem(id string) LoadoutItem {
	g := m.items.Gear[id]
	return item(id, g.Name, g.Slot, g.Cost)
}

func (m *loadoutMode) weaponItem(id string) LoadoutWeapon {
	w := m.items.Weapons[id]
	return LoadoutWeapon{LoadoutItem: item(id, w.Name, w.Slot, w.Cost), Category: w.Class}
}

func (m *loadoutMode) upgradeItem(id string) LoadoutItem {
	u := m.items.Upgrades[id]
	return item(id, u.Name, u.Slot, u.Cost)
}

func (l *Loadout) recost() {
	l.Cost = 0
	for _, g := range l.Gear {
		l.Cost += g.Cost
	}
	for _, w := range l.Weapons {
		l.Cost += w.Cost
		for _, a := range w.Attachments {
			l.Cost += a.Cost
		}
	}
}

func (l Loadout) clone() Loadout {
	out := l
	out.Gear = slices.Clone(l.Gear)
	out.Weapons = slices.Clone(l.Weapons)
	for i := range out.Weapons {
		out.Weapons[i].Attachments = slices.Clone(out.Weapons[i].Attachments)
	}
	return out
}

type loadoutChange struct {
	Change string        `json:"change"`
	Gain   string        `json:"estimated_gain"`
	Cost   int           `json:"new_cost"`
	Stats  *itemEvidence `json:"stats,omitempty"`
	gain   float64
}

// improvements tries every single change to l - each gear slot, each weapon
// for another in its slot (keeping the attachments that still fit), each
// attachment added, swapped or removed - and returns the valid ones that the
// model rates highest, best first.
func improvements(m *loadoutMode, c *loadoutClass, s *loadoutScorer, l Loadout, budget, limit int) []loadoutChange {
	items := m.items
	base := s.expectedValue(&l)
	var out []loadoutChange
	try := func(desc string, n Loadout, newItem func(Loadout) *itemEvidence) {
		n.recost()
		if validateLoadout(baseWeaponSlots, m, c, n, budget) != nil {
			return
		}
		gain := s.expectedValue(&n) - base
		if gain <= 0.005 {
			return
		}
		ch := loadoutChange{Change: desc, Gain: fmt.Sprintf("%+.0f%%", gain*100), Cost: n.Cost, gain: gain}
		if newItem != nil {
			ch.Stats = newItem(n)
		}
		out = append(out, ch)
	}
	// Gear.
	slots := map[string]bool{}
	for _, g := range items.Gear {
		slots[g.Slot] = true
	}
	for _, slot := range sortedKeys(slots) {
		cur := slices.IndexFunc(l.Gear, func(g LoadoutItem) bool { return g.Slot == slot })
		for _, id := range sortedKeys(items.Gear) {
			g := items.Gear[id]
			if g.Slot != slot || !unlocked(c, id, g.Restricted) || (cur >= 0 && l.Gear[cur].ID == id) {
				continue
			}
			n := l.clone()
			desc := "add " + g.Name
			if cur >= 0 {
				desc = fmt.Sprintf("swap %s for %s", l.Gear[cur].Name, g.Name)
				n.Gear[cur] = m.gearItem(id)
			} else {
				n.Gear = append(n.Gear, m.gearItem(id))
			}
			gid := id
			try(desc, n, func(Loadout) *itemEvidence { return s.item(gid, "gear/"+slot).evidence })
		}
		if cur >= 0 {
			n := l.clone()
			n.Gear = slices.Delete(n.Gear, cur, cur+1)
			try("drop "+l.Gear[cur].Name, n, nil)
		}
	}
	// Weapons, and their attachments.
	for wi, w := range l.Weapons {
		def := items.Weapons[w.ID]
		for _, id := range sortedKeys(items.Weapons) {
			alt := items.Weapons[id]
			if id == w.ID || weaponSlotOf(alt) != weaponSlotOf(def) || !unlocked(c, id, alt.Restricted) ||
				slices.ContainsFunc(l.Weapons, func(x LoadoutWeapon) bool { return x.ID == id }) {
				continue
			}
			n := l.clone()
			nw := m.weaponItem(id)
			for _, a := range w.Attachments {
				if u := items.Upgrades[a.ID]; u != nil && slices.Contains(u.Weapons, id) && fitsAttachment(items, nw, a.ID) {
					nw.Attachments = append(nw.Attachments, a)
				}
			}
			n.Weapons[wi] = nw
			wid := id
			try(fmt.Sprintf("swap %s for %s", w.Name, alt.Name), n, func(Loadout) *itemEvidence {
				return s.item(wid, "weapon/"+weaponSlotOf(alt)).evidence
			})
		}
		for _, id := range sortedKeys(items.Upgrades) {
			u := items.Upgrades[id]
			if !slices.Contains(u.Weapons, w.ID) || !unlocked(c, id, u.Restricted) || cosmetic(u) ||
				slices.ContainsFunc(w.Attachments, func(a LoadoutItem) bool { return a.ID == id }) {
				continue
			}
			n := l.clone()
			nw := &n.Weapons[wi]
			cur := slices.IndexFunc(nw.Attachments, func(a LoadoutItem) bool { return items.Upgrades[a.ID].Slot == u.Slot })
			desc := fmt.Sprintf("add %s to the %s", u.Name, w.Name)
			if cur >= 0 {
				desc = fmt.Sprintf("swap %s for %s on the %s", nw.Attachments[cur].Name, u.Name, w.Name)
				nw.Attachments = slices.Delete(nw.Attachments, cur, cur+1)
			}
			if !fitsAttachment(items, *nw, id) {
				continue
			}
			nw.Attachments = append(nw.Attachments, m.upgradeItem(id))
			wid, uid, slot := w.ID, id, u.Slot
			try(desc, n, func(Loadout) *itemEvidence { return s.upgrade(wid, uid, slot).evidence })
		}
		for ai, a := range w.Attachments {
			n := l.clone()
			n.Weapons[wi].Attachments = slices.Delete(n.Weapons[wi].Attachments, ai, ai+1)
			try(fmt.Sprintf("take %s off the %s", a.Name, w.Name), n, nil)
		}
	}
	sort.SliceStable(out, func(a, b int) bool { return out[a].gain > out[b].gain })
	if len(out) > limit {
		out = out[:limit]
	}
	return out
}

func (t *loadoutTools) addCheck(ts *Toolset) {
	props := t.sharedProps()
	props["class"] = prop("string", "The class the loadout is for, whole or in part, e.g. rifleman. Required.")
	props["gear"] = map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "Gear (armour, vest, sling...) by name, as the player wrote it."}
	props["weapons"] = map[string]any{"type": "array", "description": "Weapons, each with the attachments on it, by name as the player wrote them.",
		"items": map[string]any{"type": "object", "properties": map[string]any{
			"name":        prop("string", "The weapon."),
			"attachments": map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "Attachments on it."},
		}, "required": []string{"name"}}}
	ts.add("check_loadout",
		"Check a loadout a player describes or pastes (\"is my M4 build any good?\", \"how do I make this better?\") for a class on a server: whether the class can buy it as described (what's wrong if not), its cost, "+
			"the stats on each item, and the single changes (swapping a weapon, gear or attachment, adding or dropping one) the stats rate best, each with its estimated gain for the focus and new cost. "+
			loadoutStatsHelp+" "+
			"Items are matched by name, whole or in part; an unclear name is an error listing what it could be - ask which, don't guess. "+
			"Text only: nothing is applied in game. Never tie the loadout to a player's account. Suggest at most the top few changes, and say plainly when none is rated better.",
		props, []string{"class"},
		func(ctx context.Context, _ *toolContext, raw json.RawMessage) (any, error) {
			var in struct {
				loadoutArgs
				Gear    []string
				Weapons []struct {
					Name        string
					Attachments []string
				}
			}
			if err := decode(raw, &in); err != nil {
				return nil, err
			}
			if strings.TrimSpace(in.Class) == "" {
				return nil, fmt.Errorf("class is required")
			}
			lc, err := t.resolve(ctx, in.loadoutArgs)
			if err != nil {
				return nil, err
			}
			m, c := lc.m, lc.class
			items := m.items
			names := func(kind string) map[string]string {
				out := map[string]string{}
				switch kind {
				case "gear":
					for id, g := range items.Gear {
						out[id] = g.Name
					}
				case "weapon":
					for id, w := range items.Weapons {
						out[id] = w.Name
					}
				}
				return out
			}
			l := Loadout{Class: c.Name}
			for _, g := range in.Gear {
				id, err := matchItem("gear", g, names("gear"))
				if err != nil {
					return nil, err
				}
				l.Gear = append(l.Gear, m.gearItem(id))
			}
			for _, w := range in.Weapons {
				id, err := matchItem("weapon", w.Name, names("weapon"))
				if err != nil {
					return nil, err
				}
				lw := m.weaponItem(id)
				fits := map[string]string{}
				for uid, u := range items.Upgrades {
					if slices.Contains(u.Weapons, id) {
						fits[uid] = u.Name
					}
				}
				for _, a := range w.Attachments {
					uid, err := matchItem("attachment for the "+lw.Name, a, fits)
					if err != nil {
						return nil, err
					}
					lw.Attachments = append(lw.Attachments, m.upgradeItem(uid))
				}
				l.Weapons = append(l.Weapons, lw)
			}
			l.recost()
			out := lc.common()
			out["class"] = c.Name
			s := lc.scorer(c, "best", 0, false)
			if s != nil {
				s.loadoutValue(&l)
			}
			problem := validateLoadout(baseWeaponSlots, m, c, l, lc.budget)
			out["valid"] = problem == nil
			if problem != nil {
				out["problem"] = problem.Error()
			} else if lc.codes {
				l.Code = loadoutCode(m, l)
			}
			out["loadout"] = l
			if problem == nil && s != nil {
				out["improvements"] = improvements(m, c, s, l, lc.budget, 5)
			}
			return out, nil
		})
}
