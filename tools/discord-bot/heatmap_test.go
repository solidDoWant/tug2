package main

import (
	"bytes"
	"context"
	"encoding/json"
	"image/png"
	"math/rand/v2"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/bwmarrin/discordgo"
	"github.com/jackc/pgx/v5"
)

func TestHeatStateRoundTrip(t *testing.T) {
	rng := rand.New(rand.NewPCG(1, 2))
	phases := []string{"", "!", "A", "C", "Z"}
	for range 500 {
		st := heatState{
			Show: heatShows[rng.IntN(len(heatShows))], View: heatViews[rng.IntN(len(heatViews))],
			Obj: rng.IntN(2) == 0, Spawn: rng.IntN(2) == 0, Rings: rng.IntN(2) == 0, Lines: rng.IntN(2) == 0,
			Contours: rng.IntN(2) == 0, Phase: phases[rng.IntN(len(phases))],
		}
		if rng.IntN(2) == 0 {
			st.Compare = heatShows[rng.IntN(len(heatShows))]
		}
		cid := heatCustomID("abc123xyz", rng.IntN(2) == 0, st, "H")
		if len(cid) > 100 {
			t.Fatalf("custom ID %q is over Discord's 100 characters", cid)
		}
		id, _, got, action, ok := parseHeatCustomID(cid)
		if !ok || id != "abc123xyz" || action != "H" || got != st {
			t.Fatalf("round trip of %+v gave %+v (%v)", st, got, ok)
		}
	}
	for _, bad := range []string{"hm:x:s:zz:o", "hm:x:q:bh-11111:o", "confirm:bug:1", "hm:x:s:bh-11111a:o"} {
		if _, _, _, _, ok := parseHeatCustomID(bad); ok {
			t.Errorf("%q parsed", bad)
		}
	}
}

func TestApplyHeatAction(t *testing.T) {
	st := heatState{Show: showBotsKilled, View: viewHeat, Obj: true}
	if got := applyHeatAction(st, "o", nil); got.Obj {
		t.Error("o should toggle objectives off")
	}
	if got := applyHeatAction(st, "H", []string{"player_deaths"}); got.Show != showPlayerDeaths {
		t.Errorf("heat menu: %+v", got)
	}
	if got := applyHeatAction(st, "H", []string{"nonsense"}); got.Show != showBotsKilled {
		t.Errorf("unknown heat changed the state: %+v", got)
	}
	if got := applyHeatAction(st, "P", []string{"B"}); got.Phase != "B" {
		t.Errorf("phase menu: %+v", got)
	}
	if got := applyHeatAction(heatState{Phase: "B"}, "P", []string{"all"}); got.Phase != "" {
		t.Errorf("whole game: %+v", got)
	}
	if got := applyHeatAction(st, "P", []string{"counterattacks"}); got.Phase != "!" {
		t.Errorf("counterattacks: %+v", got)
	}
}

func TestMatchMapName(t *testing.T) {
	maps := []string{"ministry_coop", "ministry", "mountain_lake_coopv1_1", "embassy_coop", "district_coop", "district_night_coop"}
	for q, want := range map[string]string{
		"Ministry_Coop": "ministry_coop", "ministry": "ministry", "mountain lake": "mountain_lake_coopv1_1",
		"mountain_lake": "mountain_lake_coopv1_1", "embassy": "embassy_coop",
	} {
		if got, err := matchMapName(q, maps); err != nil || got != want {
			t.Errorf("matchMapName(%q) = %q, %v; want %q", q, got, err, want)
		}
	}
	if _, err := matchMapName("district", maps); err == nil || !strings.Contains(err.Error(), "several") {
		t.Errorf("district should be ambiguous, got %v", err)
	}
	if _, err := matchMapName("nowhere", maps); err == nil {
		t.Error("unknown map matched")
	}
}

func TestAssignPhases(t *testing.T) {
	rounds := objectiveRounds{1: {
		done:     []phaseMark{{At: 300, CP: 1}, {At: 100, CP: 0}},
		counters: []counterSpan{{From: 110, To: 150, CP: 0}},
	}}
	events := []heatEvent{{Round: 1, At: 50}, {Round: 1, At: 120}, {Round: 1, At: 200}, {Round: 1, At: 400}, {Round: 2, At: 10}}
	assignPhases(events, rounds)
	want := []struct {
		phase   int
		counter bool
	}{{0, false}, {0, true}, {1, false}, {2, false}, {-1, false}}
	for i, w := range want {
		if events[i].Phase != w.phase || events[i].Counter != w.counter {
			t.Errorf("event %d: phase %d counter %v, want %d %v", i, events[i].Phase, events[i].Counter, w.phase, w.counter)
		}
	}
}

