package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand/v2"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// random_loadout suggests loadouts a class could actually buy on a server. It
// is text only: nothing is applied in game, and it knows nothing about who is
// asking.
//
// The rules come from the server's own stats database: gg2_stats2 records the
// theater each map run loaded (stats_11_theaters.sql, issue #87), so the bot
// reads what the server is actually running, with nothing to rebuild when a
// theater changes. For each game mode the latest run with a recorded theater
// gives the version, its starting supply (v_map_run_supply) and the players'
// team. The rules are applied twice: generation only picks items that fit, and
// every suggestion is then checked by validateLoadout before it is returned,
// which is also what the tests use.
//
// Read from the theater: classes are the ones the players' team's squads name;
// an item is sold to a class when its team access includes the players' team
// and it is either not class-restricted or on the class's allowed_items; costs;
// upgrade slots, the weapons each upgrade fits, exclusions and lock_slot; gear
// slots and the weapon slots gear adds or takes away. A theater that does not
// set team_access or class_restricted means every team and unrestricted, which
// the stock kits need (most upgrades set neither).
//
// Assumed, and deliberately conservative - a suggestion may under-use a kit,
// never over-fill one: a player starts with one primary and one secondary slot
// and no explosive slots (vests add explosive slots, slings primary or
// secondary ones); melee weapons share the secondary slots; underbarrel
// launchers (an upgrade's attach_weapon) come with their upgrade and are never
// offered on their own.
//
// Names: the database has the theater's localisation tokens, not the game's
// text (that is in the game's VPKs), so a name is the tidied theater name
// ("weapon_m4a1" -> "M4A1"). The model is shown the theater name too.

// baseWeaponSlots are the weapon slots a player has before gear.
var baseWeaponSlots = map[string]int{"primary": 1, "secondary": 1, "explosive": 0}

// loadoutRules is what one server's database says about loadouts: one entry
// per game mode it has recorded a theater for, the most recently played first.
type loadoutRules struct {
	Modes []*loadoutMode
}

type loadoutMode struct {
	Mode           string
	Team           string
	StartingSupply int
	// TheaterVersion and PlayedAt are the map run the rules come from.
	TheaterVersion int
	PlayedAt       time.Time
	Classes        []*loadoutClass
	items          *theaterItems
}

type loadoutClass struct {
	ID       string
	Name     string
	Unlocked []string
}

type theaterItems struct {
	Weapons  map[string]*theaterWeapon
	Upgrades map[string]*theaterUpgrade
	Gear     map[string]*theaterGear
}

type theaterWeapon struct {
	Name       string
	Slot       string
	Class      string
	Cost       int
	Restricted bool
}

type theaterUpgrade struct {
	Name       string
	Slot       string
	Cost       int
	Weapons    []string
	Restricted bool
	Excludes   []string
	Locks      string
}

type theaterGear struct {
	Name        string
	Slot        string
	Cost        int
	Restricted  bool
	WeaponSlots map[string]int
}

func (r *loadoutRules) mode(name string) *loadoutMode {
	for _, m := range r.Modes {
		if m.Mode == name {
			return m
		}
	}
	return nil
}

func (r *loadoutRules) modeNames() []string {
	var out []string
	for _, m := range r.Modes {
		out = append(out, m.Mode)
	}
	return out
}

func (m *loadoutMode) classNames() []string {
	var out []string
	for _, c := range m.Classes {
		out = append(out, c.Name)
	}
	return out
}

// categories lists the weapon categories the mode's classes can buy.
func (m *loadoutMode) categories() []string {
	set := map[string]bool{}
	for _, w := range m.items.Weapons {
		set[w.Class] = true
	}
	return sortedKeys(set)
}

// findClass matches a class by name or template id, whole or in part.
func (m *loadoutMode) findClass(query string) (*loadoutClass, error) {
	q := strings.ToLower(strings.TrimSpace(query))
	for _, c := range m.Classes {
		if q == c.Name || q == strings.ToLower(c.ID) {
			return c, nil
		}
	}
	var matches []*loadoutClass
	for _, c := range m.Classes {
		if strings.Contains(c.Name, q) || strings.Contains(strings.ToLower(c.ID), q) {
			matches = append(matches, c)
		}
	}
	if len(matches) == 1 {
		return matches[0], nil
	}
	return nil, fmt.Errorf("no single class matches %q in %s; the classes are: %s", query, m.Mode, strings.Join(m.classNames(), ", "))
}

