package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestTraceSignMatchesAWSExample(t *testing.T) {
	b := &traceBucket{Region: "us-east-1", AccessKey: "AKIAIOSFODNN7EXAMPLE", SecretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
		now: func() time.Time { return time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC) }}
	req, _ := http.NewRequest(http.MethodGet, "https://examplebucket.s3.amazonaws.com/test.txt", nil)
	req.Header.Set("Range", "bytes=0-9")
	b.sign(req, emptySHA256)
	want := "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, " +
		"SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
	if got := req.Header.Get("Authorization"); got != want {
		t.Fatalf("Authorization\n got %s\nwant %s", got, want)
	}
}

func TestSampleXY(t *testing.T) {
	var s sampleXY
	in := `[ [1.5, -2.25, 8.0, 90, "weapon_]\"x", 31, [1,2]] ,[3e2,4,0,0,"",0,0],[-0.5,6.0,1]]`
	if err := json.Unmarshal([]byte(in), &s); err != nil {
		t.Fatal(err)
	}
	want := []float32{1.5, -2.25, 300, 4, -0.5, 6}
	if fmt.Sprint([]float32(s)) != fmt.Sprint(want) {
		t.Errorf("got %v, want %v", s, want)
	}
	for _, bad := range []string{`{}`, `[[1]]`, `[[1,"x"]]`, `[[1,2,"unterminated]]`, `[[1,2]`} {
		var s sampleXY
		if err := json.Unmarshal([]byte(bad), &s); err == nil {
			t.Errorf("%s accepted: %v", bad, s)
		}
	}
}

// testTrace is a gzipped human-trace v2 document: a person walking east at
// 32 Hz from x=0 for 10 s (killed at the end), and a bot at 4 Hz standing at
// (500, 500) from 2 s to 8 s. started_at is cut to the second, as the plugin
// writes it.
func testTrace(t *testing.T) []byte {
	t.Helper()
	var samples, botSamples []string
	for i := range 321 { // 0..10 s
		samples = append(samples, fmt.Sprintf(`[%g,0.0,8.0,90.0,-5.0,0,0,0,0,0,0,0,"weapon_m4a1",31,100]`, float64(i)*10))
	}
	for range 25 { // 2..8 s
		botSamples = append(botSamples, `[500.0,500.0,0.0,0,0,0,0,0,1,0,0,1,"weapon_akm",30,100]`)
	}
	doc := `{"schema":"human-trace","version":2,"round":"r","session":"s","map":"ministry_coop","mode":"checkpoint",` +
		`"started_at":"2026-12-07T21:00:00Z","rate_hz":32,"bot_rate_hz":4,"settings":{"tickrate":64},"stages":2,"round_seconds":10,` +
		`"players":[{"id":"p1","bot":false,"team":2,"lives":[{"start":0,"end":10,"died":true,"kit":{},"mags":[],"samples":[` + strings.Join(samples, ",") + `]}]},` +
		`{"id":"b1","bot":true,"team":3,"lives":[{"start":2,"end":8,"died":false,"kit":{},"samples":[` + strings.Join(botSamples, ",") + `]}]}],` +
		`"events":[{"t":0.5,"type":"round_start"},{"t":10,"type":"kill","attacker":"b1","victim":"p1","weapon":"weapon_akm"},{"t":10,"type":"round_end","reason":"other"}]}`
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write([]byte(doc))
	_ = zw.Close()
	return buf.Bytes()
}

func TestReadAndAlignTrace(t *testing.T) {
	tr, err := readTrace(bytes.NewReader(testTrace(t)))
	if err != nil {
		t.Fatal(err)
	}
	if len(tr.Tracks) != 2 || len(tr.Kills) != 1 || tr.Kills[0].Victim != "p1" {
		t.Fatalf("tracks %d, kills %+v", len(tr.Tracks), tr.Kills)
	}
	p := tr.Tracks[0].Lives[0]
	if x, _, ok := p.at(2.5); !ok || math.Abs(float64(x)-800) > 0.01 {
		t.Errorf("person at 2.5 s: %v %v", x, ok)
	}
	b := tr.Tracks[1].Lives[0]
	if b.Step != 0.25 || b.Start != 2 {
		t.Errorf("bot life %+v", b)
	}
	if _, _, ok := b.at(9); ok {
		t.Error("bot drawn after its life")
	}

	// The database saw the kill at 21:00:10.7: the trace's clock is 0.7 s
	// after its started_at.
	base := float64(time.Date(2026, 12, 7, 21, 0, 0, 0, time.UTC).Unix())
	events := []*heatEvent{
		{At: base + 10.7, Kind: evPlayerKilledByBot, VX: 3200, VY: 0},
		{At: base + 10.5, Kind: evBotKilled, VX: -900, VY: 0}, // elsewhere: not a match
	}
	off, matched, _ := alignTrace(tr, events)
	if matched != 1 || math.Abs(off-(base+0.7)) > 1e-6 {
		t.Errorf("offset %v (matched %d), want %v", off, matched, base+0.7)
	}
	if off, matched, _ := alignTrace(tr, nil); matched != 0 || off != base {
		t.Errorf("no kills to match: %v %v", off, matched)
	}

	if _, err := readTrace(strings.NewReader("not json")); err == nil {
		t.Error("garbage was accepted")
	}
	// Already unzipped (a transport that decompressed it): read as it is.
	zr, _ := gzip.NewReader(bytes.NewReader(testTrace(t)))
	plain, _ := io.ReadAll(zr)
	if tr, err := readTrace(bytes.NewReader(plain)); err != nil || len(tr.Tracks) != 2 {
		t.Errorf("unzipped trace: %v", err)
	}
}