func TestHeatWindow(t *testing.T) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	from, to, err := heatWindow(periodInput{Period: "7d"}, now)
	if err != nil || !from.Equal(now.AddDate(0, 0, -7)) || !to.After(now) {
		t.Errorf("7d: %v %v %v", from, to, err)
	}
	from, to, err = heatWindow(periodInput{Since: "2026-11-01", Until: "2026-11-15"}, now)
	if err != nil || from.Day() != 1 || to.Day() != 15 {
		t.Errorf("since/until: %v %v %v", from, to, err)
	}
	if _, _, err := heatWindow(periodInput{Period: "a week"}, now); err == nil {
		t.Error("bad period accepted")
	}
	if _, _, err := heatWindow(periodInput{Since: "2026-11-15", Until: "2026-11-01"}, now); err == nil {
		t.Error("backwards window accepted")
	}
	if from, _, _ := heatWindow(periodInput{}, now); from.Year() != 1970 {
		t.Errorf("no window should be all time, got %v", from)
	}
}

// testHeatData is a small map: three rooms, two objectives (one a cache),
// spawn zones, and kills, hits and explosions around them.
func testHeatData(kills int) *heatData {
	d := &heatData{Server: "test", Map: "testmap_coop", Mode: "checkpoint", Phased: true, Version: 1,
		MinX: -2000, MinY: -1000, MaxX: 2000, MaxY: 1000, MinZ: 0, MaxZ: 300,
		From: time.Unix(0, 0), To: time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)}
	d.Areas = []navArea{
		{X0: -2000, Y0: -1000, X1: -500, Y1: 1000, Z: 0},
		{X0: -500, Y0: -300, X1: 500, Y1: 300, Z: 100},
		{X0: 500, Y0: -1000, X1: 2000, Y1: 1000, Z: 300},
	}
	zone := [6]float32{-1500, -500, -50, -1000, 500, 200}
	d.Objectives = []layoutObjective{
		{CP: 0, Name: "cp1", X: -1250, Y: 0, Z: 0, Zone: &zone},
		{CP: 1, Name: "cache2", Cache: true, X: 1200, Y: 300, Z: 300},
	}
	d.Zones = []layoutZone{{CP: 0, Security: true, Box: [6]float32{1600, -900, 0, 1900, -600, 100}},
		{CP: 1, Security: true, Box: [6]float32{-1900, -900, 0, -1600, -600, 100}},
		{CP: 1, Security: false, Box: [6]float32{0, 0, 0, 100, 100, 100}}}
	rng := rand.New(rand.NewPCG(3, 4))
	for i := range kills {
		x, y := float32(rng.Float64()*3800-1900), float32(rng.Float64()*1800-900)
		kind := []heatEventKind{evBotKilled, evBotKilled, evBotKilled, evPlayerKilledByBot, evPlayerDiedOther, evPlayerHit, evExplosion}[i%7]
		e := heatEvent{Round: 1, At: float64(i), Kind: kind, VX: x, VY: y, KX: x + 300, KY: y - 200, HasK: kind != evExplosion,
			KHuman: kind == evBotKilled, Phase: i % 2, Counter: i%5 == 0}
		d.Events = append(d.Events, e)
	}
	d.Rounds = 1
	return d
}

func TestRenderHeatmap(t *testing.T) {
	for _, kills := range []int{0, 60, 900} {
		d := testHeatData(kills)
		for _, view := range heatViews {
			for _, show := range heatShows {
				for _, layers := range []heatState{
					{Obj: true, Spawn: true, Rings: true},
					{Lines: true, Contours: true, Phase: "B"},
					{Obj: true, Lines: true, Phase: "!"},
				} {
					st := layers
					st.Show, st.View = show, view
					img, err := renderHeatmap(d, st)
					if err != nil {
						t.Fatalf("%d kills, %+v: %v", kills, st, err)
					}
					decoded, err := png.Decode(bytes.NewReader(img))
					if err != nil {
						t.Fatalf("%+v: not a PNG: %v", st, err)
					}
					b := decoded.Bounds()
					if b.Dx() < 600 || b.Dx() > 1400 || b.Dy() < 300 || b.Dy() > 1400 {
						t.Errorf("%+v: image is %dx%d", st, b.Dx(), b.Dy())
					}
				}
			}
		}
	}
	if _, err := renderHeatmap(&heatData{Map: "empty"}, heatState{Show: showBotsKilled, View: viewHeat}); err == nil {
		t.Error("a map with no floor plan rendered")
	}
}

