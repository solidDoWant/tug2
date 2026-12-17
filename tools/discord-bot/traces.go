package main

import (
	"bufio"
	"compress/gzip"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Movement for map_playback (issue #151) comes from gg2_trace's per-round
// traces (plugins/sourcemod/scripting/gg2_trace.md): every person's position
// 32 times a second and every bot's 4 times, in the private trace bucket. A
// trace has no names or SteamIDs, so movement is drawn as anonymous dots.

// traceBucket reads trace objects with a SigV4-signed GET, path-style, as the
// trace uploader writes them. One request type doesn't justify an SDK.
type traceBucket struct {
	Endpoint  string // scheme://host[:port]
	Bucket    string
	Region    string
	AccessKey string
	SecretKey string
	Client    *http.Client
	now       func() time.Time
}

// maxTraceBytes refuses a trace bigger than this compressed (the largest so
// far is about 7 MB).
const maxTraceBytes = 64 << 20

// emptySHA256 is the SHA-256 of an empty payload, which a GET signs.
const emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

// Open starts reading an object; the caller closes it.
func (b *traceBucket) Open(ctx context.Context, key string) (io.ReadCloser, error) {
	u, err := url.Parse(strings.TrimRight(b.Endpoint, "/"))
	if err != nil {
		return nil, err
	}
	u.Path = "/" + b.Bucket + "/" + key
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return nil, err
	}
	// The uploader stores traces with Content-Encoding: gzip. Asking for the
	// bytes as stored stops Go's transport unzipping them on the way, which
	// it would do only when it chose the Accept-Encoding itself.
	req.Header.Set("Accept-Encoding", "identity")
	b.sign(req, emptySHA256)
	client := b.Client
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		resp.Body.Close()
		return nil, fmt.Errorf("GET %s: %s: %s", key, resp.Status, strings.TrimSpace(string(msg)))
	}
	return resp.Body, nil
}

func hmacSHA256(key []byte, data string) []byte {
	h := hmac.New(sha256.New, key)
	h.Write([]byte(data))
	return h.Sum(nil)
}

