package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/image/font"
	"golang.org/x/image/math/fixed"
)

// Playback (map_playback, issue #151) is a video of a round or a short window
// on one map: each kill and explosion appears where and when it happened over
// the floor plan, then fades. Discord gives a video a player (pause, seek,
// fullscreen), which a GIF hasn't got. The events are the heatmap's
// (heatData); encodeMP4 is FFmpeg's libx264 through go-astiav, in builds made
// with -tags astiav.

const (
	playbackFPS = 15
	// The video is at most this long: a longer span plays faster.
	playbackMaxVideo = 90.0
	// How long, in video time, an event stays on screen as it fades.
	playbackFade = 2.5
	// A window without a round is at most this long in game time.
	playbackMaxSpan = 3 * time.Hour
	// Discord's attachment limit for bots on a server without boosts is 10 MiB.
	playbackMaxBytes = 9_500_000
	playbackDeadline = 90 * time.Second
	// Reading the round traces, all of them.
	traceLoadDeadline = 45 * time.Second
	// x264's threads: enough for a round in a few seconds.
	playbackThreads = 4
	// The longest video, at a speed the model picked.
	playbackMaxFrames = int(playbackMaxVideo*playbackFPS) * 2
)

// playbackSpeeds are the speeds offered, slowest first: the first that fits
// the span into playbackMaxVideo is used.
var playbackSpeeds = []float64{1, 2, 3, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240}

// playbackSem lets one video render at a time: rendering and encoding take
// every core for several seconds.
var playbackSem = make(chan struct{}, 1)

// errNoVideo is encodeMP4's error in a build without FFmpeg.
var errNoVideo = errors.New("this build of the bot can't encode video")

// playbackEncoder encodes the frames; tests swap it for a fake.
var playbackEncoder = encodeMP4

// playbackPlan is what a video shows: its events in time order and its
// timeline.
type playbackPlan struct {
	events       []*heatEvent
	start, end   float64 // Unix seconds of game time
	speed        float64
	frames       int
	deaths, exps int
	// movement is everyone's position from the round traces, or nil.
	movement *playbackMovement
}

// planPlayback picks the events a video shows (kills, bots' other deaths and
// explosions; not hits) and its speed.
//
// With movement, and widen (not an incident of picked kills), the video covers
// the whole of the traces within d's window, not just its events.
func planPlayback(d *heatData, speed float64, mv *playbackMovement, widen bool) (*playbackPlan, error) {
	p := &playbackPlan{movement: mv}
	for i := range d.Events {
		e := &d.Events[i]
		switch e.Kind {
		case evBotKilled, evPlayerKilledByBot, evPlayerDiedOther, evBotDiedOther:
			p.deaths++
		case evExplosion:
			p.exps++
		default:
			continue
		}
		p.events = append(p.events, e)
	}
	sort.SliceStable(p.events, func(i, j int) bool { return p.events[i].At < p.events[j].At })
	p.start, p.end = math.Inf(1), math.Inf(-1)
	if len(p.events) > 0 {
		p.start, p.end = p.events[0].At-3, p.events[len(p.events)-1].At+3
	}
	if lo, hi, ok := mv.span(); ok && (widen || len(p.events) == 0) {
		lo = math.Max(lo, float64(d.From.Unix()))
		hi = math.Min(hi, float64(d.To.Unix()))
		if lo < hi {
			p.start, p.end = math.Min(p.start, lo), math.Max(p.end, hi)
		}
	}
	if math.IsInf(p.start, 0) {
		return nil, errors.New("nothing to play back: no kills, explosions or movement are recorded for that round, window and filter")
	}
	span := p.end - p.start
	if speed <= 0 {
		speed = playbackSpeeds[len(playbackSpeeds)-1]
		for _, s := range playbackSpeeds {
			if span/s <= playbackMaxVideo {
				speed = s
				break
			}
		}
	}
	p.speed = speed
	// Compared as floats: a tiny speed would overflow an int.
	if frames := math.Ceil(span/speed*playbackFPS) + 1; frames > float64(playbackMaxFrames) {
		return nil, fmt.Errorf("at %gx that would be a %.0f s video; ask for a shorter window or a faster speed", speed, span/speed)
	} else {
		p.frames = int(frames)
	}
	return p, nil
}

