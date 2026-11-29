package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math"
	"math/rand/v2"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

// tinyMode is a theater with three rifles (two take an optic or a skin), a
// pistol, a knife, two armours and a sling, for one unrestricted class.
func tinyMode() (*loadoutMode, *loadoutClass) {
	items := &theaterItems{
		Weapons: map[string]*theaterWeapon{
			"weapon_good":  {Name: "GOOD", Slot: "primary", Class: "rifle", Cost: 2, EngineID: 3},
			"weapon_plain": {Name: "PLAIN", Slot: "primary", Class: "rifle", Cost: 2, EngineID: 4},
			"weapon_cheap": {Name: "CHEAP", Slot: "primary", Class: "rifle", Cost: 0, EngineID: 5},
			"weapon_m9":    {Name: "M9", Slot: "secondary", Class: "pistol", Cost: 1, EngineID: 6},
			"weapon_kabar": {Name: "KABAR", Slot: "melee", Class: "melee", Cost: 0, EngineID: 7},
		},
		Upgrades: map[string]*theaterUpgrade{
			"optic_red": {Name: "red", Slot: "optics", Cost: 1, Weapons: []string{"weapon_good", "weapon_plain"}, EngineID: 10},
			"skin_gold": {Name: "gold", Slot: "aesthetic", Cost: 0, Weapons: []string{"weapon_good", "weapon_plain"}, EngineID: 11},
		},
		Gear: map[string]*theaterGear{
			"armor_light": {Name: "light", Slot: "armor", Cost: 1, EngineID: 1},
			"armor_heavy": {Name: "heavy", Slot: "armor", Cost: 3, EngineID: 2},
			"sling":       {Name: "sling", Slot: "misc1", Cost: 0, EngineID: 8, WeaponSlots: map[string]int{"secondary": 1}},
		},
	}
	c := &loadoutClass{ID: "template_rifleman", Name: "rifleman"}
	return &loadoutMode{Mode: "checkpoint", Team: "security", StartingSupply: 20, Classes: []*loadoutClass{c}, items: items}, c
}

// synthLife is one life for statsFromLives, as the SQL would see it.
type synthLife struct {
	steam     int
	class     string
	rng, mapN string
	items     []string
	ups       []upgradeKey
	lift      [nMetrics]float64
}

func liftKills(k float64) [nMetrics]float64 {
	out := [nMetrics]float64{1, 1, 1, 1, 1, 1}
	out[mKills] = k
	return out
}

// statsFromLives sums lives into the scopes the query makes, each of weight 1.
func statsFromLives(lives []synthLife) *loadoutStats {
	st := newLoadoutStats(time.Now().AddDate(0, 0, -loadoutStatsDays), time.Now())
	players := map[string]map[int]bool{}
	addStat := func(s *lifeStat, l synthLife, key string) {
		s.Lives++
		s.W++
		for m := range nMetrics {
			s.Y[m] += l.lift[m]
			s.Q[m] += (l.lift[m] - 1) * (l.lift[m] - 1)
		}
		if players[key] == nil {
			players[key] = map[int]bool{}
		}
		players[key][l.steam] = true
		s.Players = len(players[key])
	}
	for _, l := range lives {
		keys := []statKey{{}, {Class: l.class}}
		if l.rng != "" {
			keys = append(keys, statKey{Class: l.class, Range: l.rng})
		}
		if l.mapN != "" {
			keys = append(keys, statKey{Class: l.class, Range: l.rng, Map: l.mapN})
		}
		for _, k := range keys {
			sc := st.scope(k)
			kk := fmt.Sprint(k)
			addStat(&sc.Totals, l, kk)
			for _, it := range l.items {
				s := sc.Items[it]
				addStat(&s, l, kk+"i"+it)
				sc.Items[it] = s
			}
			for _, u := range l.ups {
				s := sc.Upgrades[u]
				addStat(&s, l, kk+"u"+u.Weapon+u.Upgrade)
				sc.Upgrades[u] = s
			}
			for i, a := range l.items {
				for _, b := range l.items[i+1:] {
					sc.Pairs[newPairKey(a, b)]++
				}
			}
		}
	}
	return st
}

