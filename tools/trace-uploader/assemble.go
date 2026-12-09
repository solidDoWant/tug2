package main

// Assembly: one gg2_trace spool file (JSON lines, see plugins/sourcemod/scripting/gg2_trace.sp) into
// one human-trace version 2 document (insurgency-mapgen docs/dev/human-trace.md).
//
// A round can be hundreds of MB, nearly all of it samples and mags. Assemble keeps only where each
// of those lines is in the spool; JSON reads them back from the spool as it writes the document, so
// memory stays small whatever the round's size.

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"sort"
	"strconv"
)

// A spool line's place: its offset and length, and for an s line how many samples it holds.
type span struct {
	off   int64
	n     int32
	count int32
}

// A spool line: "k" says what it is; the other fields depend on it.
type line struct {
	K string `json:"k"`

	// player, life, kit, s, mags, end
	ID string `json:"id"`

	// player
	Bot  bool `json:"bot"`
	Team int  `json:"team"`

	// life
	Start float64         `json:"start"`
	Class json.RawMessage `json:"class"`

	// kit
	Kit json.RawMessage `json:"kit"`

	// s
	D []json.RawMessage `json:"d"`

	// mags, end, e
	T *float64 `json:"t"`

	// mags
	M json.RawMessage `json:"m"`

	// end
	Died bool `json:"died"`

	// tail
	RoundSeconds *float64 `json:"round_seconds"`
	Stages       int      `json:"stages"`

	// e
	Type  string `json:"type"`
	Stage *int   `json:"stage"`
}

type life struct {
	Start float64
	End   float64
	Died  bool
	Kit   json.RawMessage

	samples  []span // the s lines, in order
	nSamples int    // the samples they hold
	keep     int    // how many of them the document gets (set by finish)
	mags     []span // the mags lines at or after Start; finish's cut at End is applied when written

	class json.RawMessage
	open  bool
}

type player struct {
	ID    string
	Bot   bool
	Team  int
	Lives []*life
}

type event struct {
	t   float64
	seq int
	raw map[string]json.RawMessage
}

// Trace is an assembled round.
type Trace struct {
	src          io.ReaderAt // the spool, read again by JSON
	head         map[string]json.RawMessage
	players      []*player
	byID         map[string]*player
	events       []event
	roundSeconds float64
	stages       int
	tail         bool
	sawRoundEnd  bool
	maxStage     int
	lastT        float64

	Round     string
	StartedAt string
	Humans    int
	Bots      int
	CutOff    bool // the spool had no tail: the round was closed at its last record
}

// ErrNoHumans: the round had no person in it (gg2_trace normally discards these itself).
var ErrNoHumans = errors.New("no person in the round")

// Assemble reads a spool and returns the round. A spool cut off without its tail (the server
// stopped mid-round) is closed at its last record with a round_end of reason other. The spool must
// stay readable, unchanged, until the round's JSON is written.
func Assemble(src io.ReaderAt) (*Trace, error) {
	tr := &Trace{src: src, byID: map[string]*player{}, maxStage: -1}
	br := bufio.NewReaderSize(io.NewSectionReader(src, 0, math.MaxInt64), 1<<20)
	var off int64
	for n := 1; ; n++ {
		raw, readErr := br.ReadBytes('\n')
		if readErr != nil && readErr != io.EOF {
			return nil, readErr
		}
		last := readErr == io.EOF
		at := span{off: off, n: int32(len(raw))}
		off += int64(len(raw))
		if raw = bytes.TrimSpace(raw); len(raw) > 0 {
			if err := tr.add(raw, at); err != nil {
				// A torn last line (the server stopped while writing it) is dropped.
				if !(last && tr.head != nil) {
					return nil, fmt.Errorf("line %d: %w", n, err)
				}
			}
		}
		if last {
			break
		}
	}
	if tr.head == nil {
		return nil, errors.New("no head line")
	}
	tr.finish()
	if tr.Humans == 0 {
		return tr, ErrNoHumans
	}
	return tr, nil
}