// playbackLayout is the video's size and its fixed background: title, floor
// plan, spawn zones, objectives and legend.
type playbackLayout struct {
	w, h int
	bg   *image.RGBA
	p    panel
}

func layoutPlayback(d *heatData, plan *playbackPlan) (*playbackLayout, error) {
	if len(d.Areas) == 0 || d.MaxX <= d.MinX || d.MaxY <= d.MinY {
		return nil, fmt.Errorf("no floor plan for %s", d.Map)
	}
	ft := loadHeatFonts()
	mw := mapWidth(d, heatMapW)
	width := mw + 2*heatPad
	items := []legendItem{
		swatchItem("Player killed", func(c *canvas, x, y int) { c.ring(float64(x), float64(y), cCyan) }),
		swatchItem("Bot killed", func(c *canvas, x, y int) { c.ring(float64(x), float64(y), cOrange) }),
		swatchItem("Killer to victim", func(c *canvas, x, y int) {
			for i := -9; i <= 9; i++ {
				col := mix(cCyan, cOrange, float64(i+9)/18)
				c.img.SetRGBA(x+i, y, col)
				c.img.SetRGBA(x+i, y+1, col)
			}
		}),
		swatchItem("Explosion", func(c *canvas, x, y int) { burst(c, float64(x), float64(y), 6, 1) }),
		swatchItem("Bot died, no player involved", func(c *canvas, x, y int) { c.ring(float64(x), float64(y), cMuted) }),
	}
	if plan.movement != nil && len(plan.movement.rounds) > 0 {
		items = append(items,
			swatchItem("Player", func(c *canvas, x, y int) { mover(c, float64(x), float64(y), cCyan, true) }),
			swatchItem("Bot", func(c *canvas, x, y int) { mover(c, float64(x), float64(y), cOrange, false) }))
	}
	if len(d.Objectives) > 0 {
		items = append(items, swatchItem("Objective", func(c *canvas, x, y int) { c.badge(ft.zone, x, y, false, "A", 8) }))
	}
	rows := layoutLegend(items, width-2*heatPad)
	p0 := newPanel(nil, d, heatPad, heatTop, mw)
	height := heatTop + p0.h + 20 + 40*len(rows)
	// H.264 in 4:2:0 needs even sides.
	width += width % 2
	height += height % 2
	c := newCanvas(width, height)
	p := newPanel(c, d, heatPad, heatTop, mw)
	c.text(ft.title, cInk, heatPad, 34, d.Map+" · playback")
	c.text(ft.sub, cMuted, heatPad, 58, playbackSubtitle(d, plan))
	p.floor(d, 0)
	st := heatState{Obj: true, Spawn: true}
	p.objectives(d, true, st, false)
	drawLegend(c, rows, heatPad, heatTop+p.h+30)
	return &playbackLayout{w: width, h: height, bg: c.img, p: p}, nil
}

func playbackSubtitle(d *heatData, plan *playbackPlan) string {
	parts := []string{fmt.Sprintf("%d deaths, %d explosions", plan.deaths, plan.exps)}
	if d.Filter != "" {
		parts = append(parts, d.Filter)
	}
	from, to := time.Unix(int64(plan.start), 0).UTC(), time.Unix(int64(plan.end), 0).UTC()
	parts = append(parts, d.Mode, from.Format("2 Jan 2006 15:04")+"–"+to.Format("15:04")+" UTC", d.Server)
	return strings.Join(parts, " · ")
}

// renderPlayback draws the video's frames and encodes them, at a lower
// quality if the first try is too big for Discord.
func renderPlayback(ctx context.Context, d *heatData, plan *playbackPlan,
	encode func(w, h, fps, crf int, frames func(yield func(*image.RGBA) error) error) ([]byte, error)) ([]byte, error) {
	lay, err := layoutPlayback(d, plan)
	if err != nil {
		return nil, err
	}
	var out []byte
	for _, crf := range []int{24, 31} {
		out, err = encode(lay.w, lay.h, playbackFPS, crf, func(yield func(*image.RGBA) error) error {
			return drawPlaybackFrames(ctx, d, plan, lay, yield)
		})
		if err != nil {
			return nil, err
		}
		if len(out) <= playbackMaxBytes {
			return out, nil
		}
	}
	return nil, fmt.Errorf("the video came out at %.1f MB, over Discord's limit; ask for a shorter window", float64(len(out))/1e6)
}