// repeatLives makes n lives spread over players players.
func repeatLives(n, players int, f func(i int) synthLife) []synthLife {
	var out []synthLife
	for i := range n {
		l := f(i)
		// Not i % players: lives picked by i % k would all be one player's.
		l.steam = (i*31 + i/players) % players
		if l.class == "" {
			l.class = "template_rifleman"
		}
		out = append(out, l)
	}
	return out
}

func primaries(t *testing.T, m *loadoutMode, c *loadoutClass, st *loadoutStats, o scorerOptions, n int) map[string]int {
	t.Helper()
	rng := rand.New(rand.NewPCG(7, 9))
	got := map[string]int{}
	budget := m.StartingSupply
	if o.budget > 0 {
		budget = o.budget
	}
	for range n {
		ls, err := suggestLoadouts(rng, m, c, "", budget, "balanced", 1, func(c *loadoutClass) *loadoutScorer {
			return newLoadoutScorer(st, m, c, o)
		})
		if err != nil {
			t.Fatal(err)
		}
		for _, w := range ls[0].Weapons {
			if w.Slot == "primary" {
				got[w.ID]++
			}
		}
	}
	return got
}

// goodAndPlain: the good rifle's lives get 60% more kills, but few carry it.
func goodAndPlain(players int) *loadoutStats {
	return statsFromLives(repeatLives(1000, players, func(i int) synthLife {
		if i%10 == 0 {
			return synthLife{items: []string{"weapon_good", "weapon_m9"}, lift: liftKills(1.6)}
		}
		return synthLife{items: []string{"weapon_plain", "weapon_m9"}, lift: liftKills(0.95)}
	}))
}

func TestScorerPicks(t *testing.T) {
	m, c := tinyMode()
	st := goodAndPlain(10)
	opt := func(pick string) scorerOptions {
		return scorerOptions{pick: pick, focus: "kills", variety: loadoutVariety["low"]}
	}
	if got := primaries(t, m, c, st, opt("best"), 30); got["weapon_good"] < 28 {
		t.Errorf("best: %v", got)
	}
	if got := primaries(t, m, c, st, opt("underrated"), 30); got["weapon_good"] < 28 {
		t.Errorf("underrated: %v", got)
	}
	if got := primaries(t, m, c, st, opt("popular"), 30); got["weapon_plain"] < 28 {
		t.Errorf("popular: %v", got)
	}
	if got := primaries(t, m, c, st, opt("random"), 90); got["weapon_good"] < 15 || got["weapon_plain"] < 15 {
		t.Errorf("random should ignore the stats: %v", got)
	}

	// Two players are no data: no effect, no stats shown.
	few := goodAndPlain(2)
	s := newLoadoutScorer(few, m, c, opt("best"))
	if v := s.item("weapon_good", "weapon/primary"); v.evidence != nil || s.model.Beta["weapon_good"] != [nMetrics]float64{} {
		t.Errorf("two players: %+v, beta %v", v, s.model.Beta["weapon_good"])
	}

	// A few lives barely move an item.
	s = newLoadoutScorer(statsFromLives(repeatLives(3, 3, func(int) synthLife {
		return synthLife{items: []string{"weapon_good"}, lift: liftKills(3)}
	})), m, c, opt("best"))
	if b := s.model.Beta["weapon_good"][mKills]; b <= 0 || b > 0.25 {
		t.Errorf("3 lives at 3x: effect %.3f", b)
	}

	// Evidence: raw numbers of the narrowest scope with enough players.
	s = newLoadoutScorer(st, m, c, opt("best"))
	ev := s.item("weapon_good", "weapon/primary").evidence
	if ev == nil || ev.Scope != "rifleman" || ev.Lives != 100 || ev.Players != 10 || ev.VsAvg["kills"] != "+60%" || ev.UsedIn != "10% of rifleman lives" {
		t.Errorf("evidence: %+v", ev)
	}
	if _, ok := ev.VsAvg["team_kills"]; ok {
		t.Error("team kills shown though they're average")
	}
}