func (tr *Trace) see(t float64) {
	if t > tr.lastT {
		tr.lastT = t
	}
}

func (tr *Trace) add(raw []byte, at span) error {
	var l line
	if err := json.Unmarshal(raw, &l); err != nil {
		return err
	}
	if l.K != "head" && tr.head == nil {
		return fmt.Errorf("%q before the head line", l.K)
	}
	switch l.K {
	case "head":
		if tr.head != nil {
			return errors.New("a second head line")
		}
		if err := json.Unmarshal(raw, &tr.head); err != nil {
			return err
		}
		delete(tr.head, "k")
		if err := json.Unmarshal(tr.head["round"], &tr.Round); err != nil || len(tr.Round) != 32 {
			return errors.New("head: no round id")
		}
		if err := json.Unmarshal(tr.head["started_at"], &tr.StartedAt); err != nil {
			return errors.New("head: no started_at")
		}
	case "player":
		if _, ok := tr.byID[l.ID]; ok {
			return fmt.Errorf("player %s declared twice", l.ID)
		}
		p := &player{ID: l.ID, Bot: l.Bot, Team: l.Team, Lives: []*life{}}
		tr.players = append(tr.players, p)
		tr.byID[l.ID] = p
	case "life":
		p, err := tr.player(l.ID)
		if err != nil {
			return err
		}
		if cur := current(p); cur != nil {
			// A life with no end line: it ended where the next began.
			cur.End, cur.open = math.Max(l.Start, cur.Start), false
		}
		p.Lives = append(p.Lives, &life{Start: l.Start, End: l.Start, class: l.Class, open: true})
		tr.see(l.Start)
	case "kit":
		if cur, err := tr.life(l.ID); err == nil {
			cur.Kit = l.Kit
		}
	case "s":
		if cur, err := tr.life(l.ID); err == nil && len(l.D) > 0 {
			at.count = int32(len(l.D))
			cur.samples = append(cur.samples, at)
			cur.nSamples += len(l.D)
		}
	case "mags":
		if l.T == nil {
			return errors.New("mags without t")
		}
		if cur, err := tr.life(l.ID); err == nil && *l.T >= cur.Start {
			cur.mags = append(cur.mags, at)
			tr.see(*l.T)
		}
	case "end":
		if l.T == nil {
			return errors.New("end without t")
		}
		if cur, err := tr.life(l.ID); err == nil {
			cur.End, cur.Died, cur.open = math.Max(*l.T, cur.Start), l.Died, false
			tr.see(*l.T)
		}
	case "e":
		if l.T == nil || l.Type == "" {
			return errors.New("event without t or type")
		}
		var m map[string]json.RawMessage
		if err := json.Unmarshal(raw, &m); err != nil {
			return err
		}
		delete(m, "k")
		tr.events = append(tr.events, event{t: *l.T, seq: len(tr.events), raw: m})
		if l.Type == "round_end" {
			tr.sawRoundEnd = true
		}
		if l.Stage != nil && *l.Stage > tr.maxStage {
			tr.maxStage = *l.Stage
		}
		tr.see(*l.T)
	case "tail":
		if l.RoundSeconds == nil {
			return errors.New("tail without round_seconds")
		}
		tr.roundSeconds, tr.stages, tr.tail = *l.RoundSeconds, l.Stages, true
	default:
		return fmt.Errorf("unknown line kind %q", l.K)
	}
	return nil
}

func (tr *Trace) player(id string) (*player, error) {
	p, ok := tr.byID[id]
	if !ok {
		return nil, fmt.Errorf("undeclared player %s", id)
	}
	return p, nil
}

func current(p *player) *life {
	if n := len(p.Lives); n > 0 && p.Lives[n-1].open {
		return p.Lives[n-1]
	}
	return nil
}

// The player's open life: lines for a player with none are dropped (they cannot belong anywhere).
func (tr *Trace) life(id string) (*life, error) {
	p, err := tr.player(id)
	if err != nil {
		return nil, err
	}
	if cur := current(p); cur != nil {
		return cur, nil
	}
	return nil, fmt.Errorf("player %s has no open life", id)
}

