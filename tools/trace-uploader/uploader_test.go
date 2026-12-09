package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// AWS's published SigV4 example for S3 (GET Object with a Range header).
func TestSignMatchesAWSExample(t *testing.T) {
	s := &S3{Region: "us-east-1", AccessKey: "AKIAIOSFODNN7EXAMPLE", SecretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
		now: func() time.Time { return time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC) }}
	req, _ := http.NewRequest(http.MethodGet, "https://examplebucket.s3.amazonaws.com/test.txt", nil)
	req.Header.Set("Range", "bytes=0-9")
	s.sign(req, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
	want := "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, " +
		"SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
	if got := req.Header.Get("Authorization"); got != want {
		t.Fatalf("Authorization\n got %s\nwant %s", got, want)
	}
}

const (
	roundID   = "0123456789abcdef0123456789abcdef"
	sessionID = "fedcba9876543210fedcba9876543210"
	human     = "11111111111111111111111111111111"
	bot       = "22222222222222222222222222222222"
)

// A spool as gg2_trace writes it: every line kind and every event type, 32 Hz people and 4 Hz bots.
func syntheticSpool(cutOff bool) string {
	var b strings.Builder
	w := func(format string, args ...any) { fmt.Fprintf(&b, format+"\n", args...) }
	w(`{"k":"head","schema":"human-trace","version":2,"round":"%s","session":"%s","map":"ministry_coop","mode":"checkpoint","started_at":"2026-12-04T06:30:00Z","rate_hz":32,"bot_rate_hz":4,"settings":{"tickrate":64,"theater":{"name":"tug2","sha256":"%s"},"cvars":{"mp_roundtime":"900","mp_cp_capture_time":"30"}}}`,
		roundID, sessionID, strings.Repeat("ab", 32))
	w(`{"k":"player","id":"%s","bot":false,"team":2}`, human)
	w(`{"k":"player","id":"%s","bot":true,"team":3}`, bot)
	w(`{"k":"life","id":"%s","start":0.015625,"class":"template_rifleman_security"}`, human)
	w(`{"k":"life","id":"%s","start":0.015625,"class":"template_rifleman_insurgent"}`, bot)
	w(`{"k":"e","t":0.500000,"type":"round_start"}`)
	w(`{"k":"e","t":0.500000,"type":"round_timer","deadline":900.000}`)
	w(`{"k":"e","t":0.500000,"type":"objective_active","stage":0,"kind":"capture"}`)
	w(`{"k":"kit","id":"%s","kit":{"class":"template_rifleman_security","primary":"weapon_m4a1","primary_attachments":["optic_aimpoint"],"secondary":"weapon_m9","explosives":{"weapon_m67":2},"armor":"ins_heavy_armor"}}`, human)
	w(`{"k":"kit","id":"%s","kit":{"class":"template_rifleman_insurgent","primary":"weapon_akm","primary_attachments":[],"secondary":"","explosives":{},"armor":""}}`, bot)
	sample := `[100.0,200.0,8.0,90.0,-5.0,0.0,0.0,0.0,0,0,0,0,"weapon_m4a1",31,100]`
	// Human: 3 s of samples (96), in chunks as the plugin flushes them.
	for chunk := 0; chunk < 4; chunk++ {
		w(`{"k":"s","id":"%s","d":[%s]}`, human, strings.TrimSuffix(strings.Repeat(sample+",", 24), ","))
	}
	w(`{"k":"s","id":"%s","d":[%s]}`, bot, strings.TrimSuffix(strings.Repeat(`[0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,1,0,0,1,"weapon_akm",30,100],`, 12), ","))
	w(`{"k":"mags","id":"%s","t":0.015625,"m":[30,30,30]}`, human)
	w(`{"k":"mags","id":"%s","t":0.015625,"m":[30,30]}`, bot)
	ev := []string{
		`"type":"shot","player":"H","weapon":"weapon_m4a1","origin":[100.0,200.0,72.0],"dir":[90.00,-5.00],"spread":0.500`,
		`"type":"shot","player":"H","weapon":"weapon_m590","origin":[100.0,200.0,72.0],"dir":[90.00,-5.00],"spread":3.000,"pellets":[[89.50,-5.10],[90.40,-4.90]]`,
		`"type":"damage","attacker":"H","victim":"B","weapon":"weapon_m4a1","hitgroup":2,"amount":40`,
		`"type":"damage","attacker":null,"victim":"H","weapon":"world","hitgroup":0,"amount":5`,
		`"type":"throw","player":"H","weapon":"weapon_m67","origin":[1.0,2.0,3.0],"dir":[10.00,20.00],"cooked":1.250`,
		`"type":"throw","player":"B","weapon":"weapon_molotov","origin":[1.0,2.0,3.0],"dropped":true`,
		`"type":"pin_pulled","player":"H","weapon":"weapon_molotov"`,
		`"type":"throw_cancelled","player":"H","weapon":"weapon_molotov"`,
		`"type":"detonate","weapon":"grenade_m67","pos":[5.0,6.0,7.0],"player":"H"`,
		`"type":"drop","player":"H","item":"weapon_m4a1","pos":[1.0,2.0,3.0],"clip":12`,
		`"type":"pickup","player":"H","item":"weapon_pkm","clip":100,"replaced":"weapon_m4a1"`,
		`"type":"door","entity":512,"state":"open","player":"H","hammer":5551`,
		`"type":"break","entity":700,"class":"func_breakable_surf","player":"H","weapon":"grenade_ied","hammer":42`,
		`"type":"fire_support_call","player":"H","kind":"m18_arty","target":[10.0,20.0,30.0]`,
		`"type":"fire_support_impact","kind":"m18_arty","pos":[11.0,21.0,30.0]`,
		`"type":"fire_mode","player":"H","weapon":"weapon_m4a1","mode":"auto"`,
		`"type":"bipod","player":"H","weapon":"weapon_m249","deployed":true`,
		`"type":"rack","player":"H","weapon":"weapon_m4a1"`,
		`"type":"jump","player":"H","pos":[1.0,2.0,3.0]`,
		`"type":"reload_start","player":"H","weapon":"weapon_m4a1","kind":"tactical","clip":12`,
		`"type":"reload_end","player":"H","weapon":"weapon_m4a1","clip":31,"interrupted":false,"mag_out":11,"mag_in":30`,
		`"type":"round_loaded","player":"H","weapon":"weapon_m590","clip":5`,
		`"type":"resupply","player":"H"`,
		`"type":"kit_change","player":"H","kit":{"class":"template_rifleman_security","primary":"weapon_m4a1","primary_attachments":[],"secondary":"","explosives":{},"armor":""}`,
		`"type":"zone_enter","player":"H","stage":0`,
		`"type":"capture_start","stage":0,"attackers_alive":1`,
		`"type":"capture_interrupted","stage":0,"attackers_alive":1`,
		`"type":"zone_leave","player":"H","stage":0`,
		`"type":"capture_end","stage":0,"attackers_alive":1`,
		`"type":"counterattack_start","stage":0`,
		`"type":"counterattack_end","stage":0`,
		`"type":"objective_active","stage":1,"kind":"cache"`,
		`"type":"cache_damaged","stage":1,"weapon":"grenade_m67","amount":20.0,"by":"H"`,
		`"type":"cache_damaged","stage":1,"weapon":"env_explosion","amount":180.0`,
		`"type":"cache_destroyed","stage":1,"by":"H","weapon":"weapon_c4_clicker"`,
		`"type":"blinded","player":"H","hold":5.540,"fade":11.540,"alpha":255`,
		`"type":"light","player":"H","weapon":"weapon_m4a1","kind":"flashlight","on":true`,
		`"type":"nvg","player":"H","on":true`,
	}
	for i, e := range ev {
		e = strings.ReplaceAll(strings.ReplaceAll(e, `"H"`, `"`+human+`"`), `"B"`, `"`+bot+`"`)
		w(`{"k":"e","t":%.6f,%s}`, 1.0+float64(i)*0.03125, e)
	}
	// The bot's kill comes before a late event written earlier in the file (the uploader sorts).
	w(`{"k":"end","id":"%s","t":2.500000,"died":true}`, bot)
	w(`{"k":"e","t":2.500000,"type":"kill","attacker":"%s","victim":"%s","weapon":"weapon_m4a1"}`, human, bot)
	if cutOff {
		// The server stopped mid-line.
		b.WriteString(`{"k":"s","id":"` + human + `","d":[[1.0,`)
		return b.String()
	}
	w(`{"k":"end","id":"%s","t":3.000000,"died":false}`, human)
	w(`{"k":"e","t":3.000000,"type":"round_end","reason":"capture"}`)
	w(`{"k":"tail","round_seconds":3.000000,"stages":2}`)
	return b.String()
}