func TestHeatComponents(t *testing.T) {
	d := testHeatData(10)
	st := heatState{Show: showPlayerDeaths, View: viewHeat, Obj: true, Phase: "A"}
	rows := heatComponents(d, "id1", false, st)
	if len(rows) != 3 {
		t.Fatalf("want buttons, heat menu and phase menu, got %d rows", len(rows))
	}
	buttons := rows[0].(discordgo.ActionsRow).Components
	if len(buttons) != 5 {
		t.Fatalf("want 5 buttons, got %d", len(buttons))
	}
	if b := buttons[2].(discordgo.Button); !b.Disabled {
		t.Error("player death rings should be disabled when the heat is player deaths")
	}
	if b := buttons[0].(discordgo.Button); b.Style != discordgo.PrimaryButton {
		t.Error("objectives are on: the button should be highlighted")
	}
	phase := rows[2].(discordgo.ActionsRow).Components[0].(discordgo.SelectMenu)
	if len(phase.Options) != 4 || !phase.Options[1].Default {
		t.Errorf("phase menu: %+v", phase.Options)
	}
	d.Phased = false
	if rows := heatComponents(d, "id1", true, heatState{Show: showBotsKilled, View: viewCompare}); len(rows) != 1 {
		t.Errorf("compare without phases should have only the buttons row, got %d", len(rows))
	}
}

func TestHeatmapTool(t *testing.T) {
	cfg := &Config{
		StatsDBURL:  "postgres://unused",
		ServerOrder: []string{"test"},
		Servers:     map[string]GameServer{"test": {Name: "test", StatsAPIURL: "http://y", StatsDBSchema: "insurgency-test"}},
	}
	db := &fakeStatsDB{heat: map[string]*heatData{"insurgency-test": testHeatData(200)}}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), nil, nil, db)
	tc := &toolContext{}
	out, err := ts.Run(context.Background(), tc, "map_heatmap", json.RawMessage(`{"map":"testmap","show":"player_deaths","kill_lines":true}`))
	if err != nil {
		t.Fatal(err)
	}
	if tc.heatmap == nil || len(tc.heatmap.PNG) == 0 || ts.heatmaps.get(tc.heatmap.ID) == nil {
		t.Fatal("no image kept for the reply")
	}
	if !tc.heatmap.State.Lines || tc.heatmap.State.Show != showPlayerDeaths {
		t.Errorf("state %+v", tc.heatmap.State)
	}
	enc, _ := json.Marshal(out)
	for _, want := range []string{`"objectives"`, `"shown":"player_deaths"`, `"shown_within_25m"`} {
		if !strings.Contains(string(enc), want) {
			t.Errorf("summary lacks %s: %s", want, enc)
		}
	}
	for _, bad := range []string{`{"map":"x","phase":"second"}`, `{"map":"x","show":"nope"}`, `{"map":"x","steam_id":"12"}`, `{"map":"x","period":"forever"}`} {
		if _, err := ts.Run(context.Background(), &toolContext{}, "map_heatmap", json.RawMessage(bad)); err == nil {
			t.Errorf("%s accepted", bad)
		}
	}
	db.heat["insurgency-test"].Phased = false
	if _, err := ts.Run(context.Background(), &toolContext{}, "map_heatmap", json.RawMessage(`{"map":"testmap","phase":"B"}`)); err == nil {
		t.Error("a phase on a mode without phases was accepted")
	}

	// An incident (#150): three team kills by ID, no map. They are drawn on
	// the layer that holds them, with kill lines.
	tks := testHeatData(0)
	for i := range 3 {
		tks.Events = append(tks.Events, heatEvent{Round: 7, At: float64(100 + 20*i), Kind: evPlayerDiedOther,
			VX: float32(100 * i), VY: 0, KX: -500, KY: 200, HasK: true, KHuman: true, Phase: -1})
	}
	db.heat["insurgency-test"] = tks
	tc = &toolContext{}
	if _, err := ts.Run(context.Background(), tc, "map_heatmap", json.RawMessage(`{"kill_ids":[11,12,13],"since":"2026-12-07 21:14:05"}`)); err != nil {
		t.Fatal(err)
	}
	if st := tc.heatmap.State; st.Show != showPlayerDeaths || !st.Lines {
		t.Errorf("incident state %+v", st)
	}
	if q := db.heatQuery; !slices.Equal(q.Kills, []int64{11, 12, 13}) || q.Map != "" || !q.From.Equal(time.Date(2026, 12, 7, 21, 14, 5, 0, time.UTC)) {
		t.Errorf("incident query %+v", q)
	}
	tc = &toolContext{}
	if _, err := ts.Run(context.Background(), tc, "map_heatmap", json.RawMessage(`{"round_ids":[7],"kill_kind":"team_kill","kill_lines":false}`)); err != nil {
		t.Fatal(err)
	}
	if st := tc.heatmap.State; st.Lines || db.heatQuery.KillKind != "team_kill" || !slices.Equal(db.heatQuery.Rounds, []int64{7}) {
		t.Errorf("kill_lines false: %+v, %+v", st, db.heatQuery)
	}
	for _, bad := range []string{`{}`, `{"map":"x","kill_kind":"friendly"}`, `{"show":"player_deaths"}`} {
		if _, err := ts.Run(context.Background(), &toolContext{}, "map_heatmap", json.RawMessage(bad)); err == nil {
			t.Errorf("%s accepted", bad)
		}
	}
}