// An item always carried with a good one doesn't take its credit.
func TestJointModelSeparatesItems(t *testing.T) {
	m, c := tinyMode()
	st := statsFromLives(repeatLives(800, 20, func(i int) synthLife {
		switch i % 4 {
		case 0, 1: // the good rifle, always with heavy armour
			return synthLife{items: []string{"weapon_good", "armor_heavy"}, lift: liftKills(1.6)}
		case 2:
			return synthLife{items: []string{"weapon_plain", "armor_heavy"}, lift: liftKills(1)}
		}
		return synthLife{items: []string{"weapon_plain", "armor_light"}, lift: liftKills(1)}
	}))
	marginal := st.get(statKey{}).Items["armor_heavy"].mean()[mKills]
	s := newLoadoutScorer(st, m, c, scorerOptions{pick: "best", focus: "kills", variety: 0.6})
	beta := func(id string) float64 { return s.model.Beta[id][mKills] }
	// Effects are against an average life: the good rifle is well above the
	// plain one, and the armours are about level.
	if good, plain, heavy, light := beta("weapon_good"), beta("weapon_plain"), beta("armor_heavy"), beta("armor_light"); marginal < 1.35 || good-plain < 0.4 || math.Abs(heavy-light) > 0.1 {
		t.Errorf("heavy armour's lives average %.2f; the model: good %+.2f, plain %+.2f, heavy %+.2f, light %+.2f", marginal, good, plain, heavy, light)
	}
}

// Variety: an untested rifle is tried more often the higher it is.
func TestThompsonTriesUntestedItems(t *testing.T) {
	m, c := tinyMode()
	delete(m.items.Weapons, "weapon_cheap")
	// Plain is known to be about average; good has no lives at all.
	// Lives vary as real ones do: kills lifts of 0.6 and 1.44, averaging 1.02.
	st := statsFromLives(repeatLives(400, 10, func(i int) synthLife {
		return synthLife{items: []string{"weapon_plain", "weapon_m9"}, lift: liftKills([]float64{0.6, 1.44}[i%2])}
	}))
	low := primaries(t, m, c, st, scorerOptions{pick: "best", focus: "kills", variety: loadoutVariety["low"]}, 100)
	high := primaries(t, m, c, st, scorerOptions{pick: "best", focus: "kills", variety: loadoutVariety["high"]}, 100)
	if high["weapon_good"] <= low["weapon_good"] || high["weapon_good"] < 5 {
		t.Errorf("untested rifle picked %d times at low variety, %d at high", low["weapon_good"], high["weapon_good"])
	}
}

// With a budget, an equal but cheaper item wins; skins are never suggested.
func TestCostAndCosmetics(t *testing.T) {
	m, c := tinyMode()
	st := statsFromLives(repeatLives(600, 10, func(i int) synthLife {
		return synthLife{items: []string{[]string{"weapon_good", "weapon_cheap"}[i%2], "weapon_m9"}, lift: liftKills(1)}
	}))
	got := primaries(t, m, c, st, scorerOptions{pick: "best", focus: "kills", variety: loadoutVariety["low"], budget: 4, costMatters: true}, 40)
	if got["weapon_cheap"] < 30 {
		t.Errorf("with a budget of 4: %v", got)
	}
	rng := rand.New(rand.NewPCG(3, 3))
	for range 200 {
		l, ok := generateLoadout(rng, baseWeaponSlots, m, loadoutRequest{class: c, budget: 20, build: "loaded"})
		if !ok {
			continue
		}
		for _, w := range l.Weapons {
			for _, a := range w.Attachments {
				if a.ID == "skin_gold" {
					t.Fatalf("a skin was suggested: %+v", l)
				}
			}
		}
	}
}

func TestLoadoutCode(t *testing.T) {
	if got := crc16CCITT([]byte("123456789")); got != 0x29B1 {
		t.Fatalf("crc %#x", got)
	}
	// LoadoutSaverSlots.md's worked example.
	m := &loadoutMode{items: &theaterItems{
		Gear:     map[string]*theaterGear{"sec_heavy_armor": {EngineID: 5}},
		Weapons:  map[string]*theaterWeapon{"weapon_m4a1": {EngineID: 12, Slot: "primary"}, "weapon_kabar": {EngineID: 20, Slot: "melee"}},
		Upgrades: map[string]*theaterUpgrade{"optic_aimpoint": {EngineID: 40}},
	}}
	l := Loadout{Gear: []LoadoutItem{{ID: "sec_heavy_armor"}},
		Weapons: []LoadoutWeapon{{LoadoutItem: LoadoutItem{ID: "weapon_m4a1"}, Attachments: []LoadoutItem{{ID: "optic_aimpoint"}}}, {LoadoutItem: LoadoutItem{ID: "weapon_kabar"}}}}
	if got := loadoutCode(m, l); got != "AQEFAgwDKGdZ" {
		t.Errorf("code %q, want AQEFAgwDKGdZ (the knife left out)", got)
	}
	m.items.Upgrades["optic_aimpoint"].EngineID = 0
	if got := loadoutCode(m, l); got != "" {
		t.Errorf("an item without an engine id gave %q", got)
	}
}