func TestLoadMovement(t *testing.T) {
	trace := testTrace(t)
	var auth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth = r.Header.Get("Authorization")
		if r.Header.Get("Accept-Encoding") != "identity" {
			t.Errorf("Accept-Encoding %q", r.Header.Get("Accept-Encoding"))
		}
		if r.URL.Path != "/tug2-traces/v2/2026/12/07/r.trace.json.gz" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(trace)
	}))
	defer srv.Close()
	b := &traceBucket{Endpoint: srv.URL, Bucket: "tug2-traces", Region: "us-east-1", AccessKey: "AK", SecretKey: "SK"}
	d := &heatData{Traces: map[int64]traceObject{7: {Key: "v2/2026/12/07/r.trace.json.gz", Bytes: int64(len(trace))}}}
	m, err := loadMovement(context.Background(), b, d, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(auth, "AWS4-HMAC-SHA256 Credential=AK/") {
		t.Errorf("unsigned request: %q", auth)
	}
	base := float64(time.Date(2026, 12, 7, 21, 0, 0, 0, time.UTC).Unix())
	lo, hi, ok := m.span()
	if !ok || lo != base || hi != base+10 {
		t.Errorf("span %v-%v %v", lo, hi, ok)
	}
	n := 0
	m.positions(base+5, func(x, y float32, bot bool) { n++ })
	if n != 2 {
		t.Errorf("%d alive at 5 s, want 2", n)
	}

	// A missing object alone is an error; beside a good one it is left out.
	d.Traces[8] = traceObject{Key: "v2/missing", Bytes: 10}
	if m, err := loadMovement(context.Background(), b, d, nil); err != nil || len(m.rounds) != 1 {
		t.Errorf("one missing: %v", err)
	}
	if _, err := loadMovement(context.Background(), b, &heatData{Traces: map[int64]traceObject{8: {Key: "v2/missing"}}}, nil); err == nil {
		t.Error("all missing was accepted")
	}

	// The tool draws it: the video spans the trace, not just the events.
	enc := &fakeEncoder{}
	old := playbackEncoder
	playbackEncoder = enc.encode
	defer func() { playbackEncoder = old }()
	cfg := &Config{
		StatsDBURL:  "postgres://unused",
		ServerOrder: []string{"test"},
		Servers:     map[string]GameServer{"test": {Name: "test", StatsAPIURL: "http://y", StatsDBSchema: "insurgency-test"}},
		TraceBucket: b,
	}
	hd := testHeatData(0)
	hd.Events = []heatEvent{{Round: 7, At: base + 10.7, Kind: evPlayerKilledByBot, VX: 3200, VY: 0, Phase: -1}}
	hd.To = time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC)
	hd.Traces = map[int64]traceObject{7: {Key: "v2/2026/12/07/r.trace.json.gz", Bytes: int64(len(trace))}}
	db := &fakeStatsDB{heat: map[string]*heatData{"insurgency-test": hd}}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), nil, nil, db)
	ts.addPlaybackTool(cfg, []string{"test"}, db)
	tc := &toolContext{}
	out, err := ts.Run(context.Background(), tc, "map_playback", json.RawMessage(`{"round_ids":[7]}`))
	if err != nil {
		t.Fatal(err)
	}
	if !db.heatQuery.Traces {
		t.Error("traces not asked for")
	}
	enc2, _ := json.Marshal(out)
	if !strings.Contains(string(enc2), `"movement_rounds":1`) || strings.Contains(string(enc2), "movement_note") {
		t.Errorf("result %s", enc2)
	}
	// 0.7 s to 13.7 s (the kill plus 3 s) at 1x.
	if want := int(math.Ceil(13*playbackFPS)) + 1; enc.frames != want {
		t.Errorf("%d frames, want %d", enc.frames, want)
	}
	// movement false: no traces.
	if _, err := ts.Run(context.Background(), &toolContext{}, "map_playback", json.RawMessage(`{"round_ids":[7],"movement":false}`)); err != nil || db.heatQuery.Traces {
		t.Errorf("movement false: %v, traces %v", err, db.heatQuery.Traces)
	}
}

func TestTraceBucketConfig(t *testing.T) {
	t.Setenv("DISCORD_TOKEN", "x")
	t.Setenv("ANTHROPIC_API_KEY", "test")
	t.Setenv("DISCORD_CHANNEL_ID", "1")
	t.Setenv("SERVERS", `[{"name":"main","stats_api_url":"http://internal"}]`)
	cfg, err := ParseConfig()
	if err != nil || cfg.TraceBucket != nil {
		t.Fatalf("no endpoint: %v, %+v", err, cfg.TraceBucket)
	}
	t.Setenv("TRACE_S3_ENDPOINT", "https://s3.example.com")
	if _, err := ParseConfig(); err == nil {
		t.Error("an endpoint without credentials was accepted")
	}
	t.Setenv("AWS_ACCESS_KEY_ID", "AK")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "SK")
	cfg, err = ParseConfig()
	if err != nil || cfg.TraceBucket == nil || cfg.TraceBucket.Bucket != "tug2-traces" || cfg.TraceBucket.Region != "us-east-1" {
		t.Fatalf("%v, %+v", err, cfg.TraceBucket)
	}
	t.Setenv("TRACE_S3_ENDPOINT", "s3.example.com")
	if _, err := ParseConfig(); err == nil {
		t.Error("an endpoint without a scheme was accepted")
	}
}