// drawPlaybackFrames yields each frame in turn (the same image, redrawn).
func drawPlaybackFrames(ctx context.Context, d *heatData, plan *playbackPlan, lay *playbackLayout, yield func(*image.RGBA) error) error {
	ft := loadHeatFonts()
	frame := image.NewRGBA(lay.bg.Rect)
	c := &canvas{img: frame, mu: &fontMu}
	p := lay.p
	p.c = c
	fade := playbackFade * plan.speed // in game seconds
	lo := 0
	for f := 0; f < plan.frames; f++ {
		if f%30 == 0 && ctx.Err() != nil {
			return ctx.Err()
		}
		t := plan.start + float64(f)*plan.speed/playbackFPS
		copy(frame.Pix, lay.bg.Pix)
		if plan.movement != nil {
			// Bots first, so players stay on top.
			for _, bots := range []bool{true, false} {
				plan.movement.positions(t, func(x, y float32, bot bool) {
					if bot == bots {
						col := cCyan
						if bot {
							col = cOrange
						}
						px, py := p.px(x, y)
						mover(c, px, py, col, !bot)
					}
				})
			}
		}
		for lo < len(plan.events) && plan.events[lo].At < t-fade {
			lo++
		}
		var visible []*heatEvent
		for i := lo; i < len(plan.events) && plan.events[i].At <= t; i++ {
			visible = append(visible, plan.events[i])
		}
		labels := len(visible) <= 12
		for _, e := range visible {
			age := (t - e.At) / fade
			a := 1 - age*age
			vx, vy := p.px(e.VX, e.VY)
			switch e.Kind {
			case evExplosion:
				burst(c, vx, vy, 6+14*age, a)
				if labels && e.What != "" {
					textA(c, ft.small, cInk, a, int(vx)+10, int(vy)-8, shortItemName(e.What))
				}
			case evBotDiedOther:
				ringA(c, vx, vy, cMuted, a)
			default:
				killer, victim := cOrange, cCyan
				if e.KHuman {
					killer = cCyan
				}
				if e.Kind == evBotKilled {
					victim = cOrange
				}
				if e.HasK {
					kx, ky := p.px(e.KX, e.KY)
					lineA(c, kx, ky, vx, vy, killer, victim, a*0.85)
					dotA(c, kx, ky, killer, a)
				}
				ringA(c, vx, vy, victim, a)
				if labels && e.What != "" && (e.Kind == evPlayerKilledByBot || e.Kind == evPlayerDiedOther) {
					textA(c, ft.small, cInk, a, int(vx)+10, int(vy)+16, shortItemName(e.What))
				}
			}
		}
		// The clock: game time (UTC), speed, and in checkpoint the objective under attack.
		clock := time.Unix(int64(t), 0).UTC().Format("15:04:05") + " UTC · " + fmt.Sprintf("%gx", plan.speed)
		if phase := playbackPhase(d, plan, t); phase != "" {
			clock += " · " + phase
		}
		cw := textWidth(ft.panel, clock)
		c.text(ft.panel, cInk, lay.w-heatPad-cw, 34, clock)
		if err := yield(frame); err != nil {
			return err
		}
	}
	return nil
}

// playbackPhase is what the attackers were doing at t, in a checkpoint round:
// the round is the one of the last event at or before t (the first event's,
// before it).
func playbackPhase(d *heatData, plan *playbackPlan, t float64) string {
	if d.Phases == nil {
		return ""
	}
	i := sort.Search(len(plan.events), func(i int) bool { return plan.events[i].At > t }) - 1
	if i < 0 {
		i = 0
	}
	cp, counter := d.Phases[plan.events[i].Round].phaseAt(t)
	switch {
	case cp < 0:
		return ""
	case counter:
		return "counterattack on " + cpLetter(cp)
	case cp >= len(d.Objectives) && len(d.Objectives) > 0:
		return "all objectives taken"
	}
	return "attacking " + cpLetter(cp)
}

