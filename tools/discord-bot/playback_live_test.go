package main

import (
	"context"
	"os"
	"runtime"
	"strconv"
	"testing"
	"time"
)

// TestPlaybackLive plays back a recorded round end to end: its events from
// the stats database, its movement from the trace bucket. It runs only when
// pointed at both:
//
//	STATS_DB_URL=... PLAYBACK_LIVE_SCHEMA=public PLAYBACK_LIVE_ROUND=944 \
//	TRACE_S3_ENDPOINT=https://s3.<domain> AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... \
//	go test -run TestPlaybackLive -v ./
//
// With -tags astiav it encodes the video too (PLAYBACK_TEST_OUT keeps it).
func TestPlaybackLive(t *testing.T) {
	dbURL, round := os.Getenv("STATS_DB_URL"), os.Getenv("PLAYBACK_LIVE_ROUND")
	if dbURL == "" || round == "" || os.Getenv("TRACE_S3_ENDPOINT") == "" {
		t.Skip("STATS_DB_URL, PLAYBACK_LIVE_ROUND and TRACE_S3_ENDPOINT not set")
	}
	roundID, err := strconv.ParseInt(round, 10, 64)
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	db, err := NewPostgresStatsDB(dbURL)
	if err != nil {
		t.Fatal(err)
	}
	b := &traceBucket{Endpoint: os.Getenv("TRACE_S3_ENDPOINT"), Bucket: getEnv("TRACE_S3_BUCKET", "tug2-traces"), Region: "us-east-1",
		AccessKey: os.Getenv("AWS_ACCESS_KEY_ID"), SecretKey: os.Getenv("AWS_SECRET_ACCESS_KEY")}
	d, err := db.HeatmapData(ctx, getEnv("PLAYBACK_LIVE_SCHEMA", "public"), heatQuery{Rounds: []int64{roundID}, NoHits: true, Traces: true,
		From: time.Unix(0, 0), To: time.Now().Add(time.Hour)})
	if err != nil {
		t.Fatal(err)
	}
	if len(d.Traces) == 0 {
		t.Fatal("no trace for that round")
	}
	events := make([]*heatEvent, len(d.Events))
	for i := range d.Events {
		events[i] = &d.Events[i]
	}
	runtime.GC()
	var before runtime.MemStats
	runtime.ReadMemStats(&before)
	start := time.Now()
	m, err := loadMovement(ctx, b, d, events)
	if err != nil {
		t.Fatal(err)
	}
	var after runtime.MemStats
	runtime.ReadMemStats(&after)
	tr := m.rounds[0]
	lives, points := 0, 0
	for _, track := range tr.Tracks {
		lives += len(track.Lives)
		for _, l := range track.Lives {
			points += len(l.XY) / 2
		}
	}
	t.Logf("trace: %d bytes, read in %s, %d tracks, %d lives, %d positions, %d kills; Go heap allocated %d MB during the read",
		d.Traces[roundID].Bytes, time.Since(start).Round(time.Millisecond), len(tr.Tracks), lives, points, len(tr.Kills),
		(after.TotalAlloc-before.TotalAlloc)>>20)
	_, matched, spread := alignTrace(tr, events)
	t.Logf("aligned by %d of %d kills; offset from started_at %+.3f s; middle half of differences within %.3f s",
		matched, len(tr.Kills), m.offsets[0]-float64(tr.StartedAt.Unix()), spread)

	// How well it lines up: each trace kill's victim position against the
	// nearest database kill, after the offset.
	plan, err := planPlayback(d, 0, m, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("plan: %d events, %.0f s of game at %gx, %d frames", len(plan.events), plan.end-plan.start, plan.speed, plan.frames)
	start = time.Now()
	out, err := renderPlayback(ctx, d, plan, encodeMP4)
	if err == errNoVideo {
		enc := &fakeEncoder{}
		out, err = renderPlayback(ctx, d, plan, enc.encode)
	}
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("rendered %d bytes in %s", len(out), time.Since(start).Round(time.Millisecond))
	if name := os.Getenv("PLAYBACK_TEST_OUT"); name != "" && videoAvailable {
		if err := os.WriteFile(name, out, 0o644); err != nil {
			t.Fatal(err)
		}
	}
}