// Display names, from theater names (see the comment at the top).
var (
	classPrefix = regexp.MustCompile(`^template_`)
	classSuffix = regexp.MustCompile(`_(security_coop|coop)$`)
	classKind   = regexp.MustCompile(`^(survival_ins_|tugvar_|coop_)`)
	gearPrefix  = regexp.MustCompile(`^(sec|ins)_`)
)

func className(template string) string {
	n := classPrefix.ReplaceAllString(template, "")
	n = classSuffix.ReplaceAllString(n, "")
	n = classKind.ReplaceAllString(n, "")
	return strings.ReplaceAll(n, "_", " ")
}

func itemName(name, kind, upgradeSlot string) string {
	n := name
	switch kind {
	case "weapon":
		return strings.ToUpper(strings.ReplaceAll(strings.TrimPrefix(strings.TrimPrefix(n, "weapon_"), "WEAPON_"), "_", " "))
	case "upgrade":
		prefix := map[string]string{"optics": "optic_", "ammo": "ammo_", "magazine": "magazine_", "barrel": "barrel_",
			"underbarrel": "underbarrel_", "stock": "stock_", "siderail": "siderail_"}[upgradeSlot]
		n = strings.TrimPrefix(n, prefix)
	case "gear":
		n = gearPrefix.ReplaceAllString(n, "")
	}
	return strings.ReplaceAll(n, "_", " ")
}

// sold reports whether an item with this team access is sold to team: a
// theater that does not say (both NULL) sells to every team.
func sold(team string, security, insurgents *bool) bool {
	if security == nil && insurgents == nil {
		return true
	}
	if team == "insurgents" {
		return insurgents != nil && *insurgents
	}
	return security != nil && *security
}

// Loadout is one suggestion, as the model sees it.
type Loadout struct {
	Class   string          `json:"class"`
	Gear    []LoadoutItem   `json:"gear,omitempty"`
	Weapons []LoadoutWeapon `json:"weapons"`
	Cost    int             `json:"cost"`
}

type LoadoutItem struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Slot string `json:"slot"`
	Cost int    `json:"cost"`
}

type LoadoutWeapon struct {
	LoadoutItem
	Category    string        `json:"category"`
	Attachments []LoadoutItem `json:"attachments,omitempty"`
}

// Build styles the tool offers.
var loadoutBuilds = []string{"random", "cheap", "loaded", "minimal"}

type loadoutRequest struct {
	class    *loadoutClass
	category string // weapon class one of the weapons must have; "" for any
	budget   int
	build    string
}

func unlocked(c *loadoutClass, id string, restricted bool) bool {
	return !restricted || slices.Contains(c.Unlocked, id)
}

// weaponSlotOf is the slot a weapon takes up. Melee weapons share the
// secondary slots: every class's default buy order pairs a knife and a pistol
// with secondary_sling.
func weaponSlotOf(w *theaterWeapon) string {
	if w.Slot == "melee" {
		return "secondary"
	}
	return w.Slot
}

func slotCapacity(base map[string]int, items *theaterItems, gear []LoadoutItem) map[string]int {
	capacity := map[string]int{}
	for k, v := range base {
		capacity[k] = v
	}
	for _, g := range gear {
		for k, v := range items.Gear[g.ID].WeaponSlots {
			capacity[k] += v
		}
	}
	return capacity
}

