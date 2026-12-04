package main

import (
	"context"
	"errors"
	"fmt"
	"math"
	"math/rand/v2"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// suggest_loadout suggests loadouts a class could actually buy on a server,
// picked from how lives with each item went there (loadoutstats.go). It is
// text only: nothing is applied in game, and it knows nothing about who is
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
	names map[string]string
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
	ID        string
	Name      string
	PrintName string
	Unlocked  []string
}

type theaterItems struct {
	Weapons  map[string]*theaterWeapon
	Upgrades map[string]*theaterUpgrade
	Gear     map[string]*theaterGear
}

type theaterWeapon struct {
	Name       string
	EngineID   int
	PrintName  string
	Slot       string
	Class      string
	Cost       int
	Restricted bool
}

type theaterUpgrade struct {
	Name       string
	EngineID   int
	PrintName  string
	Slot       string
	Cost       int
	Weapons    []string
	Restricted bool
	Excludes   []string
	Locks      string
}

type theaterGear struct {
	Name        string
	EngineID    int
	PrintName   string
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
	names := func(c *loadoutClass) []string {
		return []string{strings.ToLower(c.Name), className(c.ID), strings.ToLower(c.ID)}
	}
	for _, c := range m.Classes {
		if slices.Contains(names(c), q) {
			return c, nil
		}
	}
	var matches []*loadoutClass
	for _, c := range m.Classes {
		if slices.ContainsFunc(names(c), func(n string) bool { return strings.Contains(n, q) }) {
			matches = append(matches, c)
		}
	}
	if len(matches) == 1 {
		return matches[0], nil
	}
	return nil, fmt.Errorf("no single class matches %q in %s; the classes are: %s", query, m.Mode, strings.Join(m.classNames(), ", "))
}

// applyNames replaces the tidied names with the game's English text where the
// database has it (localised_names). Shared item tables are only touched once.
func (m *loadoutMode) applyNames(names map[string]string) {
	if len(names) == 0 {
		return
	}
	lookup := func(token string) string {
		return names[strings.ToLower(strings.TrimPrefix(strings.TrimSpace(token), "#"))]
	}
	for _, w := range m.items.Weapons {
		if n := lookup(w.PrintName); n != "" {
			w.Name = n
		}
	}
	for _, u := range m.items.Upgrades {
		if n := lookup(u.PrintName); n != "" {
			u.Name = n
		}
	}
	for _, g := range m.items.Gear {
		if n := lookup(g.PrintName); n != "" {
			g.Name = n
		}
	}
	// TUG's classes share squad-role names ("Weapons Specialist" is a rifleman,
	// a breacher and more), so a class only takes its English name when no
	// other class of the mode has the same one.
	count := map[string]int{}
	for _, c := range m.Classes {
		count[lookup(c.PrintName)]++
	}
	for _, c := range m.Classes {
		if n := lookup(c.PrintName); n != "" && count[n] == 1 {
			c.Name = n
		}
	}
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
	// Code is what a player types after !loadcode in game to buy it, where
	// the server takes codes (loadoutcode.go).
	Code string `json:"code,omitempty"`
}

type LoadoutItem struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Slot string `json:"slot"`
	Cost int    `json:"cost"`
	// Stats is how lives with the item went, when enough players used it.
	Stats *itemEvidence `json:"stats,omitempty"`
}

type LoadoutWeapon struct {
	LoadoutItem
	Category    string        `json:"category"`
	Attachments []LoadoutItem `json:"attachments,omitempty"`
}

// Build styles the tool offers.
var loadoutBuilds = []string{"balanced", "cheap", "loaded", "minimal"}

type loadoutRequest struct {
	class    *loadoutClass
	category string // weapon class one of the weapons must have; "" for any
	budget   int
	build    string
	// scorer weights the picks; nil picks uniformly.
	scorer *loadoutScorer
}

// drawTemperature spreads the picks within one Thompson draw a little, so the
// candidates for it differ; the draw itself is the real variety.
const drawTemperature = 0.05

func (r loadoutRequest) temperature() float64 {
	if r.scorer.active() {
		return drawTemperature
	}
	return 0
}

// cosmetic reports whether an upgrade only changes the look: a free
// "aesthetic" one (weapon skins). Paid ones in that slot are perks.
func cosmetic(u *theaterUpgrade) bool {
	return u.Slot == "aesthetic" && u.Cost == 0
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
	// "balanced" picks them most of the time and the rest half the time.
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
		trades := req.build == "balanced" && req.category == "" && rng.Float64() < 0.25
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
		id := weightedOrder(rng, options, func(id string) float64 { return req.scorer.itemValue(id, "gear/"+slot, items.Gear[id].Cost) }, req.temperature())[0]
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
		add(weightedOrder(rng, options, func(id string) float64 { return req.scorer.itemValue(id, "weapon/"+slot, items.Weapons[id].Cost) }, req.temperature())[0])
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
				if unlocked(c, id, u.Restricted) && slices.Contains(u.Weapons, w.ID) && !cosmetic(u) {
					options = append(options, id)
				}
			}
			options = weightedOrder(rng, options, func(id string) float64 {
				return req.scorer.upgradeValue(w.ID, id, items.Upgrades[id].Slot, items.Upgrades[id].Cost)
			}, req.temperature())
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

// suggestLoadouts makes up to count valid loadouts. With an active scorer,
// each one comes from its own Thompson draw: many candidates are generated
// under the draw and the best under it is kept (one with weapons not already
// shown, while there are others). A request nothing can satisfy is an error
// the model can relay.
func suggestLoadouts(rng *rand.Rand, m *loadoutMode, class *loadoutClass, category string, budget int, build string, count int,
	scorerFor func(*loadoutClass) *loadoutScorer) ([]Loadout, error) {
	const candidatesPerLoadout = 40
	weaponsOf := func(l Loadout) string {
		var ids []string
		for _, w := range l.Weapons {
			ids = append(ids, w.ID)
		}
		return l.Class + ":" + strings.Join(ids, ",")
	}
	var out []Loadout
	shown := map[string]bool{}
	for n := 0; n < count; n++ {
		// One class per loadout, when none was asked for.
		c := class
		if c == nil {
			c = m.Classes[rng.IntN(len(m.Classes))]
		}
		scorer := scorerFor(c)
		scorer.startDraw(rng)
		var best *Loadout
		bestValue, bestFresh := math.Inf(-1), false
		tries := candidatesPerLoadout
		if !scorer.active() {
			tries = 1
		}
		for attempt := 0; attempt < tries*25 && tries > 0; attempt++ {
			req := loadoutRequest{class: c, category: category, budget: budget, build: build, scorer: scorer}
			l, ok := generateLoadout(rng, baseWeaponSlots, m, req)
			if !ok {
				continue
			}
			if err := validateLoadout(baseWeaponSlots, m, c, l, budget); err != nil {
				// A bug in the generator, never something to show: skip it.
				continue
			}
			tries--
			value := 0.0
			if scorer != nil {
				value = scorer.loadoutValue(&l)
			}
			fresh := !shown[weaponsOf(l)]
			if best == nil || (fresh && !bestFresh) || (fresh == bestFresh && value > bestValue) {
				best, bestValue, bestFresh = &l, value, fresh
			}
		}
		scorer.endDraw()
		if best == nil {
			continue
		}
		if scorer != nil {
			scorer.loadoutValue(best) // evidence at the means
		}
		shown[weaponsOf(*best)] = true
		out = append(out, *best)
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