func TestMatchItem(t *testing.T) {
	if got, err := matchItem("attachment", "aimpoint", map[string]string{"optic_aimpoint": "Red Dot", "optic_2xaimpoint": "2x Red Dot"}); err != nil || got != "optic_aimpoint" {
		t.Errorf("aimpoint: %q %v", got, err)
	}
	cands := map[string]string{"weapon_m4a1": "M4A1", "weapon_m4a1sopmod": "M4A1 SOPMOD", "weapon_akm": "AKM", "weapon_m9": "Beretta M9"}
	for q, want := range map[string]string{"m4a1": "weapon_m4a1", "M4A1 SOPMOD": "weapon_m4a1sopmod", "ak": "weapon_akm", "beretta": "weapon_m9", "weapon_m9": "weapon_m9"} {
		if got, err := matchItem("weapon", q, cands); err != nil || got != want {
			t.Errorf("%q: %q %v", q, got, err)
		}
	}
	if _, err := matchItem("weapon", "m", cands); err == nil || !strings.Contains(err.Error(), "could be") {
		t.Errorf("ambiguous: %v", err)
	}
	if _, err := matchItem("weapon", "railgun", cands); err == nil {
		t.Error("unknown: no error")
	}
}

func TestImprovements(t *testing.T) {
	m, c := tinyMode()
	st := goodAndPlain(10)
	s := newLoadoutScorer(st, m, c, scorerOptions{pick: "best", focus: "kills"})
	l := Loadout{Class: c.Name, Gear: []LoadoutItem{m.gearItem("armor_light")},
		Weapons: []LoadoutWeapon{m.weaponItem("weapon_plain"), m.weaponItem("weapon_m9")}}
	l.Weapons[0].Attachments = []LoadoutItem{m.upgradeItem("optic_red")}
	l.recost()
	got := improvements(m, c, s, l, m.StartingSupply, 5)
	if len(got) == 0 || got[0].Change != "swap PLAIN for GOOD" || got[0].Stats == nil {
		t.Fatalf("improvements: %+v", got)
	}
	for _, ch := range got {
		if strings.Contains(ch.Change, "gold") {
			t.Errorf("suggested a skin: %s", ch.Change)
		}
	}
}

func TestSpearman(t *testing.T) {
	if r := spearman([]float64{1, 2, 3, 4}, []float64{10, 20, 30, 40}); math.Abs(r-1) > 1e-9 {
		t.Errorf("perfect: %v", r)
	}
	if r := spearman([]float64{1, 2, 3, 4}, []float64{4, 3, 2, 1}); math.Abs(r+1) > 1e-9 {
		t.Errorf("reversed: %v", r)
	}
}

func TestApplyNames(t *testing.T) {
	m, c := tinyMode()
	m.items.Weapons["weapon_good"].PrintName = "#Good_Rifle"
	c.PrintName = "#squad_rifleman"
	m.applyNames(map[string]string{"good_rifle": "Good Rifle Mk II", "squad_rifleman": "Rifleman"})
	if m.items.Weapons["weapon_good"].Name != "Good Rifle Mk II" || c.Name != "Rifleman" {
		t.Errorf("names: %q %q", m.items.Weapons["weapon_good"].Name, c.Name)
	}
	if got, err := m.findClass("rifleman"); err != nil || got != c {
		t.Errorf("findClass after renaming: %v", err)
	}
	// Classes sharing a squad-role name keep their own.
	breacher := &loadoutClass{ID: "template_breacher", Name: "breacher", PrintName: "#squad_spec"}
	medic := &loadoutClass{ID: "template_medic", Name: "medic", PrintName: "#squad_spec"}
	m.Classes = append(m.Classes, breacher, medic)
	m.applyNames(map[string]string{"squad_spec": "Weapons Specialist"})
	if breacher.Name != "breacher" || medic.Name != "medic" {
		t.Errorf("shared names: %q %q", breacher.Name, medic.Name)
	}
}