// validateLoadout checks a loadout against the theater: everything is sold to
// the class, one gear item per gear slot, no more weapons than slots, every
// attachment fits its weapon and the others on it, and the total is within
// budget (itself never above the starting supply).
func validateLoadout(base map[string]int, m *loadoutMode, c *loadoutClass, l Loadout, budget int) error {
	items := m.items
	if budget > m.StartingSupply {
		return fmt.Errorf("budget %d is above the starting supply %d", budget, m.StartingSupply)
	}
	total := 0
	gearSlots := map[string]bool{}
	for _, g := range l.Gear {
		def, ok := items.Gear[g.ID]
		switch {
		case !ok:
			return fmt.Errorf("unknown gear %s", g.ID)
		case !unlocked(c, g.ID, def.Restricted):
			return fmt.Errorf("%s is not sold to %s", g.ID, c.Name)
		case gearSlots[def.Slot]:
			return fmt.Errorf("two gear items in slot %s", def.Slot)
		case g.Cost != def.Cost:
			return fmt.Errorf("%s cost %d, not %d", g.ID, def.Cost, g.Cost)
		}
		gearSlots[def.Slot] = true
		total += def.Cost
	}
	capacity := slotCapacity(base, items, l.Gear)
	used := map[string]int{}
	seen := map[string]bool{}
	for _, w := range l.Weapons {
		def, ok := items.Weapons[w.ID]
		switch {
		case !ok:
			return fmt.Errorf("unknown weapon %s", w.ID)
		case !unlocked(c, w.ID, def.Restricted):
			return fmt.Errorf("%s is not sold to %s", w.ID, c.Name)
		case seen[w.ID]:
			return fmt.Errorf("%s twice", w.ID)
		case w.Cost != def.Cost:
			return fmt.Errorf("%s cost %d, not %d", w.ID, def.Cost, w.Cost)
		}
		seen[w.ID] = true
		used[weaponSlotOf(def)]++
		total += def.Cost
		if err := checkAttachments(items, c, w); err != nil {
			return err
		}
		for _, a := range w.Attachments {
			total += items.Upgrades[a.ID].Cost
		}
	}
	for slot, n := range used {
		if n > capacity[slot] {
			return fmt.Errorf("%d %s weapons but %d %s slots", n, slot, capacity[slot], slot)
		}
	}
	if total != l.Cost {
		return fmt.Errorf("cost is %d, not %d", total, l.Cost)
	}
	if total > budget {
		return fmt.Errorf("cost %d is over the budget %d", total, budget)
	}
	return nil
}

func checkAttachments(items *theaterItems, c *loadoutClass, w LoadoutWeapon) error {
	slots := map[string]bool{}
	locked := map[string]bool{}
	ids := map[string]bool{}
	for _, a := range w.Attachments {
		def, ok := items.Upgrades[a.ID]
		switch {
		case !ok:
			return fmt.Errorf("unknown upgrade %s", a.ID)
		case !unlocked(c, a.ID, def.Restricted):
			return fmt.Errorf("%s is not sold to %s", a.ID, c.Name)
		case !slices.Contains(def.Weapons, w.ID):
			return fmt.Errorf("%s does not fit %s", a.ID, w.ID)
		case slots[def.Slot]:
			return fmt.Errorf("two %s upgrades on %s", def.Slot, w.ID)
		case a.Cost != def.Cost:
			return fmt.Errorf("%s cost %d, not %d", a.ID, def.Cost, a.Cost)
		}
		slots[def.Slot] = true
		ids[a.ID] = true
		if def.Locks != "" {
			locked[def.Locks] = true
		}
	}
	for _, a := range w.Attachments {
		def := items.Upgrades[a.ID]
		if locked[def.Slot] {
			return fmt.Errorf("%s is in a slot another upgrade on %s locks", a.ID, w.ID)
		}
		for _, x := range def.Excludes {
			if ids[x] {
				return fmt.Errorf("%s and %s exclude each other", a.ID, x)
			}
		}
	}
	return nil
}

// fitsAttachment reports whether upgrade id can go on w next to what is there.
func fitsAttachment(items *theaterItems, w LoadoutWeapon, id string) bool {
	def := items.Upgrades[id]
	for _, a := range w.Attachments {
		other := items.Upgrades[a.ID]
		if other.Slot == def.Slot || other.Locks == def.Slot || def.Locks == other.Slot ||
			slices.Contains(other.Excludes, id) || slices.Contains(def.Excludes, a.ID) {
			return false
		}
	}
	return true
}