func num(f float64) json.RawMessage {
	return json.RawMessage(strconv.FormatFloat(f, 'f', -1, 64))
}

func (tr *Trace) rate(bot bool) float64 {
	key := "rate_hz"
	if bot {
		key = "bot_rate_hz"
	}
	var r float64
	_ = json.Unmarshal(tr.head[key], &r)
	return r
}

// finish closes what the spool left open and makes the round meet the format's rules: everything
// within round_seconds, samples within their life, events in time order.
func (tr *Trace) finish() {
	if !tr.tail {
		tr.CutOff = true
		tr.roundSeconds = tr.lastT
		tr.stages = tr.maxStage + 1
	}
	if tr.stages < 1 {
		tr.stages = 1
	}
	if tr.stages > 64 {
		tr.stages = 64
	}
	end := tr.roundSeconds
	for _, p := range tr.players {
		if p.Bot {
			tr.Bots++
		} else {
			tr.Humans++
		}
		rate := tr.rate(p.Bot)
		lives := p.Lives[:0]
		for _, l := range p.Lives {
			if l.open {
				l.End, l.open = end, false
			}
			if l.Start > end {
				continue
			}
			l.End = math.Min(math.Max(l.End, l.Start), end)
			if l.Kit == nil {
				// Died before the game handed out the loadout: the class is all there is.
				l.Kit = json.RawMessage(fmt.Sprintf(`{"class":%s,"primary":"","primary_attachments":[],"secondary":"","explosives":{},"armor":""}`, l.class))
			}
			l.keep = l.nSamples
			if rate <= 0 {
				l.keep = 0
			} else if max := int(math.Floor((l.End-l.Start)*rate+1e-6)) + 1; l.keep > max {
				l.keep = max
			}
			lives = append(lives, l)
		}
		p.Lives = lives
	}
	if !tr.sawRoundEnd {
		tr.events = append(tr.events, event{t: end, seq: len(tr.events), raw: map[string]json.RawMessage{
			"t": num(end), "type": json.RawMessage(`"round_end"`), "reason": json.RawMessage(`"other"`)}})
	}
	for i := range tr.events {
		if tr.events[i].t > end {
			tr.events[i].t = end
			tr.events[i].raw["t"] = num(end)
		}
	}
	sort.SliceStable(tr.events, func(a, b int) bool { return tr.events[a].t < tr.events[b].t })
}

