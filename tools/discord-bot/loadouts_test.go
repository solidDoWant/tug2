package main

import (
	"context"
	"encoding/json"
	"math/rand/v2"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
)

const testTheaters = "../../server config/test/opt/insurgency-server/insurgency/scripts/theaters"

// recordedRules records test's checkpoint and survival theaters the way
// gg2_stats2 does (stats_record_theater, with tools/stats-schema-test's
// theater_doc.py building the JSON the plugin sends) into a database migrated
// like production, then reads them back as the bot. Needs STATSDB_TEST_ADMIN_URL
// and python3.
func recordedRules(t *testing.T) (*PostgresStatsDB, *loadoutRules) {
	t.Helper()
	bot, rules, _ := recordedDB(t)
	return bot, rules
}

// recordedDB is recordedRules, also giving the game server role's URL, for
// tests that record play.
func recordedDB(t *testing.T) (*PostgresStatsDB, *loadoutRules, string) {
	t.Helper()
	adminURL := os.Getenv("STATSDB_TEST_ADMIN_URL")
	if adminURL == "" {
		t.Skip("STATSDB_TEST_ADMIN_URL not set")
	}
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 not installed")
	}
	ctx := context.Background()
	admin, err := pgx.Connect(ctx, adminURL)
	if err != nil {
		t.Fatal(err)
	}
	defer admin.Close(ctx)
	// The other database tests leave their databases owned by these roles.
	migrationRoles(t, ctx, admin, "loadoutrules", "statsmig", "loadoutmig")
	db := migrateDatabase(t, ctx, adminURL, "loadoutrules", "insurgency-stats", nil)
	// Last, after the bot's pool closes: the roles are shared with the other database tests.
	t.Cleanup(func() {
		if c, err := pgx.Connect(context.Background(), adminURL); err == nil {
			execAll(context.Background(), c, `DROP DATABASE IF EXISTS loadoutrules WITH (FORCE)`)
			c.Close(context.Background())
		}
	})

	game, err := pgx.Connect(ctx, db.urlFor("insurgency-test"))
	if err != nil {
		t.Fatal(err)
	}
	defer game.Close(ctx)
	for i, run := range []struct{ mode, file, supply string }{
		{"checkpoint", "theater_tug_nvg_default_checkpoint.theater", "120"},
		{"survival", "theater_tug_nvg_default_survival.theater", "5"},
	} {
		doc, err := exec.Command(python, "-B", "../stats-schema-test/theater_doc.py", testTheaters, run.file).Output()
		if err != nil {
			t.Fatalf("theater_doc.py %s: %v", run.file, err)
		}
		tx, err := game.Begin(ctx)
		if err != nil {
			t.Fatal(err)
		}
		// As the plugin's flush has it: the round exists (its rows come first), the
		// JSON is in stats.theater, then the call.
		var round int64
		if err := tx.QueryRow(ctx, `SELECT stats_round_id(timestamptz '2027-01-01 00:00Z', 'test', 'test',
			timestamptz '2027-01-01 00:00Z' + make_interval(mins => $1), 'ministry', $2, 'theater_tug_nvg_default', 1, 1::smallint,
			timestamptz '2027-01-01 00:00Z' + make_interval(mins => $1))`, i*60, run.mode).Scan(&round); err != nil {
			t.Fatal(err)
		}
		if _, err := tx.Exec(ctx, `SELECT set_config('stats.theater', $1, true)`, string(doc)); err != nil {
			t.Fatal(err)
		}
		var version *int
		err = tx.QueryRow(ctx, `SELECT stats_record_theater((SELECT map_run_id FROM rounds WHERE round_id = $1), 'scripts/theaters/' || $2,
			jsonb_build_object('mp_supply_token_base', '0', 'sm_supply_player_tokens', $3::text))`, round, run.file, run.supply).Scan(&version)
		if err != nil || version == nil {
			t.Fatalf("recording %s: version %v, %v", run.file, version, err)
		}
		if err := tx.Commit(ctx); err != nil {
			t.Fatal(err)
		}
	}

	bot, err := NewPostgresStatsDB(db.urlFor("discord-bot"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(bot.Close)
	rules, err := bot.LoadoutRules(ctx, "insurgency-test")
	if err != nil {
		t.Fatal(err)
	}
	return bot, rules, db.urlFor("insurgency-test")
}

func TestLoadoutRulesFromRecordedTheaters(t *testing.T) {
	_, rules := recordedRules(t)
	if got := rules.modeNames(); !slices.Equal(got, []string{"survival", "checkpoint"}) {
		t.Fatalf("modes %v, want survival (played last) then checkpoint", got)
	}
	for _, m := range rules.Modes {
		if len(m.Classes) == 0 || len(m.items.Weapons) == 0 || len(m.items.Upgrades) == 0 || len(m.items.Gear) == 0 || m.StartingSupply <= 0 {
			t.Errorf("%s looks empty: %d classes, %d weapons, %d upgrades, %d gear, supply %d",
				m.Mode, len(m.Classes), len(m.items.Weapons), len(m.items.Upgrades), len(m.items.Gear), m.StartingSupply)
		}
		for id, u := range m.items.Upgrades {
			for _, w := range u.Weapons {
				if m.items.Weapons[w] == nil {
					t.Errorf("%s: %s fits %s, which isn't offered", m.Mode, id, w)
				}
			}
		}
	}
	// Survival is played as the insurgents, on its own small supply.
	if m := rules.mode("survival"); m.Team != "insurgents" || m.StartingSupply != 5 {
		t.Errorf("survival: team %s, supply %d", m.Team, m.StartingSupply)
	}
	m := rules.mode("checkpoint")
	if m.Team != "security" || m.StartingSupply != 120 {
		t.Errorf("checkpoint: team %s, supply %d", m.Team, m.StartingSupply)
	}
	// Class restrictions come through: only support may buy an LMG, only the medic a defib.
	support, _ := m.findClass("support")
	rifleman, _ := m.findClass("rifleman")
	medic, _ := m.findClass("medic")
	if support == nil || rifleman == nil || medic == nil {
		t.Fatalf("missing classes: %v", m.classNames())
	}
	m249 := m.items.Weapons["weapon_m249"]
	if m249 == nil || !unlocked(support, "weapon_m249", m249.Restricted) || unlocked(rifleman, "weapon_m249", m249.Restricted) {
		t.Error("the M249 should be support-only")
	}
	defib := m.items.Weapons["weapon_defib"]
	if defib == nil || !unlocked(medic, "weapon_defib", defib.Restricted) || unlocked(rifleman, "weapon_defib", defib.Restricted) {
		t.Error("the defib should be medic-only")
	}
	// Underbarrel launchers come with their upgrade; Security doesn't buy insurgent-only gear.
	for id := range m.items.Weapons {
		if strings.Contains(id, "_gl") && strings.HasPrefix(id, "weapon_m203") {
			t.Errorf("underbarrel launcher %s offered on its own", id)
		}
	}
	for id := range m.items.Gear {
		if strings.HasPrefix(id, "ins_") {
			t.Errorf("security is offered %s", id)
		}
	}
	if m.items.Weapons["weapon_m4a1"].Name != "M4A1" || className("template_rifleman_security_coop") != "rifleman" {
		t.Errorf("names: %q", m.items.Weapons["weapon_m4a1"].Name)
	}
}

// TestGeneratedLoadoutsAreValid generates many loadouts for every mode, class
// and build, and checks each against the recorded rules.
func TestGeneratedLoadoutsAreValid(t *testing.T) {
	_, rules := recordedRules(t)
	rng := rand.New(rand.NewPCG(1, 2))
	for _, m := range rules.Modes {
		for _, c := range m.Classes {
			made := 0
			for _, build := range loadoutBuilds {
				for i := 0; i < 20; i++ {
					budget := m.StartingSupply
					if i%3 == 1 {
						budget = min(budget, 1+rng.IntN(12))
					}
					l, ok := generateLoadout(rng, baseWeaponSlots, m, loadoutRequest{class: c, budget: budget, build: build})
					if !ok {
						continue
					}
					if err := validateLoadout(baseWeaponSlots, m, c, l, budget); err != nil {
						t.Fatalf("%s %s %s budget %d: %v\n%+v", m.Mode, c.Name, build, budget, err, l)
					}
					made++
				}
			}
			// Survival's supply is tiny, so fewer builds fit there.
			if want := map[bool]int{true: 20, false: 60}[m.Mode == "survival"]; made < want {
				t.Errorf("%s %s: only %d of 80 attempts made a loadout", m.Mode, c.Name, made)
			}
		}
	}
}

func TestValidateLoadoutRejects(t *testing.T) {
	_, rules := recordedRules(t)
	m := rules.mode("checkpoint")
	rifleman, _ := m.findClass("rifleman")
	item := func(id string) LoadoutItem {
		if w, ok := m.items.Weapons[id]; ok {
			return LoadoutItem{ID: id, Name: w.Name, Slot: w.Slot, Cost: w.Cost}
		}
		if g, ok := m.items.Gear[id]; ok {
			return LoadoutItem{ID: id, Name: g.Name, Slot: g.Slot, Cost: g.Cost}
		}
		u := m.items.Upgrades[id]
		if u == nil {
			t.Fatalf("no item %s", id)
		}
		return LoadoutItem{ID: id, Name: u.Name, Slot: u.Slot, Cost: u.Cost}
	}
	weapon := func(id string, upgrades ...string) LoadoutWeapon {
		w := LoadoutWeapon{LoadoutItem: item(id), Category: m.items.Weapons[id].Class}
		for _, u := range upgrades {
			w.Attachments = append(w.Attachments, item(u))
		}
		return w
	}
	total := func(l Loadout) Loadout {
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
		return l
	}
	good := total(Loadout{Gear: []LoadoutItem{item("sec_heavy_armor"), item("sec_chest_rig")},
		Weapons: []LoadoutWeapon{weapon("weapon_m4a1", "optic_aimpoint"), weapon("weapon_m9"), weapon("weapon_m67")}})
	if err := validateLoadout(baseWeaponSlots, m, rifleman, good, m.StartingSupply); err != nil {
		t.Fatalf("the stock-like kit is rejected: %v", err)
	}
	cases := map[string]Loadout{
		"class restricted":        total(Loadout{Weapons: []LoadoutWeapon{weapon("weapon_m249")}}),
		"two optics":              total(Loadout{Weapons: []LoadoutWeapon{weapon("weapon_m4a1", "optic_aimpoint", "optic_kobra")}}),
		"upgrade doesn't fit":     total(Loadout{Weapons: []LoadoutWeapon{weapon("weapon_m9", "optic_aimpoint")}}),
		"explosive, no vest":      total(Loadout{Gear: []LoadoutItem{item("sec_heavy_armor")}, Weapons: []LoadoutWeapon{weapon("weapon_m67")}}),
		"two vests":               total(Loadout{Gear: []LoadoutItem{item("sec_chest_rig"), item("sec_chest_carrier")}}),
		"two primaries":           total(Loadout{Weapons: []LoadoutWeapon{weapon("weapon_m4a1"), weapon("weapon_akm")}}),
		"knife, pistol, no sling": total(Loadout{Weapons: []LoadoutWeapon{weapon("weapon_m9"), weapon("weapon_kabar")}}),
	}
	for name, l := range cases {
		if err := validateLoadout(baseWeaponSlots, m, rifleman, l, m.StartingSupply); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if err := validateLoadout(baseWeaponSlots, m, rifleman, good, good.Cost-1); err == nil {
		t.Error("over budget: accepted")
	}
}

func TestSuggestLoadoutTool(t *testing.T) {
	bot, _ := recordedRules(t)
	cfg := &Config{
		StatsDBURL:  "set",
		Servers:     map[string]GameServer{"test": {Name: "test", StatsDBSchema: "insurgency-test"}},
		ServerOrder: []string{"test"},
	}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), nil, nil, bot)
	run := func(input string) (map[string]any, error) {
		out, err := ts.Run(context.Background(), &toolContext{}, "suggest_loadout", json.RawMessage(input))
		if err != nil {
			return nil, err
		}
		b, _ := json.Marshal(out)
		var m map[string]any
		json.Unmarshal(b, &m)
		return m, nil
	}
	// The default mode is the one played last.
	out, err := run(`{}`)
	if err != nil || out["server"] != "test" || out["mode"] != "survival" || out["team"] != "insurgents" || len(out["loadouts"].([]any)) != 1 {
		t.Fatalf("default: %v %v", out, err)
	}
	// With no play recorded the stats are empty, not unreadable.
	if out["notes"] != nil || out["stats_coverage"] == nil || out["pick"] != "best" {
		t.Errorf("stats: notes %v, coverage %v, pick %v", out["notes"], out["stats_coverage"], out["pick"])
	}
	out, err = run(`{"mode":"checkpoint","class":"support","category":"lmg","build":"loaded","count":3}`)
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range out["loadouts"].([]any) {
		l := l.(map[string]any)
		if l["class"] != "support" {
			t.Errorf("class %v", l["class"])
		}
		hasLMG := slices.ContainsFunc(l["weapons"].([]any), func(w any) bool { return w.(map[string]any)["category"] == "lmg" })
		if !hasLMG {
			t.Errorf("no lmg in %v", l)
		}
	}
	if out, err := run(`{"mode":"checkpoint","budget":5}`); err != nil || out["loadouts"].([]any)[0].(map[string]any)["cost"].(float64) > 5 {
		t.Errorf("budget: %v %v", out, err)
	}
	for _, bad := range []string{`{"mode":"checkpoint","class":"pilot"}`, `{"mode":"firefight"}`, `{"build":"tank"}`, `{"build":"random"}`, `{"pick":"worst"}`, `{"focus":"style"}`, `{"variety":"max"}`, `{"server":"other"}`,
		`{"mode":"checkpoint","class":"rifleman","category":"lmg"}`, `{"category":"railgun"}`} {
		if _, err := run(bad); err == nil {
			t.Errorf("%s: no error", bad)
		}
	}
	t.Logf("sample: %v", out)
}