// generateLoadout builds one loadout greedily: gear, then weapons slot by
// slot, then attachments, each pick only from what is still affordable and
// fits. It can fail (e.g. no weapon of the category fits the budget), so the
// caller retries.
func generateLoadout(rng *rand.Rand, base map[string]int, m *loadoutMode, req loadoutRequest) (Loadout, bool) {
	items, c := m.items, req.class
	left := req.budget
	l := Loadout{Class: c.Name}
	cheap := func(cost int) bool { return req.build != "cheap" || cost <= 1 }

	// Gear: one per slot. Armour and the vest decide what can be carried, so
	// "random" picks them most of the time and the rest half the time.
	gearBySlot := map[string][]string{}
	for _, id := range sortedKeys(items.Gear) {
		g := items.Gear[id]
		if unlocked(c, id, g.Restricted) {
			gearBySlot[g.Slot] = append(gearBySlot[g.Slot], id)
		}
	}
	for _, slot := range sortedKeys(gearBySlot) {
		chance := 0.5
		switch {
		case slot == "armor":
			chance = 1
		case req.build == "minimal":
			chance = 0
		case slot == "vest" || req.build == "loaded":
			chance = 0.85
		}
		if rng.Float64() >= chance {
			continue
		}
		// Gear that takes a weapon slot away (secondary2_sling trades the primary
		// for a second secondary) only in random builds without a category: it
		// would leave the others, and most categories, nowhere to go.
		trades := req.build == "random" && req.category == "" && rng.Float64() < 0.25
		var options []string
		for _, id := range gearBySlot[slot] {
			g := items.Gear[id]
			removes := slices.ContainsFunc(sortedKeys(g.WeaponSlots), func(k string) bool { return g.WeaponSlots[k] < 0 })
			if g.Cost <= left && cheap(g.Cost) && (!removes || trades) {
				options = append(options, id)
			}
		}
		if len(options) == 0 {
			continue
		}
		id := options[rng.IntN(len(options))]
		g := items.Gear[id]
		l.Gear = append(l.Gear, LoadoutItem{ID: id, Name: g.Name, Slot: g.Slot, Cost: g.Cost})
		left -= g.Cost
	}
	capacity := slotCapacity(base, items, l.Gear)

	// Weapons available to the class, by the slot they take up.
	bySlot := map[string][]string{}
	for _, id := range sortedKeys(items.Weapons) {
		w := items.Weapons[id]
		if unlocked(c, id, w.Restricted) {
			bySlot[weaponSlotOf(w)] = append(bySlot[weaponSlotOf(w)], id)
		}
	}
	taken := map[string]bool{}
	add := func(id string) {
		w := items.Weapons[id]
		l.Weapons = append(l.Weapons, LoadoutWeapon{
			LoadoutItem: LoadoutItem{ID: id, Name: w.Name, Slot: w.Slot, Cost: w.Cost}, Category: w.Class})
		left -= w.Cost
		taken[id] = true
		capacity[weaponSlotOf(w)]--
	}
	pick := func(slot string, want func(*theaterWeapon) bool) bool {
		if capacity[slot] <= 0 {
			return false
		}
		var options []string
		for _, id := range bySlot[slot] {
			if w := items.Weapons[id]; !taken[id] && w.Cost <= left && cheap(w.Cost) && want(w) {
				options = append(options, id)
			}
		}
		if len(options) == 0 {
			return false
		}
		add(options[rng.IntN(len(options))])
		return true
	}
	anyWeapon := func(*theaterWeapon) bool { return true }

	// The requested category goes first, so the budget is spent on it, and in
	// the first slot that has weapons of it (TUG files the odd launcher under a
	// rifle class; a sniper rifle should still be a primary).
	if req.category != "" {
		isCategory := func(w *theaterWeapon) bool { return w.Class == req.category }
		placed := false
		for _, slot := range []string{"primary", "secondary", "explosive"} {
			if slices.ContainsFunc(bySlot[slot], func(id string) bool { return isCategory(items.Weapons[id]) }) {
				placed = pick(slot, isCategory)
				break
			}
		}
		if !placed {
			return l, false
		}
	}
	// Then a primary and a sidearm, which every build has when it can.
	if !slices.ContainsFunc(l.Weapons, func(w LoadoutWeapon) bool { return w.Slot == "primary" }) {
		pick("primary", anyWeapon)
	}
	pick("secondary", func(w *theaterWeapon) bool { return w.Class == "pistol" })
	if req.build != "minimal" {
		for capacity["secondary"] > 0 && rng.Float64() < 0.6 {
			if !pick("secondary", anyWeapon) {
				break
			}
		}
		for capacity["primary"] > 0 && rng.Float64() < 0.3 {
			if !pick("primary", anyWeapon) {
				break
			}
		}
		chance := 0.7
		if req.build == "loaded" {
			chance = 1
		}
		for capacity["explosive"] > 0 && rng.Float64() < chance {
			if !pick("explosive", anyWeapon) {
				break
			}
		}
	}

	// Attachments.
	if req.build != "minimal" {
		for i := range l.Weapons {
			w := &l.Weapons[i]
			var options []string
			for _, id := range sortedKeys(items.Upgrades) {
				u := items.Upgrades[id]
				if unlocked(c, id, u.Restricted) && slices.Contains(u.Weapons, w.ID) {
					options = append(options, id)
				}
			}
			rng.Shuffle(len(options), func(a, b int) { options[a], options[b] = options[b], options[a] })
			chance := 0.4
			switch req.build {
			case "loaded":
				chance = 1
			case "cheap":
				chance = 0.3
			}
			for _, id := range options {
				u := items.Upgrades[id]
				if u.Cost > left || (req.build == "cheap" && u.Cost > 0) || rng.Float64() >= chance || !fitsAttachment(items, *w, id) {
					continue
				}
				w.Attachments = append(w.Attachments, LoadoutItem{ID: id, Name: u.Name, Slot: u.Slot, Cost: u.Cost})
				left -= u.Cost
			}
		}
	}

	l.Cost = req.budget - left
	return l, len(l.Weapons) > 0
}