// shortItemName drops a theater item's kind prefix: grenade_m67 is m67.
func shortItemName(s string) string {
	for _, prefix := range []string{"weapon_", "grenade_", "rocket_", "projectile_"} {
		if strings.HasPrefix(s, prefix) && len(s) > len(prefix) {
			return s[len(prefix):]
		}
	}
	return s
}

// The fading versions of the heatmap's marks.

func ringA(c *canvas, cx, cy float64, col color.RGBA, a float64) {
	for dy := -7; dy <= 7; dy++ {
		for dx := -7; dx <= 7; dx++ {
			r := math.Hypot(float64(dx), float64(dy))
			switch {
			case r >= 3.2 && r <= 5.2:
				c.blend(int(cx)+dx, int(cy)+dy, col, a)
			case r > 5.2 && r <= 6.6, r < 3.2 && r >= 2.0:
				c.blend(int(cx)+dx, int(cy)+dy, cBg, 0.6*a)
			}
		}
	}
}

func dotA(c *canvas, cx, cy float64, col color.RGBA, a float64) {
	for dy := -5; dy <= 5; dy++ {
		for dx := -5; dx <= 5; dx++ {
			r := math.Hypot(float64(dx), float64(dy))
			switch {
			case r <= 3.2:
				c.blend(int(cx)+dx, int(cy)+dy, col, a)
			case r <= 4.4:
				c.blend(int(cx)+dx, int(cy)+dy, cBg, 0.6*a)
			}
		}
	}
}

func lineA(c *canvas, x0, y0, x1, y1 float64, from, to color.RGBA, a float64) {
	steps := int(math.Hypot(x1-x0, y1-y0)*2) + 1
	for i := 0; i <= steps; i++ {
		t := float64(i) / float64(steps)
		col := mix(from, to, t)
		x, y := x0+(x1-x0)*t, y0+(y1-y0)*t
		c.blend(int(x), int(y), col, 0.75*a)
		c.blend(int(x+0.5), int(y+0.5), col, 0.35*a)
	}
}

// mover is someone alive, from the round traces: a small filled dot with a
// dark edge, smaller than a kill's ring; a player's a little bigger than a
// bot's.
func mover(c *canvas, cx, cy float64, col color.RGBA, player bool) {
	r0 := 2.4
	if player {
		r0 = 3.2
	}
	for dy := -5; dy <= 5; dy++ {
		for dx := -5; dx <= 5; dx++ {
			r := math.Hypot(float64(dx), float64(dy))
			switch {
			case r <= r0:
				c.blend(int(cx)+dx, int(cy)+dy, col, 0.95)
			case r <= r0+1.2:
				c.blend(int(cx)+dx, int(cy)+dy, cBg, 0.7)
			}
		}
	}
}

// burst is an explosion: a filled core and a ring of radius r.
func burst(c *canvas, cx, cy, r, a float64) {
	hot := color.RGBA{255, 214, 92, 255}
	n := int(r) + 3
	for dy := -n; dy <= n; dy++ {
		for dx := -n; dx <= n; dx++ {
			d := math.Hypot(float64(dx), float64(dy))
			switch {
			case d <= 3:
				c.blend(int(cx)+dx, int(cy)+dy, hot, a)
			case math.Abs(d-r) <= 1.2:
				c.blend(int(cx)+dx, int(cy)+dy, cOrange, a)
			}
		}
	}
}

func textA(c *canvas, f font.Face, col color.RGBA, a float64, x, y int, s string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	src := image.NewUniform(color.NRGBA{col.R, col.G, col.B, uint8(255 * math.Max(0, math.Min(1, a)))})
	d := font.Drawer{Dst: c.img, Src: src, Face: f, Dot: fixed.P(x, y)}
	d.DrawString(s)
}

// playbackReply is a video to post after the answer.
type playbackReply struct {
	MP4  []byte
	Name string
}