func TestSuggestLoadoutOffered(t *testing.T) {
	cfg := &Config{
		StatsDBURL:  "set",
		Servers:     map[string]GameServer{"main": {Name: "main", StatsDBSchema: "public"}, "test": {Name: "test"}},
		ServerOrder: []string{"main", "test"},
	}
	db := &fakeStatsDB{}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), nil, nil, db)
	tool, ok := ts.tools["suggest_loadout"]
	if !ok {
		t.Fatal("suggest_loadout not offered with a stats database")
	}
	if desc := tool.param.Description.Value; !strings.Contains(desc, "nothing is applied in game") {
		t.Errorf("description: %s", desc)
	}
	if _, ok := ts.tools["check_loadout"]; !ok {
		t.Error("check_loadout not offered with suggest_loadout")
	}
	if !strings.Contains(buildSystemPrompt(cfg, false), "suggest_loadout") || !strings.Contains(buildSystemPrompt(cfg, false), "check_loadout") {
		t.Error("system prompt doesn't mention suggest_loadout")
	}
	// A server that hasn't recorded a theater says so.
	if _, err := ts.Run(context.Background(), &toolContext{}, "suggest_loadout", json.RawMessage(`{}`)); err == nil || !strings.Contains(err.Error(), "hasn't recorded a theater") {
		t.Errorf("no rules: %v", err)
	}

	// Not offered without the stats database.
	none := &Config{Servers: cfg.Servers, ServerOrder: cfg.ServerOrder}
	if _, ok := NewToolset(none, NewStatsClient(none.Servers), nil, nil, nil).tools["suggest_loadout"]; ok {
		t.Error("offered without a stats database")
	}
	if strings.Contains(buildSystemPrompt(none, false), "suggest_loadout") {
		t.Error("system prompt mentions suggest_loadout without the tool")
	}
}