// checkHeatmapData records a floor plan, a layout and events as gg2_stats2
// does, then reads them back as the bot. Called from TestSchemaFromMigrations.
func checkHeatmapData(t *testing.T, ctx context.Context, db migratedDB) {
	t.Helper()
	game, err := pgx.Connect(ctx, db.urlFor("insurgency-test"))
	if err != nil {
		t.Fatal(err)
	}
	defer game.Close(ctx)
	const key = `stats_round_id(to_timestamp(1764086400), 'heattest', '0.0.0', to_timestamp(1764086500), 'testmap_coop', 'checkpoint', NULL, 1.0, 1::smallint, to_timestamp(1764086510))`
	for _, stmt := range []string{
		`INSERT INTO players (steam_id) VALUES (76561198000000001) ON CONFLICT DO NOTHING`,
		`INSERT INTO map_nav_upload VALUES ('testmap_coop', 100, 50, 2, 1, 0, -1000, -500, 0, 0, 500, 0, 0, 0),
			('testmap_coop', 100, 50, 2, 2, 0, 0, -500, 64, 1000, 500, 64, 64, 64)`,
		`SELECT stats_map_nav_finish('testmap_coop', 100, 50, 2, 16::smallint, 4::smallint, 50)`,
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO kills (round_id, killed_at, victim_bot_name, victim_team, victim_x, victim_y, victim_z,
			attacker_steam_id, attacker_team, attacker_x, attacker_y, attacker_z, headshot, domination, revenge, savior, offensive, defensive,
			damagebits, customkill, victim_yaw)
			SELECT id, to_timestamp(1764086600), 'Bot A', 'insurgents', 100, 0, 64, 76561198000000001, 'security', -800, 0, 0,
			       false, false, false, false, false, false, 2, 0, 45 FROM r`,
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_team, victim_x, victim_y, victim_z,
			attacker_bot_name, attacker_team, attacker_x, attacker_y, attacker_z, headshot, domination, revenge, savior, offensive, defensive,
			damagebits, customkill) SELECT id, to_timestamp(1764086700), 76561198000000001, 'security', -900, 10, 0, 'Bot B', 'insurgents', 500, 0, 64,
			false, false, false, false, false, false, 2, 0 FROM r`,
		// Bots' deaths with no player (#123): one slayed (its own killer), one fallen.
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO kills (round_id, killed_at, victim_bot_name, victim_team, victim_x, victim_y, victim_z,
			attacker_bot_name, attacker_team, attacker_x, attacker_y, attacker_z, headshot, domination, revenge, savior, offensive, defensive,
			damagebits, customkill) SELECT id, to_timestamp(1764086710), 'Bot C', 'insurgents', 300, 20, 64, 'Bot C', 'insurgents', 300, 20, 64,
			false, false, false, false, false, false, 0, 0 FROM r`,
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO kills (round_id, killed_at, victim_bot_name, victim_team, victim_x, victim_y, victim_z,
			headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill)
			SELECT id, to_timestamp(1764086720), 'Bot D', 'insurgents', 400, -20, 0, false, false, false, false, false, false, 32, 0 FROM r`,
		// A team kill (#150): player 2 kills player 1.
		`INSERT INTO players (steam_id) VALUES (76561198000000002) ON CONFLICT DO NOTHING`,
		`INSERT INTO weapons (weapon_name) VALUES ('grenade_c4') ON CONFLICT DO NOTHING`,
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_team, victim_x, victim_y, victim_z,
			attacker_steam_id, attacker_team, attacker_x, attacker_y, attacker_z, weapon_name, headshot, domination, revenge, savior, offensive, defensive,
			damagebits, customkill) SELECT id, to_timestamp(1764086730), 76561198000000001, 'security', -100, 50, 0, 76561198000000002, 'security', -300, 60, 0,
			'grenade_c4', false, false, false, false, false, false, 64, 0 FROM r`,
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO explosions (round_id, exploded_at, explosive, thrower_bot_name, thrower_team, x, y, z)
			SELECT id, to_timestamp(1764086650), NULL, 'Bot B', 'insurgents', 0, 0, 64 FROM r`,
		`WITH r AS (SELECT ` + key + ` AS id) INSERT INTO objective_events (round_id, at, kind, control_point, team) SELECT id, to_timestamp(1764086680), 'captured', 0, 'security' FROM r`,
		`SELECT stats_record_layout('testmap_coop', 'checkpoint',
			'{"objectives":[{"cp":0,"name":"cp1","kind":"capture","pos":[-500,0,0],"zone":[-700,-200,-50,-300,200,100]},{"cp":1,"name":"c2","kind":"cache","pos":[500,0,64],"zone":null}],
			  "spawn_zones":[{"cp":1,"team":"security","box":[-1000,-500,0,-900,-400,100]}]}'::jsonb)`,
		// A map loaded but never played still has its floor plan and layout.
		`INSERT INTO map_nav_upload VALUES ('quietmap_coop', 10, 5, 1, 1, 0, 0, 0, 0, 100, 100, 0, 0, 0)`,
		`SELECT stats_map_nav_finish('quietmap_coop', 10, 5, 1, 16::smallint, 3::smallint, 5)`,
		`SELECT stats_record_layout('quietmap_coop', 'survival', '{"objectives":[{"cp":0,"name":"cachepoint_a","kind":"cache","pos":[50,50,0],"zone":null}]}'::jsonb)`,
		`WITH r AS (SELECT ` + key + ` AS id) UPDATE map_runs SET objective_layout_id = (SELECT objective_layout_id FROM objective_layouts WHERE map_name = 'testmap_coop')
			WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND objective_layout_id IS NULL`,
		`WITH r AS (SELECT ` + key + ` AS id) UPDATE map_runs SET map_version_id = f.map_version_id FROM map_nav_files f
			WHERE map_runs.map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND map_runs.map_version_id IS NULL
			AND f.map_name = 'testmap_coop' AND f.nav_size = 100 AND f.nav_bsp_size = 50 AND f.area_count = 2`,
	} {
		if err := execAll(ctx, game, stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}

	bot, err := NewPostgresStatsDB(db.urlFor("discord-bot"))
	if err != nil {
		t.Fatal(err)
	}
	defer bot.Close()
	d, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Map: "testmap", From: time.Unix(0, 0), To: time.Now().Add(time.Hour)})
	if err != nil {
		t.Fatalf("HeatmapData: %v", err)
	}
	if d.Map != "testmap_coop" || d.Mode != "checkpoint" || len(d.Areas) != 2 || d.MinX != -1000 || d.MaxX != 1000 {
		t.Errorf("floor plan: %+v", d)
	}
	if len(d.Objectives) != 2 || !d.Objectives[1].Cache || d.Objectives[0].Zone == nil || len(d.Zones) != 1 {
		t.Errorf("layout: %+v %+v", d.Objectives, d.Zones)
	}
	kinds := map[heatEventKind]int{}
	for _, e := range d.Events {
		kinds[e.Kind]++
	}
	if kinds[evBotKilled] != 1 || kinds[evPlayerKilledByBot] != 1 || kinds[evPlayerDiedOther] != 1 || kinds[evExplosion] != 1 || kinds[evBotDiedOther] != 2 {
		t.Errorf("events: %v", kinds)
	}
	for _, e := range d.Events {
		// The bot kill came before A was captured, the player death after.
		if e.Kind == evBotKilled && e.Phase != 0 || e.Kind == evPlayerKilledByBot && e.Phase != 1 {
			t.Errorf("phase of %+v", e)
		}
	}
	for _, show := range []heatShow{showBotsKilled, showBotsDiedOther} {
		if _, err := renderHeatmap(d, heatState{Show: show, View: viewHeat, Obj: true, Spawn: true, Lines: true}); err != nil {
			t.Errorf("rendering %s from what the database gave: %v", show, err)
		}
	}
	// The bot kill stays the only one in bots_killed.
	n := 0
	for i := range d.Events {
		if showBotsKilled.includes(&d.Events[i]) {
			n++
		}
	}
	if n != 1 {
		t.Errorf("bots_killed has %d events, want 1", n)
	}
	if q, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Map: "quietmap", Mode: "survival", From: time.Unix(0, 0), To: time.Now()}); err != nil ||
		len(q.Objectives) != 1 || !q.Candidates || len(q.Events) != 0 {
		t.Errorf("a map loaded but never played: %v, %+v", err, q)
	}
	// A player filter, and a map nobody recorded.
	if d, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Map: "testmap_coop", Player: 76561198000000001, From: time.Unix(0, 0), To: time.Now()}); err != nil || len(d.Events) != 3 {
		t.Errorf("player filter: %v, %+v", err, d)
	}
	// An incident (#150): the team kill by kind, then by its ID with no map, then its round.
	all := time.Unix(0, 0)
	tk, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Map: "testmap_coop", KillKind: "team_kill", From: all, To: time.Now()})
	if err != nil || len(tk.Events) != 1 || tk.Events[0].Kind != evPlayerDiedOther || !tk.Events[0].HasK || tk.Filter != "team kills" {
		t.Fatalf("team kills: %v, %+v", err, tk)
	}
	var tkID, roundID int64
	if err := game.QueryRow(ctx, `SELECT kill_id, round_id FROM kills WHERE attacker_steam_id = 76561198000000002`).Scan(&tkID, &roundID); err != nil {
		t.Fatal(err)
	}
	if byID, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Kills: []int64{tkID}, From: all, To: time.Now()}); err != nil ||
		byID.Map != "testmap_coop" || byID.Mode != "checkpoint" || len(byID.Events) != 1 || byID.Events[0].At != 1764086730 {
		t.Errorf("by kill ID: %v, %+v", err, byID)
	}
	if byRound, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Rounds: []int64{roundID}, From: all, To: time.Now()}); err != nil || len(byRound.Events) != len(d.Events) {
		t.Errorf("by round: %v, %d events, want %d", err, len(byRound.Events), len(d.Events))
	}
	if none, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Map: "testmap_coop", Rounds: []int64{roundID + 1000}, From: all, To: time.Now()}); err != nil || len(none.Events) != 0 {
		t.Errorf("another round: %v, %+v", err, none)
	}
	if _, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Kills: []int64{tkID + 1000}, From: all, To: time.Now()}); err == nil {
		t.Error("an unknown kill ID was drawn")
	}
	if _, err := bot.HeatmapData(ctx, "insurgency-test", heatQuery{Map: "nowhere", From: time.Unix(0, 0), To: time.Now()}); err == nil {
		t.Error("an unrecorded map was found")
	}
	// Main has the tables but nothing recorded.
	if _, err := bot.HeatmapData(ctx, "public", heatQuery{Map: "testmap", From: time.Unix(0, 0), To: time.Now()}); err == nil {
		t.Error("main has no floor plans yet")
	}
}

func TestSchemaDocBriefTables(t *testing.T) {
	doc := renderSchemaDoc([]string{"main"}, map[string][]schemaTable{"main": {
		{Name: "map_nav_areas", Comment: "Areas.", Columns: []schemaColumn{{"nw_x", "real", "Corner."}}},
		{Name: "explosions", Comment: "Explosions.", Columns: []schemaColumn{{"x", "real", "Where."}}},
	}})
	if strings.Contains(doc, "nw_x") || !strings.Contains(doc, "- map_nav_areas: Areas. (Columns not listed") {
		t.Errorf("geometry table columns listed:\n%s", doc)
	}
	if !strings.Contains(doc, "  - x real: Where.") {
		t.Errorf("other tables lost their columns:\n%s", doc)
	}
}