func (ts *Toolset) addPlaybackTool(cfg *Config, servers []string, db statsDB) {
	props := map[string]any{
		"server": enumProp("Which game server. Default "+servers[0]+".", servers),
		"round_ids": map[string]any{"type": "array", "items": map[string]any{"type": "integer"},
			"description": "The round to play back (rounds.round_id / v_kills.round_id). Several rounds must be of one map; they play as one timeline, including the time between them, so give consecutive ones. Give this or since and until."},
		"map":       prop("string", "The map, by name or part of it. Needed with since/until; with round_ids it is the one they were played on."),
		"since":     prop("string", "Start of a window to play back, UTC: YYYY-MM-DD HH:MM or YYYY-MM-DD HH:MM:SS. At most 3 hours before until."),
		"until":     prop("string", "End of the window, UTC, exclusive (same formats as since)."),
		"game_mode": prop("string", "Game mode, e.g. checkpoint. Default: the mode the map was played in most in the window."),
		"steam_id":  prop("string", "Only kills, deaths and explosions involving this player (SteamID64 from find_players)."),
		"weapon":    prop("string", "Only kills and explosions whose weapon or explosive name contains this (so a gun's name leaves no explosions)."),
		"kill_ids": map[string]any{"type": "array", "items": map[string]any{"type": "integer"},
			"description": "Only these kills (v_kills.kill_id), e.g. one player's team kills in the round. Draws only those kills: no explosions or other deaths."},
		"kill_kind": enumProp("Only kills of this kind (v_kills.kind), e.g. team_kill. Draws only those kills: no explosions or other deaths.", heatKillKinds),
		"movement":  prop("boolean", "Draw everyone's movement from the round traces, as moving dots (players cyan, bots orange; anonymous: traces carry no names). Default true; only for rounds whose trace has been uploaded, and at most 10 rounds."),
		"speed":     prop("number", "Playback speed, 1 to 600 (game seconds per video second). Default: the slowest that fits the span into 90 seconds of video; at most 180 seconds of video."),
	}
	ts.add("map_playback",
		"Make a video of a round (or a window of up to 3 hours) on one map: each kill (with a killer-to-victim line), bot death and explosion "+
			"appears over the map's floor plan when it happened, then fades, with a game clock and, in checkpoint, the objective under attack. "+
			"Use it when someone wants to watch how a round, a fight or an incident unfolded over time; for where things happen overall use map_heatmap. "+
			"Find the round with query_stats (v_rounds / v_kills) first. Player movement is not recorded, only kills and explosions, and positions only "+
			"since late November 2026. The video is posted below your reply and takes a while to make, so keep the text short.",
		props, nil,
		func(ctx context.Context, tc *toolContext, raw json.RawMessage) (any, error) {
			var in struct {
				Server, Map, Since, Until, Weapon string
				RoundIDs                          []int64 `json:"round_ids"`
				KillIDs                           []int64 `json:"kill_ids"`
				KillKind                          string  `json:"kill_kind"`
				GameMode                          string  `json:"game_mode"`
				SteamID                           string  `json:"steam_id"`
				Speed                             float64
				Movement                          *bool
			}
			if err := decode(raw, &in); err != nil {
				return nil, err
			}
			server := pickServer(in.Server, servers[0])
			if !slices.Contains(servers, server) {
				return nil, fmt.Errorf("unknown server %q", in.Server)
			}
			if in.KillKind != "" && !slices.Contains(heatKillKinds, in.KillKind) {
				return nil, fmt.Errorf("kill_kind is one of %s", strings.Join(heatKillKinds, ", "))
			}
			if len(in.RoundIDs) > 10 || len(in.KillIDs) > 500 {
				return nil, fmt.Errorf("at most 10 round_ids and 500 kill_ids")
			}
			if in.Speed != 0 && (in.Speed < 1 || in.Speed > 600) {
				return nil, fmt.Errorf("speed is between 1 and 600")
			}
			if tc.playback != nil {
				return nil, fmt.Errorf("one video per answer, and one has already been made")
			}
			q := heatQuery{Map: in.Map, Mode: strings.TrimSpace(in.GameMode), Weapon: strings.TrimSpace(in.Weapon),
				Rounds: in.RoundIDs, Kills: in.KillIDs, KillKind: in.KillKind, NoHits: true,
				Traces: ts.traces != nil && (in.Movement == nil || *in.Movement), From: time.Unix(0, 0).UTC(), To: time.Now().UTC().Add(time.Hour)}
			var err error
			switch {
			case len(in.RoundIDs) > 0 || len(in.KillIDs) > 0:
				if in.Since != "" || in.Until != "" {
					if q.From, q.To, err = heatWindow(periodInput{Since: in.Since, Until: in.Until}, time.Now().UTC()); err != nil {
						return nil, err
					}
				}
			case in.Since != "" && in.Until != "":
				if strings.TrimSpace(in.Map) == "" {
					return nil, fmt.Errorf("name the map with since/until")
				}
				if q.From, q.To, err = heatWindow(periodInput{Since: in.Since, Until: in.Until}, time.Now().UTC()); err != nil {
					return nil, err
				}
				if q.To.Sub(q.From) > playbackMaxSpan {
					return nil, fmt.Errorf("a window is at most 3 hours; give round_ids for a whole round")
				}
			default:
				return nil, fmt.Errorf("give round_ids (or kill_ids), or a map with since and until")
			}
			if in.SteamID != "" {
				if err := checkSteamID(in.SteamID); err != nil {
					return nil, err
				}
				q.Player, _ = strconv.ParseInt(in.SteamID, 10, 64)
			}
			d, err := db.HeatmapData(ctx, cfg.Servers[server].StatsDBSchema, q)
			if err != nil {
				return nil, err
			}
			d.Server = server
			var mv *playbackMovement
			movementNote := ""
			switch {
			case !q.Traces:
			case len(d.Traces) == 0:
				movementNote = "no uploaded trace for these rounds (or over 10 rounds), so no movement"
			default:
				events := make([]*heatEvent, len(d.Events))
				for i := range d.Events {
					events[i] = &d.Events[i]
				}
				lctx, cancel := context.WithTimeout(ctx, traceLoadDeadline)
				mv, err = loadMovement(lctx, ts.traces, d, events)
				cancel()
				if err != nil {
					logger(ctx).Warn("playback: no movement", "err", err)
					movementNote = "the round traces couldn't be read, so no movement"
					mv = nil
				}
			}
			plan, err := planPlayback(d, in.Speed, mv, !q.killsOnly())
			if err != nil {
				return nil, err
			}
			wait := time.NewTimer(playbackDeadline)
			defer wait.Stop()
			select {
			case playbackSem <- struct{}{}:
				defer func() { <-playbackSem }()
			case <-wait.C:
				return nil, fmt.Errorf("another video is being made; try again in a minute")
			case <-ctx.Done():
				return nil, ctx.Err()
			}
			ctx, cancel := context.WithTimeout(ctx, playbackDeadline)
			defer cancel()
			start := time.Now()
			mp4, err := renderPlayback(ctx, d, plan, playbackEncoder)
			if err != nil {
				return nil, err
			}
			logger(ctx).Info("playback rendered", "map", d.Map, "frames", plan.frames, "bytes", len(mp4), "took", time.Since(start).Round(time.Millisecond))
			tc.playback = &playbackReply{MP4: mp4, Name: d.Map + "-playback.mp4"}
			span := plan.end - plan.start
			result := map[string]any{
				"map":           d.Map,
				"game_mode":     d.Mode,
				"rounds":        d.Rounds,
				"deaths":        plan.deaths,
				"explosions":    plan.exps,
				"from":          time.Unix(int64(plan.start), 0).UTC().Format(time.RFC3339),
				"to":            time.Unix(int64(plan.end), 0).UTC().Format(time.RFC3339),
				"from_unix":     int64(plan.start),
				"to_unix":       int64(plan.end),
				"speed":         plan.speed,
				"video_seconds": math.Round(span / plan.speed),
				"video":         "Posted below your reply. Don't describe its colours.",
			}
			if mv != nil {
				result["movement_rounds"] = len(mv.rounds)
				if mv.exact < len(mv.rounds) {
					result["movement_note"] = "some rounds' movement is only lined up to the second (no kills to match it by)"
				}
			} else if movementNote != "" {
				result["movement_note"] = movementNote
			}
			return result, nil
		})
}