func TestWeightedOrder(t *testing.T) {
	rng := rand.New(rand.NewPCG(1, 1))
	first := map[string]int{}
	for range 2000 {
		first[weightedOrder(rng, []string{"a", "b"}, func(id string) float64 { return map[string]float64{"a": 0.1}[id] }, 0.1)[0]]++
	}
	// Weights e^1 : 1, so a comes first about 73% of the time.
	if p := float64(first["a"]) / 2000; p < 0.68 || p > 0.78 {
		t.Errorf("a first %.2f of the time", p)
	}
}

// ---------------------------------------------------------------------------
// Against a database migrated like production
// ---------------------------------------------------------------------------

// seedLives records play the way gg2_stats2 does: one ended checkpoint round
// on ministry, in the given theater version, where three regular players
// each have 12 lives. Lives with good (and its optic) get 2 enemy kills at 7.6
// m, lives with plain none but a revive; every life lasts 50 s (the last,
// spawned at 1110 s, isn't killed and ends with the round at 1160 s). Two
// players are left out: one with too few lives and one on the insurgents.
func seedLives(t *testing.T, gameURL string, version int, good, plain, optic string) {
	t.Helper()
	ctx := context.Background()
	game, err := pgx.Connect(ctx, gameURL)
	if err != nil {
		t.Fatal(err)
	}
	defer game.Close(ctx)
	run := func(q string, args ...any) {
		t.Helper()
		if _, err := game.Exec(ctx, q, args...); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	var round int64
	if err := game.QueryRow(ctx, `SELECT stats_round_id(now() - interval '1 day', 'test', 'test', now() - interval '1 day', 'ministry', 'checkpoint',
		'theater_tug_nvg_default', 1, 1::smallint, now() - interval '1 day')`).Scan(&round); err != nil {
		t.Fatal(err)
	}
	run(`UPDATE rounds SET ended_at = started_at + interval '1160 seconds' WHERE round_id = $1`, round)
	run(`UPDATE map_runs SET theater_version_id = $2 WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = $1)`, round, version)
	run(`INSERT INTO items (item_name) SELECT unnest($1::text[]) ON CONFLICT DO NOTHING`, []string{good, plain, optic, "weapon_m9"})
	type player struct {
		id    int64
		lives int
		team  string
	}
	run(`INSERT INTO players (steam_id) SELECT generate_series(101, 105) ON CONFLICT DO NOTHING`)
	for _, p := range []player{{101, 12, "security"}, {102, 12, "security"}, {103, 12, "security"}, {104, 2, "security"}, {105, 12, "insurgents"}} {
		run(`INSERT INTO player_spans (round_id, steam_id, started_at, ended_at, team, class_template)
			SELECT $1, $2, r.started_at, r.ended_at, $3::team, 'template_rifleman_security_coop' FROM rounds r WHERE r.round_id = $1`, round, p.id, p.team)
		for j := range p.lives {
			at := fmt.Sprintf("(SELECT started_at FROM rounds WHERE round_id = %d) + interval '%d seconds'", round, 10+100*j)
			var spawn int64
			if err := game.QueryRow(ctx, `INSERT INTO spawns (round_id, steam_id, spawned_at) VALUES ($1, $2, `+at+`) RETURNING spawn_id`, round, p.id).Scan(&spawn); err != nil {
				t.Fatal(err)
			}
			weapon := plain
			if j%2 == 0 {
				weapon = good
			}
			run(`INSERT INTO spawn_items (spawn_id, item_id) SELECT $1, item_id FROM items WHERE item_name = ANY($2::text[])`, spawn, []string{weapon, "weapon_m9"})
			if weapon == good {
				run(`INSERT INTO spawn_upgrades (spawn_id, weapon_item_id, upgrade_item_id)
					SELECT $1, w.item_id, u.item_id FROM items w, items u WHERE w.item_name = $2 AND u.item_name = $3`, spawn, good, optic)
				for k := range 2 {
					run(`INSERT INTO kills (round_id, killed_at, victim_bot_name, victim_team, attacker_steam_id, attacker_team, weapon_name, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill,
						attacker_x, attacker_y, attacker_z, victim_x, victim_y, victim_z)
						VALUES ($1, `+at+` + make_interval(secs => 5 + $3), 'bot', CASE WHEN $4 = 'security' THEN 'insurgents' ELSE 'security' END::team, $2, $4::team, NULL, false, false, false, false, false, false, 0, 0,
						0, 0, 0, 300, 0, 0)`,
						round, p.id, k, p.team)
				}
			} else {
				run(`INSERT INTO revives (round_id, started_at, revived_at, reviver_steam_id, revived_steam_id, method)
					VALUES ($1, `+at+` + interval '20 seconds', `+at+` + interval '25 seconds', $2, CASE WHEN $2::bigint = 101 THEN 102 ELSE 101 END, 'defib')`, round, p.id)
			}
			if j < p.lives-1 || p.lives != 12 {
				run(`INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_team, attacker_bot_name, attacker_team, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill)
					VALUES ($1, `+at+` + interval '50 seconds', $2, $3::team, 'bot', 'insurgents', false, false, false, false, false, false, 0, 0)`, round, p.id, p.team)
			}
		}
	}
}

// copyVersion copies a theater version's item tables into a new version, with
// one weapon's cost changed, as a theater update would.
func copyVersion(t *testing.T, gameURL string, from int, weapon string) int {
	t.Helper()
	ctx := context.Background()
	game, err := pgx.Connect(ctx, gameURL)
	if err != nil {
		t.Fatal(err)
	}
	defer game.Close(ctx)
	var to int
	if err := game.QueryRow(ctx, `INSERT INTO theater_versions DEFAULT VALUES RETURNING theater_version_id`).Scan(&to); err != nil {
		t.Fatal(err)
	}
	for _, tbl := range []string{"theater_explosives", "theater_weapons", "theater_upgrades", "theater_gear"} {
		var cols string
		if err := game.QueryRow(ctx, `SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) FROM pg_attribute
			WHERE attrelid = $1::regclass AND attnum > 0 AND NOT attisdropped AND attname <> 'theater_version_id'`, tbl).Scan(&cols); err != nil {
			t.Fatal(err)
		}
		if _, err := game.Exec(ctx, fmt.Sprintf(`INSERT INTO %s (theater_version_id, %s) SELECT $1, %s FROM %s WHERE theater_version_id = $2`, tbl, cols, cols, tbl), to, from); err != nil {
			t.Fatalf("copying %s: %v", tbl, err)
		}
	}
	if _, err := game.Exec(ctx, `UPDATE theater_weapons SET cost = cost + 1 WHERE theater_version_id = $1 AND weapon_name = $2`, to, weapon); err != nil {
		t.Fatal(err)
	}
	return to
}

func TestLoadoutStatsFromRecordedPlay(t *testing.T) {
	bot, rules, gameURL := recordedDB(t)
	m := rules.mode("checkpoint")
	rifleman, _ := m.findClass("rifleman")
	// Two rifles the rifleman can buy that take an optic, and an optic for the first.
	opticFor := func(weapon string) string {
		for _, id := range sortedKeys(m.items.Upgrades) {
			if u := m.items.Upgrades[id]; u.Slot == "optics" && slices.Contains(u.Weapons, weapon) && unlocked(rifleman, id, u.Restricted) {
				return id
			}
		}
		return ""
	}
	var rifles []string
	for _, id := range sortedKeys(m.items.Weapons) {
		if w := m.items.Weapons[id]; w.Slot == "primary" && unlocked(rifleman, id, w.Restricted) && opticFor(id) != "" {
			rifles = append(rifles, id)
		}
	}
	if len(rifles) < 2 {
		t.Fatalf("rifles with optics: %v", rifles)
	}
	good, plain, optic := rifles[0], rifles[1], opticFor(rifles[0])
	seedLives(t, gameURL, m.TheaterVersion, good, plain, optic)
	ctx := context.Background()

	window := defaultLoadoutWindow("checkpoint", "security", m.TheaterVersion)
	st, err := bot.LoadoutStats(ctx, "insurgency-test", window)
	if err != nil {
		t.Fatal(err)
	}
	near := func(a, b float64) bool { return math.Abs(a-b) < 1e-6 }
	lg, lp, lo := strings.ToLower(good), strings.ToLower(plain), strings.ToLower(optic)
	// Each player averages 1 kill and half a revive a life: good lives are
	// (2+.5)/(1+.5) kills and (0+.25)/(.5+.25) revives, plain (0+.5)/(1+.5) and (1+.25)/(.5+.25).
	class := "template_rifleman_security_coop"
	// A map's range counts every player kill on it: the regulars' 18 good lives of 2 kills, the short-lived player's 2 and the insurgent's 12.
	if info := st.Maps["ministry"]; info.Range != "close" || info.Kills != 50 || math.Abs(info.MedianKillM-7.62) > 0.01 {
		t.Errorf("ministry: %+v", info)
	}
	for _, k := range []statKey{{}, {Class: class}, {Class: class, Range: "close"}, {Class: class, Range: "close", Map: "ministry"}} {
		sc := st.get(k)
		if tot := sc.Totals; tot.Lives != 36 || tot.Players != 3 || !near(tot.mean()[mSurvival], 1) {
			t.Errorf("%v totals: %+v", k, tot)
		}
		g, p := sc.Items[lg], sc.Items[lp]
		if g.Lives != 18 || g.Players != 3 || !near(g.mean()[mKills], 2.5/1.5) || !near(g.mean()[mTeamwork], 0.25/0.75) {
			t.Errorf("%v %s: %+v", k, good, g.mean())
		}
		if p.Lives != 18 || !near(p.mean()[mKills], 0.5/1.5) || !near(p.mean()[mTeamwork], 1.25/0.75) {
			t.Errorf("%v %s: %+v", k, plain, p.mean())
		}
		if u := sc.Upgrades[upgradeKey{lg, lo}]; u.Lives != 18 || !near(u.mean()[mKills], 2.5/1.5) {
			t.Errorf("%v %s on %s: %+v", k, optic, good, u)
		}
		if pr := sc.Pairs[newPairKey(lg, "weapon_m9")]; pr <= 0 || !near(pr, g.W) {
			t.Errorf("%v pair: %v vs %v", k, pr, g.W)
		}
	}
	// Recent lives weigh almost 1: a day at a 60-day half-life.
	if w := st.get(statKey{}).Totals.W / 36; w < 0.98 || w > 0.995 {
		t.Errorf("weight per life %.4f", w)
	}

	// After a theater update that changes the good rifle, its earlier lives don't count.
	newer := copyVersion(t, gameURL, m.TheaterVersion, good)
	st2, err := bot.LoadoutStats(ctx, "insurgency-test", defaultLoadoutWindow("checkpoint", "security", newer))
	if err != nil {
		t.Fatal(err)
	}
	if sc := st2.get(statKey{}); sc.Items[lg].Lives != 0 || sc.Items[lp].Lives != 18 || sc.Upgrades[upgradeKey{lg, lo}].Lives != 0 {
		t.Errorf("after the update: good %d lives, plain %d, optic %d", sc.Items[lg].Lives, sc.Items[lp].Lives, sc.Upgrades[upgradeKey{lg, lo}].Lives)
	}

	// The backtest reads the same lives one by one.
	lives, err := bot.backtestLives(ctx, "insurgency-test", window, time.Minute)
	if err != nil || len(lives) != 36 {
		t.Fatalf("backtest lives: %d, %v", len(lives), err)
	}
	r := scoreBacktest(st, lives, "kills", ridgeLambda, loadoutHalfLifeDays)
	if r.Spearman < 0.5 || r.Quintiles[4] <= r.Quintiles[0] {
		t.Errorf("in-sample backtest: %+v", r)
	}

	// End to end.
	cfg := &Config{
		StatsDBURL:  "set",
		Servers:     map[string]GameServer{"test": {Name: "test", StatsDBSchema: "insurgency-test", LoadoutCodes: true}},
		ServerOrder: []string{"test"},
	}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), nil, nil, bot)
	call := func(tool, input string, into any) {
		t.Helper()
		out, err := ts.Run(ctx, &toolContext{}, tool, json.RawMessage(input))
		if err != nil {
			t.Fatalf("%s %s: %v", tool, input, err)
		}
		b, _ := json.Marshal(out)
		if err := json.Unmarshal(b, into); err != nil {
			t.Fatal(err)
		}
	}
	for i := range 5 {
		var res struct {
			Map      string
			MapRange map[string]any `json:"map_range"`
			Coverage map[string]any `json:"stats_coverage"`
			HowTo    string         `json:"how_to_load"`
			Loadouts []Loadout
		}
		call("suggest_loadout", `{"mode":"checkpoint","class":"rifleman","map":"minis","focus":"kills","variety":"low"}`, &res)
		if res.Map != "ministry" || res.Coverage["lives"] != float64(36) || res.MapRange["range"] != "close" || res.HowTo == "" {
			t.Fatalf("result: %+v", res)
		}
		l := res.Loadouts[0]
		// A sling can add a second primary; the good rifle is one of them.
		var primary *LoadoutWeapon
		for i, w := range l.Weapons {
			if w.Slot == "primary" && (primary == nil || w.ID == good) {
				primary = &l.Weapons[i]
			}
		}
		if primary == nil || primary.ID != good || primary.Stats == nil || primary.Stats.VsAvg["kills"] != "+67%" || primary.Stats.Players != 3 {
			t.Fatalf("best primary: %+v", l)
		}
		checkCode(t, m, l)
		if i == 0 {
			b, _ := json.Marshal(l)
			t.Logf("sample: %s", b)
		}
	}
	// Teamwork (revives) favours the plain rifle instead.
	var tw struct{ Loadouts []Loadout }
	call("suggest_loadout", `{"mode":"checkpoint","class":"rifleman","focus":"teamwork","variety":"low"}`, &tw)
	if !slices.ContainsFunc(tw.Loadouts[0].Weapons, func(w LoadoutWeapon) bool { return w.ID == plain }) {
		t.Errorf("teamwork: %+v", tw.Loadouts[0])
	}

	// check_loadout: the plain rifle's build, improved by the good one.
	var chk struct {
		Valid        bool
		Problem      string
		Loadout      Loadout
		Improvements []loadoutChange
	}
	call("check_loadout", fmt.Sprintf(`{"mode":"checkpoint","class":"rifleman","focus":"kills","weapons":[{"name":%q},{"name":"weapon_m9"}]}`, plain), &chk)
	if !chk.Valid || len(chk.Improvements) == 0 || !strings.Contains(chk.Improvements[0].Change, m.items.Weapons[good].Name) || chk.Loadout.Code == "" {
		t.Fatalf("check: %+v", chk)
	}
	chk = struct {
		Valid        bool
		Problem      string
		Loadout      Loadout
		Improvements []loadoutChange
	}{}
	call("check_loadout", `{"mode":"checkpoint","class":"rifleman","weapons":[{"name":"weapon_m249"}]}`, &chk)
	if chk.Valid || chk.Problem == "" {
		t.Errorf("an LMG for a rifleman: %+v", chk)
	}
}