func assembled(t *testing.T, spool string) (*Trace, map[string]any, []byte) {
	t.Helper()
	tr, err := Assemble(strings.NewReader(spool))
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	if err := tr.JSON(&buf); err != nil {
		t.Fatal(err)
	}
	var doc map[string]any
	if err := json.Unmarshal(buf.Bytes(), &doc); err != nil {
		t.Fatal(err)
	}
	return tr, doc, buf.Bytes()
}

// mapgen-trace check, insurgency-mapgen's own validator. make check sets TRACE_OUT and runs the
// validator (Python 3.12) over the files left there; with MAPGEN_TRACE set or mapgen-trace on the PATH
// the test runs it itself.
func mapgenCheck(t *testing.T, doc []byte) {
	t.Helper()
	if out := os.Getenv("TRACE_OUT"); out != "" {
		var buf bytes.Buffer
		gz := gzip.NewWriter(&buf)
		gz.Write(doc)
		gz.Close()
		if err := os.MkdirAll(out, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(out, t.Name()+".trace.json.gz"), buf.Bytes(), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	bin := os.Getenv("MAPGEN_TRACE")
	if bin == "" {
		var err error
		if bin, err = exec.LookPath("mapgen-trace"); err != nil {
			t.Log("mapgen-trace not installed: skipping its check (run make check)")
			return
		}
	}
	path := filepath.Join(t.TempDir(), roundID+".trace.json.gz")
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	gz.Write(doc)
	gz.Close()
	if err := os.WriteFile(path, buf.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(bin, "check", path).CombinedOutput()
	if err != nil {
		t.Fatalf("mapgen-trace check: %v\n%s", err, out)
	}
	t.Logf("mapgen-trace check: %s", bytes.TrimSpace(out))
}

func TestAssembleFullRound(t *testing.T) {
	tr, doc, raw := assembled(t, syntheticSpool(false))
	if tr.Humans != 1 || tr.Bots != 1 || tr.CutOff {
		t.Fatalf("humans %d bots %d cut off %v", tr.Humans, tr.Bots, tr.CutOff)
	}
	if doc["round_seconds"].(float64) != 3 || doc["stages"].(float64) != 2 {
		t.Fatalf("round_seconds %v stages %v", doc["round_seconds"], doc["stages"])
	}
	players := doc["players"].([]any)
	h := players[0].(map[string]any)["lives"].([]any)[0].(map[string]any)
	if n := len(h["samples"].([]any)); n != 96 {
		t.Fatalf("human samples %d, want 96", n)
	}
	bl := players[1].(map[string]any)["lives"].([]any)[0].(map[string]any)
	// 2.484375 s at 4 Hz: at most 10 samples fit; the spool had 12.
	if n := len(bl["samples"].([]any)); n != 10 || bl["died"] != true {
		t.Fatalf("bot samples %d died %v", n, bl["died"])
	}
	events := doc["events"].([]any)
	last := -1.0
	for _, e := range events {
		m := e.(map[string]any)
		if _, ok := m["k"]; ok {
			t.Fatal("event kept the spool's k")
		}
		if m["t"].(float64) < last {
			t.Fatal("events out of order")
		}
		last = m["t"].(float64)
	}
	if events[len(events)-1].(map[string]any)["type"] != "round_end" {
		t.Fatal("round_end not last")
	}
	mapgenCheck(t, raw)
}

func TestAssembleCutOffRound(t *testing.T) {
	tr, doc, raw := assembled(t, syntheticSpool(true))
	if !tr.CutOff {
		t.Fatal("not marked cut off")
	}
	if doc["round_seconds"].(float64) != 2.5 {
		t.Fatalf("round_seconds %v, want the last record's 2.5", doc["round_seconds"])
	}
	// stages from the highest stage seen (1).
	if doc["stages"].(float64) != 2 {
		t.Fatalf("stages %v", doc["stages"])
	}
	events := doc["events"].([]any)
	end := events[len(events)-1].(map[string]any)
	if end["type"] != "round_end" || end["reason"] != "other" {
		t.Fatalf("last event %v", end)
	}
	h := doc["players"].([]any)[0].(map[string]any)["lives"].([]any)[0].(map[string]any)
	if h["end"].(float64) != 2.5 || h["died"] != false {
		t.Fatalf("open life closed at %v died %v", h["end"], h["died"])
	}
	mapgenCheck(t, raw)
}

func TestAssembleMissingKitAndNoHumans(t *testing.T) {
	spool := strings.Join([]string{
		`{"k":"head","schema":"human-trace","version":2,"round":"` + roundID + `","session":"` + sessionID + `","map":"m","mode":"push","started_at":"2026-12-04T06:30:00Z","rate_hz":32,"bot_rate_hz":0,"settings":{"tickrate":64,"theater":{"name":"t","sha256":"` + strings.Repeat("0", 64) + `"},"cvars":{}}}`,
		`{"k":"player","id":"` + bot + `","bot":true,"team":3}`,
		`{"k":"life","id":"` + bot + `","start":0.1,"class":"template_x"}`,
		`{"k":"tail","round_seconds":1.0,"stages":1}`,
	}, "\n")
	tr, err := Assemble(strings.NewReader(spool))
	if err != ErrNoHumans || tr.Bots != 1 {
		t.Fatalf("err %v bots %d", err, tr.Bots)
	}
	if kit := string(tr.players[0].Lives[0].Kit); !strings.Contains(kit, `"class":"template_x"`) {
		t.Fatalf("default kit %s", kit)
	}
}

type fakeIndex struct {
	rowExists bool
	set       map[string]string
}

func (f *fakeIndex) SetUploaded(_ context.Context, round, key string, _ int64) (bool, error) {
	if !f.rowExists {
		return false, nil
	}
	f.set[round] = key
	return true, nil
}

func TestPassUploadsIndexesAndRetries(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, roundID+".jsonl"), []byte(syntheticSpool(false)), 0o644)
	os.WriteFile(filepath.Join(dir, "33333333333333333333333333333333.jsonl.part"), []byte("{}"), 0o644)
	os.WriteFile(filepath.Join(dir, "garbage.jsonl"), []byte("not json\n{}\n"), 0o644)
	puts := map[string][]byte{}
	idx := &fakeIndex{set: map[string]string{}}
	u := &uploader{cfg: config{spool: dir, stalePart: time.Hour, indexMaxAge: time.Hour}, index: idx,
		put: func(_ context.Context, key string, body io.Reader, size int64, sum, ct, ce string) error {
			if ct != "application/json" || ce != "gzip" {
				t.Errorf("content type %q encoding %q", ct, ce)
			}
			data, err := io.ReadAll(body)
			if err != nil {
				return err
			}
			if int64(len(data)) != size {
				t.Errorf("size %d, body %d bytes", size, len(data))
			}
			if got := sha256.Sum256(data); hex.EncodeToString(got[:]) != sum {
				t.Errorf("payload hash %s does not match the body", sum)
			}
			puts[key] = data
			return nil
		}}

	// The trace_rounds row is not there yet: uploaded, the index update kept for later.
	u.pass(context.Background())
	key := "v2/2026/12/04/" + roundID + ".trace.json.gz"
	if _, ok := puts[key]; !ok || len(puts) != 1 {
		t.Fatalf("puts %v", keysOf(puts))
	}
	zr, err := gzip.NewReader(bytes.NewReader(puts[key]))
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := io.ReadAll(zr); !bytes.Contains(body, []byte(`"schema":"human-trace"`)) {
		t.Fatal("uploaded body is not the trace")
	}
	if _, err := os.Stat(filepath.Join(dir, roundID+".indexed.json")); err != nil {
		t.Fatal("no pending index marker")
	}
	if _, err := os.Stat(filepath.Join(dir, "garbage.jsonl.bad")); err != nil {
		t.Fatal("unreadable spool not kept as .bad")
	}
	if _, err := os.Stat(filepath.Join(dir, "33333333333333333333333333333333.jsonl.part")); err != nil {
		t.Fatal("a fresh .part was touched")
	}

	// The row arrives: the next pass indexes without uploading again.
	idx.rowExists = true
	u.pass(context.Background())
	if idx.set[roundID] != key || len(puts) != 1 {
		t.Fatalf("index %v puts %d", idx.set, len(puts))
	}
	if _, err := os.Stat(filepath.Join(dir, roundID+".indexed.json")); !os.IsNotExist(err) {
		t.Fatal("marker kept after indexing")
	}

	// A .part nobody has written to for longer than stalePart is finished and uploaded.
	stale := filepath.Join(dir, "44444444444444444444444444444444.jsonl.part")
	spool := strings.ReplaceAll(syntheticSpool(true), roundID, "44444444444444444444444444444444")
	os.WriteFile(stale, []byte(spool), 0o644)
	old := time.Now().Add(-2 * time.Hour)
	os.Chtimes(stale, old, old)
	u.pass(context.Background())
	if _, ok := puts["v2/2026/12/04/44444444444444444444444444444444.trace.json.gz"]; !ok {
		t.Fatalf("stale round not uploaded: %v", keysOf(puts))
	}
}

func keysOf(m map[string][]byte) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	return out
}

func TestCredentialsFromDir(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "AWS_ACCESS_KEY_ID"), []byte("AKID\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "AWS_SECRET_ACCESS_KEY"), []byte("SECRET"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("AWS_ACCESS_KEY_ID", "")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "")
	t.Setenv("S3_CREDENTIALS_DIR", dir)
	t.Setenv("DATABASE_URL", "postgres://x")
	t.Setenv("S3_ENDPOINT", "https://s3.example")
	t.Setenv("S3_BUCKET", "b")
	c, err := loadConfig()
	if err != nil {
		t.Fatal(err)
	}
	if c.s3.AccessKey != "AKID" || c.s3.SecretKey != "SECRET" {
		t.Fatalf("keys = %q, %q", c.s3.AccessKey, c.s3.SecretKey)
	}
	t.Setenv("AWS_ACCESS_KEY_ID", "FROMENV")
	if c, _ = loadConfig(); c.s3.AccessKey != "FROMENV" {
		t.Fatalf("env should win, got %q", c.s3.AccessKey)
	}
}
