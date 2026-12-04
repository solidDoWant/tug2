package main

// Assembly: one gg2_trace spool file (JSON lines, see plugins/sourcemod/scripting/gg2_trace.sp) into
// one human-trace version 2 document (insurgency-mapgen docs/dev/human-trace.md).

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
	Start   float64              `json:"start"`
	End     float64              `json:"end"`
	Died    bool                 `json:"died"`
	Kit     json.RawMessage      `json:"kit"`
	Samples []json.RawMessage    `json:"samples"`
	Mags    [][2]json.RawMessage `json:"mags"`

	class json.RawMessage
	open  bool
	magT  []float64
}

type player struct {
	ID    string  `json:"id"`
	Bot   bool    `json:"bot"`
	Team  int     `json:"team"`
	Lives []*life `json:"lives"`
}

type event struct {
	t   float64
	seq int
	raw map[string]json.RawMessage
}

// Trace is an assembled round.
type Trace struct {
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
// stopped mid-round) is closed at its last record with a round_end of reason other.
func Assemble(r io.Reader) (*Trace, error) {
	tr := &Trace{byID: map[string]*player{}, maxStage: -1}
	br := bufio.NewReaderSize(r, 1<<20)
	for n := 1; ; n++ {
		raw, readErr := br.ReadBytes('\n')
		if readErr != nil && readErr != io.EOF {
			return nil, readErr
		}
		last := readErr == io.EOF
		if raw = bytes.TrimSpace(raw); len(raw) > 0 {
			if err := tr.add(raw); err != nil {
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

func (tr *Trace) add(raw []byte) error {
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
		p.Lives = append(p.Lives, &life{Start: l.Start, End: l.Start, class: l.Class, open: true,
			Samples: []json.RawMessage{}, Mags: [][2]json.RawMessage{}})
		tr.see(l.Start)
	case "kit":
		if cur, err := tr.life(l.ID); err == nil {
			cur.Kit = l.Kit
		}
	case "s":
		if cur, err := tr.life(l.ID); err == nil {
			cur.Samples = append(cur.Samples, l.D...)
		}
	case "mags":
		if l.T == nil {
			return errors.New("mags without t")
		}
		if cur, err := tr.life(l.ID); err == nil && *l.T >= cur.Start {
			m := l.M
			if len(m) == 0 || string(m) == "null" {
				m = json.RawMessage("[]")
			}
			cur.Mags = append(cur.Mags, [2]json.RawMessage{num(*l.T), m})
			cur.magT = append(cur.magT, *l.T)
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
			if rate <= 0 {
				l.Samples = []json.RawMessage{}
			} else if max := int(math.Floor((l.End-l.Start)*rate+1e-6)) + 1; len(l.Samples) > max {
				l.Samples = l.Samples[:max]
			}
			mags := l.Mags[:0]
			for i, m := range l.Mags {
				if l.magT[i] <= l.End {
					mags = append(mags, m)
				}
			}
			l.Mags = mags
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

// JSON writes the document.
func (tr *Trace) JSON(w io.Writer) error {
	doc := make(map[string]any, len(tr.head)+4)
	for k, v := range tr.head {
		doc[k] = v
	}
	doc["round_seconds"] = num(tr.roundSeconds)
	doc["stages"] = tr.stages
	doc["players"] = tr.players
	events := make([]map[string]json.RawMessage, len(tr.events))
	for i, e := range tr.events {
		events[i] = e.raw
	}
	doc["events"] = events
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	return enc.Encode(doc)
}
