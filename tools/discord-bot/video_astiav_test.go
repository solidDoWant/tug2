//go:build astiav

package main

import (
	"bytes"
	"context"
	"os"
	"strings"
	"testing"
	"time"
)

// TestEncodePlayback encodes a whole round with FFmpeg: the MP4 must have its
// index first (moov before mdat) and fit Discord's limit. Set
// PLAYBACK_TEST_OUT to a file name to keep the video.
func TestEncodePlayback(t *testing.T) {
	d := playbackTestData()
	p, err := planPlayback(d, 0, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Log("resident before:", vmStatus("VmRSS:"))
	start := time.Now()
	out, err := renderPlayback(context.Background(), d, p, encodeMP4)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("%d frames, %d bytes, %s", p.frames, len(out), time.Since(start).Round(time.Millisecond))
	if string(out[4:8]) != "ftyp" {
		t.Fatalf("starts with %q", out[4:8])
	}
	moov, mdat := bytes.Index(out, []byte("moov")), bytes.Index(out, []byte("mdat"))
	if moov < 0 || mdat < 0 || moov > mdat {
		t.Errorf("moov at %d, mdat at %d: not fast-started", moov, mdat)
	}
	if len(out) > playbackMaxBytes {
		t.Errorf("%d bytes, over the limit", len(out))
	}
	// Peak memory, FFmpeg's included (the bot's pod has a limit).
	t.Log("peak resident:", vmStatus("VmHWM:"))
	if name := os.Getenv("PLAYBACK_TEST_OUT"); name != "" {
		if err := os.WriteFile(name, out, 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func vmStatus(key string) string {
	status, _ := os.ReadFile("/proc/self/status")
	for _, line := range strings.Split(string(status), "\n") {
		if strings.HasPrefix(line, key) {
			return strings.TrimSpace(strings.TrimPrefix(line, key))
		}
	}
	return "?"
}
