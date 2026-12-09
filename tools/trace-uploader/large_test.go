package main

import (
	"bufio"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// writeLargeSpool writes a round of about mb MB shaped like the test server's biggest (79% samples,
// 21% mags lines, 20 players), and returns how many samples it holds.
func writeLargeSpool(t *testing.T, path string, mb int) int {
	t.Helper()
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	w := bufio.NewWriterSize(f, 1<<20)
	fmt.Fprintf(w, `{"k":"head","schema":"human-trace","version":2,"round":"%s","session":"%s","map":"ministry_coop","mode":"checkpoint","started_at":"2026-12-04T06:30:00Z","rate_hz":32,"bot_rate_hz":32,"settings":{"tickrate":64,"theater":{"name":"tug2","sha256":"%s"},"cvars":{}}}`+"\n",
		roundID, sessionID, strings.Repeat("ab", 32))
	const players = 20
	ids := make([]string, players)
	for i := range ids {
		ids[i] = fmt.Sprintf("%032x", i+1)
		fmt.Fprintf(w, `{"k":"player","id":"%s","bot":%v,"team":%d}`+"\n", ids[i], i%2 == 1, 2+i%2)
		fmt.Fprintf(w, `{"k":"life","id":"%s","start":0.0,"class":"template_rifleman_security"}`+"\n", ids[i])
	}
	var row strings.Builder
	for i := 0; i < 32; i++ {
		if i > 0 {
			row.WriteByte(',')
		}
		row.WriteString(`[-3774.0,2738.0,133.0,99.4,8.7,0.0,0.0,0.0,0,0,0,0,"weapon_mk18",45,100]`)
	}
	samples, tick := 0, 0
	for written := 0; written < mb<<20; tick++ {
		tm := strconv.FormatFloat(float64(tick), 'f', 6, 64) // each s line is 1 s at 32 Hz
		for _, id := range ids {
			n, _ := fmt.Fprintf(w, `{"k":"s","id":"%s","d":[%s]}`+"\n", id, row.String())
			written += n
			samples += 32
			for m := 0; m < 3; m++ {
				n, _ = fmt.Fprintf(w, `{"k":"mags","id":"%s","t":%s,"m":[30,30,30,30,30,30]}`+"\n", id, tm)
				written += n
			}
		}
	}
	end := strconv.FormatFloat(float64(tick), 'f', 6, 64)
	fmt.Fprintf(w, `{"k":"e","t":%s,"type":"round_end","reason":"capture"}`+"\n", end)
	fmt.Fprintf(w, `{"k":"tail","round_seconds":%s,"stages":1}`+"\n", end)
	if err := w.Flush(); err != nil {
		t.Fatal(err)
	}
	return samples
}

// A round of hundreds of MB is uploaded with little memory: the spool is not held in memory, nor the
// document, nor the gzipped body (the container's limit is 256 MiB; the test server's 470 MB round
// OOM-killed the in-memory version). TRACE_LARGE_MB sets the round's size (default 150).
func TestLargeRoundUploadsInLittleMemory(t *testing.T) {
	if testing.Short() {
		t.Skip("writes and uploads a large round")
	}
	mb := 150
	if v, err := strconv.Atoi(os.Getenv("TRACE_LARGE_MB")); err == nil && v > 0 {
		mb = v
	}
	dir := t.TempDir()
	spool := filepath.Join(dir, roundID+".jsonl")
	samples := writeLargeSpool(t, spool, mb)

	var got struct {
		sync.Mutex
		bytes, decoded int64
		sumOK          bool
		key            string
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := sha256.New()
		pr, pw := io.Pipe()
		done := make(chan int64)
		go func() {
			zr, err := gzip.NewReader(pr)
			if err != nil {
				io.Copy(io.Discard, pr)
				done <- -1
				return
			}
			n, _ := io.Copy(io.Discard, zr)
			io.Copy(io.Discard, pr)
			done <- n
		}()
		n, _ := io.Copy(io.MultiWriter(h, pw), r.Body)
		pw.Close()
		got.Lock()
		got.bytes, got.decoded = n, <-done
		got.sumOK = hex.EncodeToString(h.Sum(nil)) == r.Header.Get("X-Amz-Content-Sha256") && n == r.ContentLength
		got.key = r.URL.Path
		got.Unlock()
	}))
	defer srv.Close()
	s3 := &S3{Endpoint: srv.URL, Bucket: "b", Region: "us-east-1", AccessKey: "a", SecretKey: "s", Client: srv.Client()}
	idx := &fakeIndex{rowExists: true, set: map[string]string{}}
	u := &uploader{cfg: config{spool: dir, stalePart: time.Hour, indexMaxAge: time.Hour}, index: idx, put: s3.Put}

	runtime.GC()
	var base runtime.MemStats
	runtime.ReadMemStats(&base)
	var peak atomic.Uint64
	stop := make(chan struct{})
	sampled := make(chan struct{})
	go func() {
		defer close(sampled)
		var m runtime.MemStats
		for {
			runtime.ReadMemStats(&m)
			if m.HeapInuse > peak.Load() {
				peak.Store(m.HeapInuse)
			}
			select {
			case <-stop:
				return
			case <-time.After(20 * time.Millisecond):
			}
		}
	}()
	start := time.Now()
	u.pass(context.Background())
	close(stop)
	<-sampled

	got.Lock()
	defer got.Unlock()
	if got.key != "/b/v2/2026/12/04/"+roundID+".trace.json.gz" || !got.sumOK || got.decoded <= 0 {
		t.Fatalf("upload: key %q, hash and length match %v, gunzipped %d bytes", got.key, got.sumOK, got.decoded)
	}
	if idx.set[roundID] == "" {
		t.Fatal("not indexed")
	}
	if _, err := os.Stat(spool); !os.IsNotExist(err) {
		t.Fatal("spool kept after upload")
	}
	if left, _ := filepath.Glob(filepath.Join(dir, ".upload-*.tmp")); len(left) > 0 {
		t.Fatalf("temporary files left: %v", left)
	}
	grew := int64(peak.Load()) - int64(base.HeapInuse)
	t.Logf("%d MB spool, %d samples: %.1f MB gzipped, %.1f MB document, heap grew %.1f MB, %s",
		mb, samples, float64(got.bytes)/(1<<20), float64(got.decoded)/(1<<20), float64(grew)/(1<<20), time.Since(start).Round(time.Second))
	// The offsets of the mags lines are most of what is kept: 16 bytes each.
	if got.decoded < int64(mb)<<20*7/10 {
		t.Fatalf("document %d MB from a %d MB round: samples were cut", got.decoded>>20, mb)
	}
	if limit := int64(64 << 20); grew > limit {
		t.Fatalf("heap grew %d MB uploading a %d MB round; want under %d MB", grew>>20, mb, limit>>20)
	}
}
