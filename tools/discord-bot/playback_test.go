package main

import (
	"context"
	"encoding/json"
	"image"
	"slices"
	"strings"
	"testing"
	"time"
)

// fakeEncoder counts frames and checks their size, and returns a video of
// size bytes.
type fakeEncoder struct {
	frames, w, h int
	crfs         []int
	size         func(crf int) int
}

func (f *fakeEncoder) encode(w, h, fps, crf int, frames func(func(*image.RGBA) error) error) ([]byte, error) {
	f.w, f.h, f.frames = w, h, 0
	f.crfs = append(f.crfs, crf)
	err := frames(func(img *image.RGBA) error {
		if img.Rect.Dx() != w || img.Rect.Dy() != h {
			return context.Canceled
		}
		f.frames++
		return nil
	})
	if err != nil {
		return nil, err
	}
	n := 1000
	if f.size != nil {
		n = f.size(crf)
	}
	return make([]byte, n), nil
}

func playbackTestData() *heatData {
	d := testHeatData(0)
	base := float64(time.Date(2026, 12, 7, 21, 0, 0, 0, time.UTC).Unix())
	// A 20-minute round: kills every 10 s, a hit (not shown) and explosions.
	for i := range 120 {
		kind := []heatEventKind{evBotKilled, evPlayerKilledByBot, evPlayerHit, evExplosion, evBotDiedOther, evPlayerDiedOther}[i%6]
		d.Events = append(d.Events, heatEvent{Round: 7, At: base + float64(10*i), Kind: kind, VX: float32(i*30 - 1800), VY: 100,
			KX: 0, KY: -300, HasK: kind != evExplosion && kind != evBotDiedOther, KHuman: kind == evBotKilled, What: "grenade_m67", Phase: -1})
	}
	d.Phases = objectiveRounds{7: {done: []phaseMark{{At: base + 300, CP: 0}}, counters: []counterSpan{{From: base + 600, To: base + 700, CP: 1}}}}
	return d
}