// suggestLoadouts makes up to count valid loadouts. A request nothing can
// satisfy is an error the model can relay.
func suggestLoadouts(rng *rand.Rand, m *loadoutMode, class *loadoutClass, category string, budget int, build string, count int) ([]Loadout, error) {
	var out []Loadout
	for attempt := 0; attempt < count*50 && len(out) < count; attempt++ {
		c := class
		if c == nil {
			c = m.Classes[rng.IntN(len(m.Classes))]
		}
		req := loadoutRequest{class: c, category: category, budget: budget, build: build}
		l, ok := generateLoadout(rng, baseWeaponSlots, m, req)
		if !ok {
			continue
		}
		if err := validateLoadout(baseWeaponSlots, m, c, l, budget); err != nil {
			// A bug in the generator, never something to show: skip it.
			continue
		}
		out = append(out, l)
	}
	if len(out) == 0 {
		return nil, errors.New("no valid loadout fits those choices; try another class, category or a bigger budget")
	}
	return out, nil
}

// loadoutRulesCache keeps each server's rules for loadoutRulesTTL, so a
// conversation asking for several loadouts reads the database once.
type loadoutRulesCache struct {
	db      statsDB
	schemas map[string]string
	mu      sync.Mutex
	entries map[string]loadoutRulesEntry
}

type loadoutRulesEntry struct {
	rules *loadoutRules
	at    time.Time
}

func (c *loadoutRulesCache) get(ctx context.Context, server string) (*loadoutRules, error) {
	c.mu.Lock()
	e, ok := c.entries[server]
	c.mu.Unlock()
	if ok && time.Since(e.at) < loadoutRulesTTL {
		return e.rules, nil
	}
	rules, err := c.db.LoadoutRules(ctx, c.schemas[server])
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	c.entries[server] = loadoutRulesEntry{rules: rules, at: time.Now()}
	c.mu.Unlock()
	return rules, nil
}

// loadoutsOffered reports whether random_loadout is in the toolset: it reads
// the stats database, so it is offered wherever query_stats is.
func loadoutsOffered(cfg *Config) bool {
	return len(cfg.statsDBServers()) > 0
}