// JSON writes the document, reading the samples and mags back from the spool. The bytes are those
// encoding/json writes for the document as a map (keys sorted) with HTML escaping off.
func (tr *Trace) JSON(w io.Writer) error {
	j := newJSONWriter(w)
	computed := map[string]bool{"round_seconds": true, "stages": true, "players": true, "events": true}
	keys := []string{"round_seconds", "stages", "players", "events"}
	for k := range tr.head {
		if !computed[k] {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	j.raw("{")
	for i, k := range keys {
		if i > 0 {
			j.raw(",")
		}
		j.value(k)
		j.raw(":")
		switch k {
		case "round_seconds":
			j.value(num(tr.roundSeconds))
		case "stages":
			j.value(tr.stages)
		case "players":
			tr.writePlayers(j)
		case "events":
			events := make([]map[string]json.RawMessage, len(tr.events))
			for i, e := range tr.events {
				events[i] = e.raw
			}
			j.value(events)
		default:
			j.value(tr.head[k])
		}
	}
	j.raw("}\n")
	return j.flush()
}

func (tr *Trace) writePlayers(j *jsonWriter) {
	j.raw("[")
	for i, p := range tr.players {
		if i > 0 {
			j.raw(",")
		}
		j.raw(`{"id":`)
		j.value(p.ID)
		j.raw(`,"bot":`)
		j.value(p.Bot)
		j.raw(`,"team":`)
		j.value(p.Team)
		j.raw(`,"lives":[`)
		for i, l := range p.Lives {
			if i > 0 {
				j.raw(",")
			}
			tr.writeLife(j, l)
		}
		j.raw("]}")
	}
	j.raw("]")
}

func (tr *Trace) writeLife(j *jsonWriter, l *life) {
	j.raw(`{"start":`)
	j.value(l.Start)
	j.raw(`,"end":`)
	j.value(l.End)
	j.raw(`,"died":`)
	j.value(l.Died)
	j.raw(`,"kit":`)
	j.value(l.Kit)

	j.raw(`,"samples":[`)
	left, first := l.keep, true
	for _, at := range l.samples {
		if left == 0 || j.err != nil {
			break
		}
		var s struct {
			D []json.RawMessage `json:"d"`
		}
		if err := json.Unmarshal(tr.line(j, at), &s); err != nil {
			j.fail(fmt.Errorf("spool at %d: %w", at.off, err))
			break
		}
		for _, d := range s.D {
			if left == 0 {
				break
			}
			if !first {
				j.raw(",")
			}
			first = false
			j.compact(d)
			left--
		}
	}

	j.raw(`],"mags":[`)
	first = true
	for _, at := range l.mags {
		if j.err != nil {
			break
		}
		var m line
		if err := json.Unmarshal(tr.line(j, at), &m); err != nil || m.T == nil {
			j.fail(fmt.Errorf("spool at %d: bad mags line: %v", at.off, err))
			break
		}
		if *m.T > l.End {
			continue
		}
		if !first {
			j.raw(",")
		}
		first = false
		mags := m.M
		if len(mags) == 0 || string(mags) == "null" {
			mags = json.RawMessage("[]")
		}
		j.raw("[")
		j.compact(num(*m.T))
		j.raw(",")
		j.compact(mags)
		j.raw("]")
	}
	j.raw("]}")
}

// line reads a spool line back.
func (tr *Trace) line(j *jsonWriter, at span) []byte {
	if cap(j.line) < int(at.n) {
		j.line = make([]byte, at.n)
	}
	b := j.line[:at.n]
	if n, err := tr.src.ReadAt(b, at.off); n != len(b) {
		if err == nil {
			err = io.ErrUnexpectedEOF
		}
		j.fail(fmt.Errorf("reading the spool at %d: %w", at.off, err))
		return nil
	}
	return bytes.TrimSpace(b)
}

// jsonWriter writes JSON pieces in order and keeps the first error.
type jsonWriter struct {
	w       *bufio.Writer
	scratch bytes.Buffer
	enc     *json.Encoder
	line    []byte
	err     error
}

func newJSONWriter(w io.Writer) *jsonWriter {
	j := &jsonWriter{w: bufio.NewWriterSize(w, 1<<16)}
	j.enc = json.NewEncoder(&j.scratch)
	j.enc.SetEscapeHTML(false)
	return j
}

func (j *jsonWriter) fail(err error) {
	if j.err == nil {
		j.err = err
	}
}

func (j *jsonWriter) raw(s string) {
	if j.err == nil {
		_, j.err = j.w.WriteString(s)
	}
}

// value writes v as encoding/json does, HTML escaping off.
func (j *jsonWriter) value(v any) {
	if j.err != nil {
		return
	}
	j.scratch.Reset()
	if err := j.enc.Encode(v); err != nil {
		j.err = err
		return
	}
	b := j.scratch.Bytes()
	_, j.err = j.w.Write(b[:len(b)-1]) // Encode's newline
}

// compact writes a raw JSON value as encoding/json writes a json.RawMessage.
func (j *jsonWriter) compact(raw []byte) {
	if j.err != nil {
		return
	}
	j.scratch.Reset()
	if err := json.Compact(&j.scratch, raw); err != nil {
		j.err = err
		return
	}
	_, j.err = j.w.Write(j.scratch.Bytes())
}

func (j *jsonWriter) flush() error {
	if j.err != nil {
		return j.err
	}
	return j.w.Flush()
}