func TestPlanPlayback(t *testing.T) {
	d := playbackTestData()
	p, err := planPlayback(d, 0, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	// Hits are left out; the rest are in time order.
	if p.deaths != 80 || p.exps != 20 || len(p.events) != 100 {
		t.Errorf("deaths %d, explosions %d, events %d", p.deaths, p.exps, len(p.events))
	}
	// 1196 s of game: the slowest speed under 90 s of video is 15x.
	if p.speed != 15 || p.frames != int((p.end-p.start)/15*playbackFPS)+1 {
		t.Errorf("speed %g, frames %d", p.speed, p.frames)
	}
	if p, _ := planPlayback(d, 10, nil, true); p == nil || p.speed != 10 {
		t.Errorf("asked-for speed ignored: %g", p.speed)
	}
	if _, err := planPlayback(d, 1, nil, true); err == nil {
		t.Error("a 20-minute video at 1x was accepted")
	}
	// A tiny speed must not overflow the frame count into an accepted plan.
	if _, err := planPlayback(d, 1e-20, nil, true); err == nil {
		t.Error("speed 1e-20 was accepted")
	}
	if _, err := planPlayback(testHeatData(0), 0, nil, true); err == nil {
		t.Error("nothing to play was accepted")
	}

	// The objective label follows the round's completions and counterattacks.
	at := func(sec float64) string { return playbackPhase(d, p, p.events[0].At+sec) }
	if at(10) != "attacking A" || at(400) != "attacking B" || at(650) != "counterattack on B" {
		t.Errorf("phases %q, %q, %q", at(10), at(400), at(650))
	}
	// Between two rounds the label stays with the round that just ended.
	d2 := playbackTestData()
	last := d2.Events[len(d2.Events)-1].At
	d2.Events = append(d2.Events, heatEvent{Round: 8, At: last + 300, Kind: evBotKilled, Phase: -1})
	d2.Phases[8] = &roundPhases{}
	p2, err := planPlayback(d2, 0, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	if got := playbackPhase(d2, p2, last+100); got != "attacking B" {
		t.Errorf("between rounds: %q", got)
	}
}

func TestRenderPlayback(t *testing.T) {
	d := playbackTestData()
	p, _ := planPlayback(d, 0, nil, true)
	enc := &fakeEncoder{}
	out, err := renderPlayback(context.Background(), d, p, enc.encode)
	if err != nil || len(out) != 1000 {
		t.Fatalf("%v, %d bytes", err, len(out))
	}
	if enc.frames != p.frames || enc.w%2 != 0 || enc.h%2 != 0 || enc.w < 600 {
		t.Errorf("%d frames of %dx%d, want %d of even size", enc.frames, enc.w, enc.h, p.frames)
	}
	// Too big: once more at lower quality, then an error.
	enc = &fakeEncoder{size: func(crf int) int {
		if crf > 24 {
			return 2000
		}
		return playbackMaxBytes + 1
	}}
	if _, err := renderPlayback(context.Background(), d, p, enc.encode); err != nil || !slices.Equal(enc.crfs, []int{24, 31}) {
		t.Errorf("retry: %v, crfs %v", err, enc.crfs)
	}
	enc = &fakeEncoder{size: func(int) int { return playbackMaxBytes + 1 }}
	if _, err := renderPlayback(context.Background(), d, p, enc.encode); err == nil {
		t.Error("an oversized video was accepted")
	}
	// A cancelled request stops drawing.
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := renderPlayback(ctx, d, p, (&fakeEncoder{}).encode); err == nil {
		t.Error("drew on after cancelling")
	}
}

func TestPlaybackTool(t *testing.T) {
	enc := &fakeEncoder{}
	old := playbackEncoder
	playbackEncoder = enc.encode
	defer func() { playbackEncoder = old }()

	cfg := &Config{
		StatsDBURL:  "postgres://unused",
		ServerOrder: []string{"test"},
		Servers:     map[string]GameServer{"test": {Name: "test", StatsAPIURL: "http://y", StatsDBSchema: "insurgency-test"}},
	}
	db := &fakeStatsDB{heat: map[string]*heatData{"insurgency-test": playbackTestData()}}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), nil, nil, db)
	if _, ok := ts.tools["map_playback"]; ok != videoAvailable {
		t.Errorf("map_playback offered: %v, video available: %v", ok, videoAvailable)
	}
	ts.addPlaybackTool(cfg, []string{"test"}, db)

	tc := &toolContext{}
	out, err := ts.Run(context.Background(), tc, "map_playback", json.RawMessage(`{"round_ids":[7],"kill_kind":"team_kill"}`))
	if err != nil {
		t.Fatal(err)
	}
	if tc.playback == nil || len(tc.playback.MP4) != 1000 || tc.playback.Name != "testmap_coop-playback.mp4" || enc.frames == 0 {
		t.Fatalf("no video for the reply: %+v", tc.playback)
	}
	if q := db.heatQuery; !slices.Equal(q.Rounds, []int64{7}) || q.KillKind != "team_kill" {
		t.Errorf("query %+v", q)
	}
	enc2, _ := json.Marshal(out)
	if !db.heatQuery.NoHits {
		t.Error("playback loaded hits")
	}
	if _, err := ts.Run(context.Background(), tc, "map_playback", json.RawMessage(`{"round_ids":[7]}`)); err == nil {
		t.Error("a second video in one answer was accepted")
	}
	for _, want := range []string{`"deaths":80`, `"speed":15`, `"video_seconds":80`, `"from_unix":`, `"to_unix":`} {
		if !strings.Contains(string(enc2), want) {
			t.Errorf("summary lacks %s: %s", want, enc2)
		}
	}
	if _, err := ts.Run(context.Background(), &toolContext{}, "map_playback",
		json.RawMessage(`{"map":"testmap","since":"2026-12-07 21:00","until":"2026-12-07 21:30:30"}`)); err != nil {
		t.Errorf("a window: %v", err)
	} else if q := db.heatQuery; q.Map != "testmap" || q.To.Sub(q.From) != 30*time.Minute+30*time.Second {
		t.Errorf("window query %+v", q)
	}
	for _, bad := range []string{`{}`, `{"map":"x"}`, `{"since":"2026-12-07","until":"2026-12-08"}`,
		`{"map":"x","since":"2026-12-07 00:00","until":"2026-12-07 04:00"}`, `{"round_ids":[7],"speed":-1}`, `{"round_ids":[7],"speed":0.5}`, `{"round_ids":[7],"speed":1e-20}`,
		`{"round_ids":[7],"kill_kind":"friendly"}`, `{"round_ids":[1,2,3,4,5,6,7,8,9,10,11]}`} {
		if _, err := ts.Run(context.Background(), &toolContext{}, "map_playback", json.RawMessage(bad)); err == nil {
			t.Errorf("%s accepted", bad)
		}
	}
}