func (ts *Toolset) addLoadoutTool(cfg *Config, db statsDB) {
	servers := cfg.statsDBServers()
	if db == nil || len(servers) == 0 {
		return
	}
	cache := &loadoutRulesCache{db: db, schemas: map[string]string{}, entries: map[string]loadoutRulesEntry{}}
	for _, name := range servers {
		cache.schemas[name] = cfg.Servers[name].StatsDBSchema
	}

	ts.add("random_loadout",
		"Suggest random loadouts that are valid on a server: every item is one the class can buy there, the weapons fit the slots the chosen gear gives, "+
			"every attachment fits its weapon (one per attachment slot, none that exclude each other) and the total supply cost is within the budget. "+
			"The rules are the theater the server last ran in that game mode, as its stats database recorded it. Use it for requests like \"give me a random sniper loadout\" or \"a cheap breacher kit\". "+
			"These are only suggestions in text: nothing is applied in game, and players buy them themselves in the loadout menu. It knows nothing about who is asking, so never tie a suggestion to a player's account or saved loadouts. "+
			"Show each loadout as a short list (class, gear, each weapon with its attachments) with its total cost out of the starting supply; ids are theater names, names are tidied theater names for showing. "+
			"The result lists the mode's classes and weapon categories; an unknown class, category or mode is an error that lists the valid ones.",
		map[string]any{
			"server":   enumProp("Which server's theater. Default "+servers[0]+".", servers),
			"mode":     prop("string", "Game mode (checkpoint, survival, ...); classes and prices differ by mode. Default: the mode the server played most recently."),
			"class":    prop("string", "Class (squad role) name, whole or in part, e.g. rifleman or medic. Omit for a random class per loadout."),
			"category": prop("string", "A weapon category the loadout must include, e.g. sniper_rifle, lmg, shotgun, smg, launcher. Omit for any."),
			"budget":   intProp("Most supply to spend. Defaults to, and can't exceed, the mode's starting supply.", 0, 1000),
			"build":    enumProp("random (default); cheap (cost-0/1 items, free attachments only); loaded (fill every slot and attachment it can afford); minimal (armour, one primary and a pistol, nothing else).", loadoutBuilds),
			"count":    intProp("How many loadouts (default 1).", 1, 5),
		}, nil,
		func(ctx context.Context, _ *toolContext, raw json.RawMessage) (any, error) {
			var in struct {
				Server, Mode, Class, Category, Build string
				Budget, Count                        int
			}
			if err := decode(raw, &in); err != nil {
				return nil, err
			}
			server := pickServer(in.Server, servers[0])
			if !slices.Contains(servers, server) {
				return nil, fmt.Errorf("no loadout rules for server %q (servers: %s)", in.Server, strings.Join(servers, ", "))
			}
			rules, err := cache.get(ctx, server)
			if err != nil {
				return nil, err
			}
			if len(rules.Modes) == 0 {
				return nil, fmt.Errorf("%s hasn't recorded a theater yet; loadouts are available once it has played a map with players since theater recording began", server)
			}
			m := rules.Modes[0]
			if name := strings.ToLower(strings.TrimSpace(in.Mode)); name != "" {
				if m = rules.mode(name); m == nil {
					return nil, fmt.Errorf("%s has no recorded theater for mode %q (it has: %s)", server, in.Mode, strings.Join(rules.modeNames(), ", "))
				}
			}
			if len(m.Classes) == 0 {
				return nil, fmt.Errorf("%s %s: the recorded theater has no classes for the %s team", server, m.Mode, m.Team)
			}
			var class *loadoutClass
			if strings.TrimSpace(in.Class) != "" {
				if class, err = m.findClass(in.Class); err != nil {
					return nil, err
				}
			}
			category := strings.ToLower(strings.TrimSpace(in.Category))
			if category != "" && !slices.Contains(m.categories(), category) {
				return nil, fmt.Errorf("no weapon category %q in %s %s; the categories are: %s", in.Category, server, m.Mode, strings.Join(m.categories(), ", "))
			}
			build := in.Build
			if build == "" {
				build = "random"
			}
			if !slices.Contains(loadoutBuilds, build) {
				return nil, fmt.Errorf("build must be one of %s", strings.Join(loadoutBuilds, ", "))
			}
			budget := m.StartingSupply
			note := ""
			if in.Budget > 0 && in.Budget < budget {
				budget = in.Budget
			} else if in.Budget > budget {
				note = fmt.Sprintf("The budget was capped at the starting supply, %d.", budget)
			}
			count := in.Count
			if count <= 0 {
				count = 1
			}
			count = min(count, 5)
			loadouts, err := suggestLoadouts(rand.New(rand.NewPCG(rand.Uint64(), rand.Uint64())), m, class, category, budget, build, count)
			if err != nil {
				return nil, err
			}
			out := map[string]any{
				"server": server, "mode": m.Mode, "team": m.Team,
				"starting_supply": m.StartingSupply, "budget": budget, "loadouts": loadouts,
				"classes": m.classNames(), "categories": m.categories(),
				"rules_from": map[string]any{"theater_version_id": m.TheaterVersion, "map_started_at": m.PlayedAt.UTC().Format(time.RFC3339)},
			}
			if note != "" {
				out["note"] = note
			}
			return out, nil
		})
}