// checkCode decodes a loadout's code as LoadoutSaverSlots does and checks it
// names the loadout's items.
func checkCode(t *testing.T, m *loadoutMode, l Loadout) {
	t.Helper()
	raw, err := base64.RawURLEncoding.DecodeString(l.Code)
	if err != nil || len(raw) < 3 || raw[0] != 1 || len(raw)%2 != 1 {
		t.Fatalf("code %q: %v", l.Code, err)
	}
	byID := func(tag byte, id int) string {
		switch tag {
		case 1:
			for name, g := range m.items.Gear {
				if g.EngineID == id {
					return name
				}
			}
		case 2:
			for name, w := range m.items.Weapons {
				if w.EngineID == id {
					return name
				}
			}
		case 3:
			for name, u := range m.items.Upgrades {
				if u.EngineID == id {
					return name
				}
			}
		}
		return ""
	}
	var names []string
	for i := 1; i+2 < len(raw); i += 2 {
		names = append(names, strings.ToLower(byID(raw[i], int(raw[i+1]))))
	}
	crc := crc16CCITT([]byte(strings.Join(names, "\n")))
	if raw[len(raw)-2] != byte(crc>>8) || raw[len(raw)-1] != byte(crc) {
		t.Errorf("code %q: checksum doesn't match %v", l.Code, names)
	}
	var want []string
	for _, g := range l.Gear {
		want = append(want, strings.ToLower(g.ID))
	}
	for _, w := range l.Weapons {
		if m.items.Weapons[w.ID].Slot == "melee" {
			continue
		}
		want = append(want, strings.ToLower(w.ID))
		for _, a := range w.Attachments {
			want = append(want, strings.ToLower(a.ID))
		}
	}
	if !slices.Equal(names, want) {
		t.Errorf("code names %v, loadout %v", names, want)
	}
}