// uriEncode is SigV4's encoding: everything but unreserved characters, with
// '/' kept in paths.
func uriEncode(s string, path bool) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if ('A' <= c && c <= 'Z') || ('a' <= c && c <= 'z') || ('0' <= c && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~' || (path && c == '/') {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

// sign adds the SigV4 headers for a request whose payload hash is given (the
// trace uploader's signer, tools/trace-uploader/s3.go).
func (b *traceBucket) sign(req *http.Request, payloadHash string) {
	now := time.Now
	if b.now != nil {
		now = b.now
	}
	t := now().UTC()
	amzDate := t.Format("20060102T150405Z")
	day := t.Format("20060102")
	req.Header.Set("X-Amz-Date", amzDate)
	req.Header.Set("X-Amz-Content-Sha256", payloadHash)

	headers := map[string]string{"host": req.URL.Host}
	for name, values := range req.Header {
		headers[strings.ToLower(name)] = strings.TrimSpace(strings.Join(values, ","))
	}
	names := make([]string, 0, len(headers))
	for name := range headers {
		names = append(names, name)
	}
	sort.Strings(names)
	var canonHeaders strings.Builder
	for _, name := range names {
		canonHeaders.WriteString(name + ":" + headers[name] + "\n")
	}
	signed := strings.Join(names, ";")

	query := req.URL.Query()
	keys := make([]string, 0, len(query))
	for k := range query {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var canonQuery []string
	for _, k := range keys {
		vs := query[k]
		sort.Strings(vs)
		for _, v := range vs {
			canonQuery = append(canonQuery, uriEncode(k, false)+"="+uriEncode(v, false))
		}
	}

	canonical := strings.Join([]string{req.Method, uriEncode(req.URL.Path, true), strings.Join(canonQuery, "&"),
		canonHeaders.String(), signed, payloadHash}, "\n")
	scope := day + "/" + b.Region + "/s3/aws4_request"
	hash := sha256.Sum256([]byte(canonical))
	toSign := "AWS4-HMAC-SHA256\n" + amzDate + "\n" + scope + "\n" + hex.EncodeToString(hash[:])
	key := hmacSHA256(hmacSHA256(hmacSHA256(hmacSHA256([]byte("AWS4"+b.SecretKey), day), b.Region), "s3"), "aws4_request")
	sig := hex.EncodeToString(hmacSHA256(key, toSign))
	req.Header.Set("Authorization", fmt.Sprintf("AWS4-HMAC-SHA256 Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		b.AccessKey, scope, signed, sig))
}

// traceRound is what playback keeps of one round's trace: where everyone
// was, and the kills, to line the trace's clock up with the database's.
type traceRound struct {
	StartedAt time.Time // the trace's started_at: its time zero, to the second
	Tracks    []traceTrack
	Kills     []traceKill
}

// traceTrack is one person's or bot's lives.
type traceTrack struct {
	ID    string
	Bot   bool
	Team  int
	Lives []traceLife
}

// traceLife is one life's positions: XY holds x, y pairs, one per Step
// seconds from Start (trace time).
type traceLife struct {
	Start, Step float64
	XY          []float32
}

type traceKill struct {
	T      float64
	Victim string
}

// end is the trace time of the life's last sample.
func (l *traceLife) end() float64 { return l.Start + float64(len(l.XY)/2-1)*l.Step }

// at is the position at trace time t, between samples, or false outside the
// life.
func (l *traceLife) at(t float64) (float32, float32, bool) {
	n := len(l.XY) / 2
	if n == 0 || t < l.Start || t > l.end() {
		return 0, 0, false
	}
	f := (t - l.Start) / l.Step
	i := int(f)
	if i >= n-1 {
		return l.XY[2*n-2], l.XY[2*n-1], true
	}
	w := float32(f - float64(i))
	x := l.XY[2*i] + (l.XY[2*i+2]-l.XY[2*i])*w
	y := l.XY[2*i+1] + (l.XY[2*i+3]-l.XY[2*i+1])*w
	return x, y, true
}

// readTrace reads a gzipped human-trace v2 document as a stream, keeping only
// positions and kills: a round's JSON can be tens of MB, nearly all samples.
// A trace that is already unzipped (no gzip header) is read as it is.
func readTrace(r io.Reader) (*traceRound, error) {
	br := bufio.NewReader(r)
	var src io.Reader = br
	if magic, _ := br.Peek(2); len(magic) == 2 && magic[0] == 0x1f && magic[1] == 0x8b {
		zr, err := gzip.NewReader(br)
		if err != nil {
			return nil, fmt.Errorf("trace: %w", err)
		}
		defer zr.Close()
		src = zr
	}
	dec := json.NewDecoder(src)
	if err := expectDelim(dec, '{'); err != nil {
		return nil, err
	}
	tr := &traceRound{}
	var rate, botRate int
	type rawPlayer struct {
		ID    string
		Bot   bool
		Team  int
		Lives []struct {
			Start   float64
			Samples sampleXY
		}
	}
	var players []rawPlayer
	for dec.More() {
		tok, err := dec.Token()
		if err != nil {
			return nil, fmt.Errorf("trace: %w", err)
		}
		key, _ := tok.(string)
		switch key {
		case "started_at":
			err = dec.Decode(&tr.StartedAt)
		case "rate_hz":
			err = dec.Decode(&rate)
		case "bot_rate_hz":
			err = dec.Decode(&botRate)
		case "players":
			if err = expectDelim(dec, '['); err != nil {
				return nil, err
			}
			for dec.More() {
				var p rawPlayer
				if err := dec.Decode(&p); err != nil {
					return nil, fmt.Errorf("trace player: %w", err)
				}
				players = append(players, p)
			}
			_, err = dec.Token()
		case "events":
			if err = expectDelim(dec, '['); err != nil {
				return nil, err
			}
			for dec.More() {
				var e struct {
					T      float64
					Type   string
					Victim string
				}
				if err := dec.Decode(&e); err != nil {
					return nil, fmt.Errorf("trace event: %w", err)
				}
				if e.Type == "kill" && e.Victim != "" {
					tr.Kills = append(tr.Kills, traceKill{e.T, e.Victim})
				}
			}
			_, err = dec.Token()
		default:
			var skip json.RawMessage
			err = dec.Decode(&skip)
		}
		if err != nil {
			return nil, fmt.Errorf("trace %s: %w", key, err)
		}
	}
	if rate <= 0 || tr.StartedAt.IsZero() {
		return nil, errors.New("trace: no rate_hz or started_at")
	}
	for _, p := range players {
		t := traceTrack{ID: p.ID, Bot: p.Bot, Team: p.Team}
		step := 1 / float64(rate)
		if p.Bot {
			if botRate <= 0 {
				continue
			}
			step = 1 / float64(botRate)
		}
		for _, l := range p.Lives {
			if len(l.Samples) >= 2 {
				t.Lives = append(t.Lives, traceLife{Start: l.Start, Step: step, XY: l.Samples})
			}
		}
		tr.Tracks = append(tr.Tracks, t)
	}
	return tr, nil
}

func expectDelim(dec *json.Decoder, want json.Delim) error {
	tok, err := dec.Token()
	if err != nil {
		return fmt.Errorf("trace: %w", err)
	}
	if d, ok := tok.(json.Delim); !ok || d != want {
		return fmt.Errorf("trace: want %q, got %v", want, tok)
	}
	return nil
}

// sampleXY is a life's samples, keeping only each one's x and y: a sample is
// an array starting [x, y, z, ...], with strings and numbers after.
type sampleXY []float32

func (s *sampleXY) UnmarshalJSON(b []byte) error {
	out := (*s)[:0]
	i := skipSpace(b, 0)
	if i >= len(b) || b[i] != '[' {
		return errors.New("samples: not an array")
	}
	i++
	for {
		i = skipSpace(b, i)
		if i >= len(b) {
			return errors.New("samples: truncated")
		}
		if b[i] == ']' {
			break
		}
		if b[i] == ',' {
			i++
			continue
		}
		if b[i] != '[' {
			return errors.New("samples: a sample is not an array")
		}
		// x and y: the first two elements.
		var xy [2]float32
		j := i + 1
		for k := range 2 {
			j = skipSpace(b, j)
			end := j
			for end < len(b) && b[end] != ',' && b[end] != ']' && b[end] != ' ' {
				end++
			}
			v, err := strconv.ParseFloat(string(b[j:end]), 32)
			if err != nil {
				return fmt.Errorf("samples: position: %w", err)
			}
			xy[k] = float32(v)
			j = skipSpace(b, end)
			if k == 0 {
				if j >= len(b) || b[j] != ',' {
					return errors.New("samples: a sample has no y")
				}
				j++
			}
		}
		out = append(out, xy[0], xy[1])
		// The rest of the sample, minding strings and nested arrays.
		inStr, depth := false, 0
	rest:
		for ; j < len(b); j++ {
			c := b[j]
			if inStr {
				if c == '\\' {
					j++
				} else if c == '"' {
					inStr = false
				}
				continue
			}
			switch c {
			case '"':
				inStr = true
			case '[':
				depth++
			case ']':
				if depth == 0 {
					break rest
				}
				depth--
			}
		}
		if j >= len(b) {
			return errors.New("samples: truncated sample")
		}
		i = j + 1
	}
	*s = out
	return nil
}

func skipSpace(b []byte, i int) int {
	for i < len(b) && (b[i] == ' ' || b[i] == '\n' || b[i] == '\t' || b[i] == '\r') {
		i++
	}
	return i
}

// alignTrace finds the trace's clock offset: trace time + offset = Unix
// seconds on the database's clock. started_at is only to the second, so it
// matches the trace's kills (where each victim's life ended) to the
// database's kills within 5 s and 1.5 m, and takes the median difference.
// matched is how many kills matched (none: started_at was used), and spread
// how far apart the middle half of their differences were, in seconds.
func alignTrace(tr *traceRound, events []*heatEvent) (offset float64, matched int, spread float64) {
	base := float64(tr.StartedAt.Unix())
	lives := map[string][]traceLife{}
	for _, t := range tr.Tracks {
		lives[t.ID] = t.Lives
	}
	var diffs []float64
	for _, k := range tr.Kills {
		var x, y float32
		found := false
		for _, l := range lives[k.Victim] {
			if k.T >= l.Start-0.5 && k.T <= l.end()+0.5 {
				n := len(l.XY) / 2
				x, y, found = l.XY[2*n-2], l.XY[2*n-1], true
				if px, py, ok := l.at(k.T); ok {
					x, y = px, py
				}
				break
			}
		}
		if !found {
			continue
		}
		best, bestD := 0.0, math.Inf(1)
		for _, e := range events {
			if e.Kind == evExplosion || e.Kind == evPlayerHit {
				continue
			}
			dt := e.At - (base + k.T)
			if math.Abs(dt) > 5 {
				continue
			}
			if d := math.Hypot(float64(e.VX-x), float64(e.VY-y)); d < 60 && d < bestD {
				best, bestD = dt, d
			}
		}
		if !math.IsInf(bestD, 1) {
			diffs = append(diffs, best)
		}
	}
	if len(diffs) == 0 {
		return base, 0, 0
	}
	sort.Float64s(diffs)
	n := len(diffs)
	return base + diffs[n/2], n, diffs[n*3/4] - diffs[n/4]
}

// playbackMovement is the movement drawn in a video: each round's trace and
// its offset to the database's clock.
type playbackMovement struct {
	rounds  []*traceRound
	offsets []float64
	exact   int // rounds lined up by their kills
}

// loadMovement reads the traces of d's rounds and lines each up with the
// database. A round whose trace can't be read is left out (and logged).
func loadMovement(ctx context.Context, b *traceBucket, d *heatData, events []*heatEvent) (*playbackMovement, error) {
	m := &playbackMovement{}
	ids := make([]int64, 0, len(d.Traces))
	for id := range d.Traces {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	var errs []error
	for _, id := range ids {
		o := d.Traces[id]
		if o.Bytes > maxTraceBytes {
			errs = append(errs, fmt.Errorf("round %d: trace is %d MB", id, o.Bytes>>20))
			continue
		}
		body, err := b.Open(ctx, o.Key)
		if err != nil {
			errs = append(errs, fmt.Errorf("round %d: %w", id, err))
			continue
		}
		tr, err := readTrace(io.LimitReader(body, maxTraceBytes))
		body.Close()
		if err != nil {
			errs = append(errs, fmt.Errorf("round %d: %w", id, err))
			continue
		}
		off, matched, spread := alignTrace(tr, events)
		if matched > 0 {
			m.exact++
		}
		logger(ctx).Debug("playback: trace lined up", "round", id, "kills", len(tr.Kills), "matched", matched,
			"offset_from_started_at", off-float64(tr.StartedAt.Unix()), "spread", spread)
		m.rounds = append(m.rounds, tr)
		m.offsets = append(m.offsets, off)
	}
	if len(m.rounds) == 0 && len(errs) > 0 {
		return nil, errors.Join(errs...)
	}
	if len(errs) > 0 {
		logger(ctx).Warn("playback: traces left out", "err", errors.Join(errs...))
	}
	return m, nil
}

// positions calls fn with everyone alive at Unix time t.
func (m *playbackMovement) positions(t float64, fn func(x, y float32, bot bool)) {
	if m == nil {
		return
	}
	for i, tr := range m.rounds {
		tt := t - m.offsets[i]
		for _, track := range tr.Tracks {
			for li := range track.Lives {
				if x, y, ok := track.Lives[li].at(tt); ok {
					fn(x, y, track.Bot)
					break
				}
			}
		}
	}
}

// span is the Unix time range the traces cover.
func (m *playbackMovement) span() (float64, float64, bool) {
	lo, hi, any := math.Inf(1), math.Inf(-1), false
	if m == nil {
		return lo, hi, false
	}
	for i, tr := range m.rounds {
		for _, track := range tr.Tracks {
			for li := range track.Lives {
				l := &track.Lives[li]
				lo = math.Min(lo, l.Start+m.offsets[i])
				hi = math.Max(hi, l.end()+m.offsets[i])
				any = true
			}
		}
	}
	return lo, hi, any
}
