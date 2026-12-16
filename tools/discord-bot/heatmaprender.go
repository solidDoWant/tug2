package main

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"sort"
	"strings"
	"sync"

	"golang.org/x/image/font"
	"golang.org/x/image/font/gofont/gobold"
	"golang.org/x/image/font/gofont/goregular"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/math/fixed"
)

// heatShow is what the heat is made of.
type heatShow string

const (
	showBotsKilled    heatShow = "bots_killed"          // bots killed by players, where they fell
	showPlayerDeaths  heatShow = "player_deaths"        // players' deaths, where they fell
	showPlayersFiring heatShow = "players_killing_from" // players killing bots, where the player stood
	showBotsFiring    heatShow = "bots_killing_from"    // bots killing players, where the bot stood
	showDamageTaken   heatShow = "damage_taken"         // players' deaths and the hits they survived
	showExplosions    heatShow = "explosions"           // where grenades and rockets went off
	showBotsDiedOther heatShow = "bots_died_other"      // bots' deaths with no player involved: slays, falls, fire, other bots
)

var heatShows = []heatShow{showBotsKilled, showPlayerDeaths, showPlayersFiring, showBotsFiring, showDamageTaken, showExplosions, showBotsDiedOther}

// heatView is the kind of image.
type heatView string

const (
	viewHeat       heatView = "heat"
	viewCompare    heatView = "compare"    // two heats side by side
	viewDifference heatView = "difference" // where players die more or less than their share
)

var heatViews = []heatView{viewHeat, viewCompare, viewDifference}

// heatState is everything one image depends on besides its data.
type heatState struct {
	Show     heatShow
	View     heatView
	Compare  heatShow // the right-hand panel of viewCompare
	Obj      bool     // objectives and capture zones
	Spawn    bool     // spawn zones
	Rings    bool     // a ring at each player death
	Lines    bool     // killer-to-victim lines (or flows, when many)
	Contours bool     // player deaths outlined over the heat
	Phase    string   // "" (whole game), an objective letter, or "!" for counterattacks
}

func (s heatShow) label() string {
	switch s {
	case showBotsKilled:
		return "Bots killed"
	case showPlayerDeaths:
		return "Player deaths"
	case showPlayersFiring:
		return "Players killing bots, from"
	case showBotsFiring:
		return "Bots killing players, from"
	case showDamageTaken:
		return "Damage taken"
	case showExplosions:
		return "Explosions"
	case showBotsDiedOther:
		return "Bots' other deaths"
	}
	return string(s)
}

func (s heatShow) title() string {
	switch s {
	case showBotsKilled:
		return "where bots died"
	case showPlayerDeaths:
		return "where players died"
	case showPlayersFiring:
		return "where players kill bots from"
	case showBotsFiring:
		return "where bots kill players from"
	case showDamageTaken:
		return "where players took damage"
	case showExplosions:
		return "where explosives went off"
	case showBotsDiedOther:
		return "where bots died with no player involved"
	}
	return string(s)
}

// atKiller says the heat is at the killer's position rather than the victim's.
func (s heatShow) atKiller() bool { return s == showPlayersFiring || s == showBotsFiring }

// botSide says the positions shown are bots' (orange) rather than players'
// (cyan). Explosions have their own colour.
func (s heatShow) botSide() bool {
	return s == showBotsKilled || s == showBotsFiring || s == showBotsDiedOther
}

// includes says whether e counts towards the heat.
func (s heatShow) includes(e *heatEvent) bool {
	switch s {
	case showBotsKilled:
		return e.Kind == evBotKilled
	case showPlayerDeaths:
		return e.Kind == evPlayerKilledByBot || e.Kind == evPlayerDiedOther
	case showPlayersFiring:
		return e.Kind == evBotKilled && e.HasK
	case showBotsFiring:
		return e.Kind == evPlayerKilledByBot && e.HasK
	case showDamageTaken:
		return e.Kind == evPlayerKilledByBot || e.Kind == evPlayerDiedOther || e.Kind == evPlayerHit
	case showExplosions:
		return e.Kind == evExplosion
	case showBotsDiedOther:
		return e.Kind == evBotDiedOther
	}
	return false
}

// pos is where e is drawn for this show.
func (s heatShow) pos(e *heatEvent) (float32, float32) {
	if s.atKiller() {
		return e.KX, e.KY
	}
	return e.VX, e.VY
}

// hasLines says the show's events have a killer to draw a line from.
// A bot's other deaths mostly have none (the world, or the bot itself for a slay).
func (s heatShow) hasLines() bool { return s != showExplosions && s != showBotsDiedOther }

// inPhase filters by the state's phase.
func (st heatState) inPhase(e *heatEvent, objectives []layoutObjective) bool {
	switch st.Phase {
	case "":
		return true
	case "!":
		return e.Counter
	}
	cp := phaseCP(st.Phase, objectives)
	return !e.Counter && e.Phase == cp
}

// phaseCP is the control point an objective letter names.
func phaseCP(letter string, objectives []layoutObjective) int {
	if len(letter) != 1 {
		return -2
	}
	return int(letter[0] - 'A')
}

func cpLetter(cp int) string {
	if cp < 0 || cp > 25 {
		return "?"
	}
	return string(rune('A' + cp))
}

// selected is the events the heat shows, in the state's phase.
func (d *heatData) selected(st heatState, show heatShow) []*heatEvent {
	var out []*heatEvent
	for i := range d.Events {
		e := &d.Events[i]
		if show.includes(e) && st.inPhase(e, d.Objectives) {
			out = append(out, e)
		}
	}
	return out
}

// Colours. The map is neutral grey so the heat's hue stands alone; colour
// always says whose position it is: orange for bots, cyan for players.
var (
	cBg        = color.RGBA{0x14, 0x18, 0x1d, 255}
	cInk       = color.RGBA{0xe6, 0xea, 0xee, 255}
	cMuted     = color.RGBA{0x9a, 0xa4, 0xb0, 255}
	cWhite     = color.RGBA{0xf4, 0xf6, 0xf8, 255}
	cOrange    = color.RGBA{0xff, 0xa2, 0x4c, 255}
	cCyan      = color.RGBA{0x5c, 0xc6, 0xd6, 255}
	cGold      = color.RGBA{0xf2, 0xd0, 0x6b, 255}
	cGrey      = color.RGBA{0x8a, 0x90, 0x98, 255}
	cViolet    = color.RGBA{0xb3, 0x9d, 0xff, 255}
	cLegendBg  = color.RGBA{0x34, 0x38, 0x3e, 255}
	rampOrange = []color.RGBA{{0x9a, 0x3b, 0x12, 255}, {0xe0, 0x6c, 0x1f, 255}, {0xff, 0xa2, 0x4c, 255}, {0xff, 0xe2, 0xb8, 255}}
	rampCyan   = []color.RGBA{{0x0f, 0x4f, 0x5c, 255}, {0x1f, 0x8a, 0x9c, 255}, {0x5c, 0xc6, 0xd6, 255}, {0xd2, 0xf3, 0xf7, 255}}
	rampGold   = []color.RGBA{{0x6b, 0x55, 0x12, 255}, {0xb8, 0x93, 0x1f, 255}, {0xf2, 0xd0, 0x6b, 255}, {0xfb, 0xf1, 0xc8, 255}}
)

func (s heatShow) ramp() []color.RGBA {
	switch {
	case s == showExplosions:
		return rampGold
	case s.botSide():
		return rampOrange
	}
	return rampCyan
}

const (
	heatPad    = 24
	heatTop    = 78
	heatMapW   = 1000
	heatMaxMap = 1050 // tallest map area, in pixels
	heatSigma  = 200  // blur, world units (~5 m)
	flowCell   = 768  // flow grouping, world units (~20 m)
	flowMin    = 4    // flows of fewer kills are left out
	lineLimit  = 100  // more kills than this are drawn as flows
)

type heatFonts struct{ title, sub, small, badge, zone, panel font.Face }

var (
	fontsOnce sync.Once
	fonts     heatFonts
)

func loadHeatFonts() heatFonts {
	fontsOnce.Do(func() {
		face := func(ttf []byte, size float64) font.Face {
			f, err := opentype.Parse(ttf)
			if err != nil {
				panic(err)
			}
			fc, err := opentype.NewFace(f, &opentype.FaceOptions{Size: size, DPI: 72, Hinting: font.HintingFull})
			if err != nil {
				panic(err)
			}
			return fc
		}
		fonts = heatFonts{face(gobold.TTF, 22), face(goregular.TTF, 14), face(goregular.TTF, 13), face(gobold.TTF, 15),
			face(gobold.TTF, 12), face(gobold.TTF, 15)}
	})
	return fonts
}

// canvas is an image being drawn, with the drawing helpers.
type canvas struct {
	img *image.RGBA
	mu  *sync.Mutex // font faces are not safe for concurrent use
}

var fontMu sync.Mutex

func newCanvas(w, h int) *canvas {
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for i := 0; i < len(img.Pix); i += 4 {
		img.Pix[i], img.Pix[i+1], img.Pix[i+2], img.Pix[i+3] = cBg.R, cBg.G, cBg.B, 255
	}
	return &canvas{img: img, mu: &fontMu}
}

func mix(a, b color.RGBA, t float64) color.RGBA {
	l := func(x, y uint8) uint8 { return uint8(float64(x) + (float64(y)-float64(x))*t) }
	return color.RGBA{l(a.R, b.R), l(a.G, b.G), l(a.B, b.B), 255}
}

func (c *canvas) blend(x, y int, col color.RGBA, a float64) {
	if !(image.Point{x, y}.In(c.img.Rect)) || a <= 0 {
		return
	}
	if a > 1 {
		a = 1
	}
	c.img.SetRGBA(x, y, mix(c.img.RGBAAt(x, y), col, a))
}

func (c *canvas) text(f font.Face, col color.RGBA, x, y int, s string) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	d := font.Drawer{Dst: c.img, Src: image.NewUniform(col), Face: f, Dot: fixed.P(x, y)}
	d.DrawString(s)
	return d.Dot.X.Round()
}

func textWidth(f font.Face, s string) int {
	fontMu.Lock()
	defer fontMu.Unlock()
	return font.MeasureString(f, s).Round()
}

func rampAt(stops []color.RGBA, t float64) color.RGBA {
	t = math.Max(0, math.Min(1, t))
	s := t * float64(len(stops)-1)
	i := int(s)
	if i >= len(stops)-1 {
		return stops[len(stops)-1]
	}
	return mix(stops[i], stops[i+1], s-float64(i))
}

func heatAlpha(t float64) (float64, float64) {
	tt := math.Pow(t, 0.6)
	return tt, 0.9 * math.Min(1, tt*1.6)
}

// panel is one map drawn at a place on the canvas.
type panel struct {
	c          *canvas
	ox, oy     int
	w, h       int
	scale      float64
	minX, maxY float64
}

func (p panel) px(x, y float32) (float64, float64) {
	return float64(p.ox) + (float64(x)-p.minX)*p.scale, float64(p.oy) + (p.maxY-float64(y))*p.scale
}

func newPanel(c *canvas, d *heatData, ox, oy, w int) panel {
	s := float64(w) / (d.MaxX - d.MinX)
	return panel{c, ox, oy, w, int((d.MaxY - d.MinY) * s), s, d.MinX, d.MaxY}
}

// mapWidth fits the map to at most heatMapW wide and heatMaxMap tall.
func mapWidth(d *heatData, maxW int) int {
	w := float64(maxW)
	if h := (d.MaxY - d.MinY) * w / (d.MaxX - d.MinX); h > heatMaxMap {
		w *= heatMaxMap / h
	}
	return int(w)
}

func (p panel) floor(d *heatData, dim float64) {
	areas := make([]navArea, len(d.Areas))
	copy(areas, d.Areas)
	sort.Slice(areas, func(i, j int) bool { return areas[i].Z < areas[j].Z })
	span := math.Max(d.MaxZ-d.MinZ, 1)
	for _, a := range areas {
		t := (float64(a.Z) - d.MinZ) / span
		g := uint8(52 + 70*t)
		fill := color.RGBA{g, g + 3, g + 8, 255}
		edge := color.RGBA{g - 10, g - 8, g - 4, 255}
		x0, y0 := p.px(a.X0, a.Y1)
		x1, y1 := p.px(a.X1, a.Y0)
		for y := int(y0); y <= int(y1); y++ {
			if y < p.oy || y >= p.oy+p.h {
				continue
			}
			for x := int(x0); x <= int(x1); x++ {
				if x < p.ox || x >= p.ox+p.w {
					continue
				}
				col := fill
				if x == int(x0) || y == int(y0) {
					col = edge
				}
				p.c.img.SetRGBA(x, y, col)
			}
		}
	}
	if dim > 0 {
		for y := p.oy; y < p.oy+p.h; y++ {
			for x := p.ox; x < p.ox+p.w; x++ {
				p.c.blend(x, y, cBg, dim)
			}
		}
	}
}

// field is a Gaussian-blurred count of points, at half the panel's
// resolution. Each point adds a bump of height 1.
type field struct {
	v    []float64
	w, h int
}

const fds = 2

func (p panel) field(points [][2]float32, sigmaUnits float64) field {
	gw, gh := p.w/fds+1, p.h/fds+1
	g := make([]float64, gw*gh)
	for _, pt := range points {
		x, y := p.px(pt[0], pt[1])
		gx, gy := (int(x)-p.ox)/fds, (int(y)-p.oy)/fds
		if gx >= 0 && gy >= 0 && gx < gw && gy < gh {
			g[gy*gw+gx]++
		}
	}
	sigma := sigmaUnits * p.scale / fds
	return field{blur(blur(g, gw, gh, sigma, true), gw, gh, sigma, false), gw, gh}
}

func blur(src []float64, w, h int, sigma float64, horiz bool) []float64 {
	if sigma < 0.5 {
		sigma = 0.5
	}
	r := int(math.Ceil(sigma * 3))
	k := make([]float64, 2*r+1)
	for i := -r; i <= r; i++ {
		k[i+r] = math.Exp(-float64(i*i) / (2 * sigma * sigma))
	}
	dst := make([]float64, len(src))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			if src[y*w+x] == 0 {
				continue
			}
			v := src[y*w+x]
			for i := -r; i <= r; i++ {
				xx, yy := x, y
				if horiz {
					xx += i
				} else {
					yy += i
				}
				if xx < 0 || yy < 0 || xx >= w || yy >= h {
					continue
				}
				dst[yy*w+xx] += v * k[i+r]
			}
		}
	}
	return dst
}

func (f field) at(p panel, x, y int) float64 {
	gx, gy := (x-p.ox)/fds, (y-p.oy)/fds
	if gx < 0 || gy < 0 || gx >= f.w || gy >= f.h {
		return 0
	}
	return f.v[gy*f.w+gx]
}

func (f field) peak() float64 {
	p := 0.0
	for _, v := range f.v {
		p = math.Max(p, v)
	}
	return p
}

func (p panel) heat(f field, ramp []color.RGBA) {
	peak := f.peak()
	if peak == 0 {
		return
	}
	for y := p.oy; y < p.oy+p.h; y++ {
		for x := p.ox; x < p.ox+p.w; x++ {
			t := f.at(p, x, y) / peak
			if t < 0.01 {
				continue
			}
			tt, a := heatAlpha(t)
			p.c.blend(x, y, rampAt(ramp, tt), a)
		}
	}
}

func (p panel) contours(f field, col color.RGBA) {
	peak := f.peak()
	if peak == 0 {
		return
	}
	for li, lv := range []float64{0.25, 0.5, 0.75} {
		th, width := lv*peak, 1+li
		for y := p.oy; y < p.oy+p.h-1; y++ {
			for x := p.ox; x < p.ox+p.w-1; x++ {
				a, r, d := f.at(p, x, y), f.at(p, x+fds, y), f.at(p, x, y+fds)
				if (a >= th) == (r >= th) && (a >= th) == (d >= th) {
					continue
				}
				for dy := 0; dy < width; dy++ {
					for dx := 0; dx < width; dx++ {
						p.c.blend(x+dx, y+dy, cBg, 0.35)
					}
					p.c.blend(x, y+dy, col, 0.95)
				}
			}
		}
	}
}

func (p panel) box(b [6]float32, col color.RGBA, fill float64, dashed bool, label string, ft font.Face) {
	x0, y0 := p.px(b[0], b[4])
	x1, y1 := p.px(b[3], b[1])
	for y := int(y0); y <= int(y1); y++ {
		for x := int(x0); x <= int(x1); x++ {
			edge := x-int(x0) < 2 || int(x1)-x < 2 || y-int(y0) < 2 || int(y1)-y < 2
			switch {
			case edge && (!dashed || ((x+y)/6)%2 == 0):
				p.c.blend(x, y, col, 0.9)
			case !edge:
				p.c.blend(x, y, col, fill)
			}
		}
	}
	if label != "" {
		lw := textWidth(ft, label)
		for y := int(y0) + 3; y <= int(y0)+18; y++ {
			for x := int(x0) + 3; x <= int(x0)+lw+8; x++ {
				p.c.blend(x, y, cBg, 0.85)
			}
		}
		p.c.text(ft, col, int(x0)+6, int(y0)+15, label)
	}
}

func (c *canvas) badge(ft font.Face, cx, cy int, cache bool, label string, radius float64) {
	R := int(radius) + 4
	for dy := -R; dy <= R; dy++ {
		for dx := -R; dx <= R; dx++ {
			var r float64
			if cache {
				r = math.Abs(float64(dx)) + math.Abs(float64(dy)) - radius*0.28
			} else {
				r = math.Hypot(float64(dx), float64(dy))
			}
			switch {
			case r <= radius:
				c.blend(cx+dx, cy+dy, cWhite, 1)
			case r <= radius+2:
				c.blend(cx+dx, cy+dy, cBg, 0.9)
			}
		}
	}
	w := textWidth(ft, label)
	c.text(ft, cBg, cx-w/2, cy+int(radius*0.45), label)
}

func (c *canvas) ring(cx, cy float64, col color.RGBA) {
	for dy := -7; dy <= 7; dy++ {
		for dx := -7; dx <= 7; dx++ {
			r := math.Hypot(float64(dx), float64(dy))
			switch {
			case r >= 3.2 && r <= 5.2:
				c.blend(int(cx)+dx, int(cy)+dy, col, 1)
			case r > 5.2 && r <= 6.6, r < 3.2 && r >= 2.0:
				c.blend(int(cx)+dx, int(cy)+dy, cBg, 0.6)
			}
		}
	}
}

func (c *canvas) dot(cx, cy float64, col color.RGBA) {
	for dy := -5; dy <= 5; dy++ {
		for dx := -5; dx <= 5; dx++ {
			r := math.Hypot(float64(dx), float64(dy))
			switch {
			case r <= 3.2:
				c.blend(int(cx)+dx, int(cy)+dy, col, 1)
			case r <= 4.4:
				c.blend(int(cx)+dx, int(cy)+dy, cBg, 0.6)
			}
		}
	}
}

func (p panel) objectives(d *heatData, zones bool, st heatState, small bool) {
	ft := loadHeatFonts()
	radius, face := 10.5, ft.badge
	if small {
		radius, face = 8, ft.zone
	}
	if zones {
		// Spawn zones, merged where one zone serves several objectives.
		type merged struct {
			box    [6]float32
			labels []string
		}
		var ms []*merged
		for _, z := range d.Zones {
			if !z.Security {
				continue
			}
			var m *merged
			for _, mm := range ms {
				if mm.box == z.Box {
					m = mm
				}
			}
			if m == nil {
				m = &merged{box: z.Box}
				ms = append(ms, m)
			}
			m.labels = append(m.labels, cpLetter(z.CP))
		}
		for _, m := range ms {
			p.box(m.box, cViolet, 0.08, true, strings.Join(m.labels, ","), ft.zone)
		}
	}
	if !st.Obj {
		return
	}
	for _, o := range d.Objectives {
		if o.Zone != nil {
			p.box(*o.Zone, cWhite, 0.06, false, "", nil)
		}
	}
	for _, o := range d.Objectives {
		x, y := p.px(o.X, o.Y)
		p.c.badge(face, int(x), int(y), o.Cache, cpLetter(o.CP), radius)
	}
}

// lines draws killer-to-victim lines, or flows when there are too many to
// read as lines. Lines go from the killer's colour to the victim's.
func (p panel) lines(events []*heatEvent) (bool, int) {
	var ev []*heatEvent
	for _, e := range events {
		if e.HasK {
			ev = append(ev, e)
		}
	}
	if len(ev) == 0 {
		return false, 0
	}
	colours := func(e *heatEvent) (color.RGBA, color.RGBA) {
		k, v := cOrange, cCyan
		if e.KHuman {
			k = cCyan
		}
		if e.Kind == evBotKilled {
			v = cOrange
		}
		return k, v
	}
	if len(ev) <= lineLimit {
		for _, e := range ev {
			kc, vc := colours(e)
			x0, y0 := p.px(e.KX, e.KY)
			x1, y1 := p.px(e.VX, e.VY)
			steps := int(math.Hypot(x1-x0, y1-y0)*2) + 1
			for i := 0; i <= steps; i++ {
				t := float64(i) / float64(steps)
				col := mix(kc, vc, t)
				x, y := x0+(x1-x0)*t, y0+(y1-y0)*t
				p.c.blend(int(x), int(y), col, 0.75)
				p.c.blend(int(x+0.5), int(y+0.5), col, 0.35)
			}
		}
		for _, e := range ev {
			kc, _ := colours(e)
			x, y := p.px(e.KX, e.KY)
			p.c.dot(x, y, kc)
		}
		for _, e := range ev {
			_, vc := colours(e)
			x, y := p.px(e.VX, e.VY)
			p.c.ring(x, y, vc)
		}
		return false, len(ev)
	}
	return true, p.flows(ev, colours)
}

func (p panel) flows(ev []*heatEvent, colours func(*heatEvent) (color.RGBA, color.RGBA)) int {
	type key struct{ kx, ky, vx, vy int }
	type flow struct {
		n              int
		ax, ay, bx, by float64
		kc, vc         color.RGBA
	}
	flows := map[key]*flow{}
	for _, e := range ev {
		k := key{int(math.Floor(float64(e.KX) / flowCell)), int(math.Floor(float64(e.KY) / flowCell)),
			int(math.Floor(float64(e.VX) / flowCell)), int(math.Floor(float64(e.VY) / flowCell))}
		f := flows[k]
		if f == nil {
			kc, vc := colours(e)
			f = &flow{kc: kc, vc: vc}
			flows[k] = f
		}
		f.n++
		f.ax += float64(e.KX)
		f.ay += float64(e.KY)
		f.bx += float64(e.VX)
		f.by += float64(e.VY)
	}
	var list []*flow
	shown, maxN := 0, 1
	for _, f := range flows {
		if f.n >= flowMin {
			list = append(list, f)
			shown += f.n
			maxN = max(maxN, f.n)
		}
	}
	sort.Slice(list, func(i, j int) bool { return list[i].n < list[j].n })
	ft := loadHeatFonts()
	for _, f := range list {
		ax, ay := p.px(float32(f.ax/float64(f.n)), float32(f.ay/float64(f.n)))
		bx, by := p.px(float32(f.bx/float64(f.n)), float32(f.by/float64(f.n)))
		w := 2 + 14*math.Sqrt(float64(f.n)/float64(maxN))
		L := math.Hypot(bx-ax, by-ay)
		if L < w*1.6 {
			r := w * 0.9
			for dy := -int(r) - 3; dy <= int(r)+3; dy++ {
				for dx := -int(r) - 3; dx <= int(r)+3; dx++ {
					d := math.Hypot(float64(dx), float64(dy))
					switch {
					case d <= r-2.5:
						p.c.blend(int(bx)+dx, int(by)+dy, f.vc, 0.25)
					case d <= r:
						p.c.blend(int(bx)+dx, int(by)+dy, f.vc, 0.95)
					case d <= r+1.5:
						p.c.blend(int(bx)+dx, int(by)+dy, cBg, 0.6)
					}
				}
			}
			continue
		}
		ux, uy := (bx-ax)/L, (by-ay)/L
		head := math.Max(8, w*1.4)
		ex, ey := bx-ux*head, by-uy*head
		mask := map[[2]int]float64{}
		steps := int(math.Hypot(ex-ax, ey-ay)) + 1
		rr := w / 2
		for i := 0; i <= steps; i++ {
			t := float64(i) / float64(steps)
			cx, cy := ax+(ex-ax)*t, ay+(ey-ay)*t
			for dy := -int(rr) - 1; dy <= int(rr)+1; dy++ {
				for dx := -int(rr) - 1; dx <= int(rr)+1; dx++ {
					if math.Hypot(float64(dx), float64(dy)) <= rr {
						q := [2]int{int(cx) + dx, int(cy) + dy}
						if _, ok := mask[q]; !ok {
							mask[q] = t
						}
					}
				}
			}
		}
		px, py := -uy, ux
		hw := math.Max(7, w*1.1)
		for i := 0.0; i <= head; i += 0.5 {
			half := hw * (1 - i/head)
			cx, cy := ex+ux*i, ey+uy*i
			for s := -half; s <= half; s += 0.5 {
				mask[[2]int{int(cx + px*s), int(cy + py*s)}] = 1
			}
		}
		halo := map[[2]int]bool{}
		for q := range mask {
			for dy := -2; dy <= 2; dy++ {
				for dx := -2; dx <= 2; dx++ {
					h := [2]int{q[0] + dx, q[1] + dy}
					if _, in := mask[h]; !in {
						halo[h] = true
					}
				}
			}
		}
		for q := range halo {
			p.c.blend(q[0], q[1], cBg, 0.55)
		}
		for q, t := range mask {
			p.c.blend(q[0], q[1], mix(f.kc, f.vc, t), 0.92)
		}
		if f.n >= maxN/3 {
			lbl := fmt.Sprint(f.n)
			mx, my := (ax+ex)/2, (ay+ey)/2
			lw := textWidth(ft.zone, lbl)
			for y := int(my) - 9; y <= int(my)+6; y++ {
				for x := int(mx) - lw/2 - 4; x <= int(mx)+lw/2+4; x++ {
					p.c.blend(x, y, cBg, 0.85)
				}
			}
			p.c.text(ft.zone, cInk, int(mx)-lw/2, int(my)+3, lbl)
		}
	}
	return shown
}

// densest is the most events within 200 units (~5 m) of any one of them.
func densest(points [][2]float32) int {
	best := 0
	// A grid keeps this near linear for large counts.
	const cell = 200
	grid := map[[2]int][]int{}
	for i, p := range points {
		k := [2]int{int(math.Floor(float64(p[0]) / cell)), int(math.Floor(float64(p[1]) / cell))}
		grid[k] = append(grid[k], i)
	}
	for _, p := range points {
		k := [2]int{int(math.Floor(float64(p[0]) / cell)), int(math.Floor(float64(p[1]) / cell))}
		n := 0
		for dy := -1; dy <= 1; dy++ {
			for dx := -1; dx <= 1; dx++ {
				for _, j := range grid[[2]int{k[0] + dx, k[1] + dy}] {
					q := points[j]
					if math.Hypot(float64(p[0]-q[0]), float64(p[1]-q[1])) <= cell {
						n++
					}
				}
			}
		}
		best = max(best, n)
	}
	return best
}

func positions(events []*heatEvent, show heatShow) [][2]float32 {
	out := make([][2]float32, len(events))
	for i, e := range events {
		x, y := show.pos(e)
		out[i] = [2]float32{x, y}
	}
	return out
}

// legendItem is one entry of the legend, drawn by draw at (x, y) and w wide.
type legendItem struct {
	w    int
	draw func(c *canvas, x, y int)
}

func textItem(f font.Face, col color.RGBA, s string) legendItem {
	return legendItem{textWidth(f, s), func(c *canvas, x, y int) { c.text(f, col, x, y+4, s) }}
}

func swatchItem(label string, draw func(c *canvas, x, y int)) legendItem {
	ft := loadHeatFonts()
	return legendItem{30 + textWidth(ft.small, label), func(c *canvas, x, y int) {
		draw(c, x+10, y-1)
		c.text(ft.small, cMuted, x+26, y+4, label)
	}}
}

func barItem(label string, ramp []color.RGBA, note string) legendItem {
	ft := loadHeatFonts()
	lw := textWidth(ft.small, label)
	return legendItem{lw + 12 + 160 + 16 + textWidth(ft.small, note), func(c *canvas, x, y int) {
		c.text(ft.small, cMuted, x, y+4, label)
		bx := x + lw + 12
		for i := 0; i < 160; i++ {
			tt, a := heatAlpha(float64(i) / 159)
			for j := -6; j <= 6; j++ {
				c.img.SetRGBA(bx+i, y+j-1, mix(cLegendBg, rampAt(ramp, tt), a))
			}
		}
		c.text(ft.small, cMuted, bx, y+22, "fewer")
		c.text(ft.small, cMuted, bx+160-textWidth(ft.small, "more"), y+22, "more")
		c.text(ft.small, cMuted, bx+176, y+4, note)
	}}
}

// layoutLegend places items left to right, wrapping, and returns the rows'
// height.
func layoutLegend(items []legendItem, width int) [][]legendItem {
	var rows [][]legendItem
	var row []legendItem
	used := 0
	for _, it := range items {
		if len(row) > 0 && used+28+it.w > width {
			rows = append(rows, row)
			row, used = nil, 0
		}
		if len(row) > 0 {
			used += 28
		}
		row = append(row, it)
		used += it.w
	}
	if len(row) > 0 {
		rows = append(rows, row)
	}
	return rows
}

func drawLegend(c *canvas, rows [][]legendItem, x0, y0 int) {
	y := y0
	for _, row := range rows {
		x := x0
		for _, it := range row {
			it.draw(c, x, y)
			x += it.w + 28
		}
		y += 40
	}
}

// renderHeatmap draws one image.
func renderHeatmap(d *heatData, st heatState) ([]byte, error) {
	if len(d.Areas) == 0 || d.MaxX <= d.MinX || d.MaxY <= d.MinY {
		return nil, fmt.Errorf("no floor plan for %s", d.Map)
	}
	switch st.View {
	case viewCompare:
		return renderCompare(d, st)
	case viewDifference:
		return renderDifference(d, st)
	}
	ft := loadHeatFonts()
	mw := mapWidth(d, heatMapW)
	width := mw + 2*heatPad
	events := d.selected(st, st.Show)
	points := positions(events, st.Show)

	// Legend first: its rows decide the canvas height.
	var items []legendItem
	items = append(items, barItem(st.Show.label(), st.Show.ramp(), fmt.Sprintf("densest: %d within 5 m", densest(points))))
	deaths := d.selected(st, showPlayerDeaths)
	rings := st.Rings && st.Show != showPlayerDeaths && st.Show != showDamageTaken
	if rings {
		items = append(items, swatchItem("Player death", func(c *canvas, x, y int) { c.ring(float64(x), float64(y), cCyan) }))
	}
	contours := st.Contours && st.Show.botSide()
	if contours {
		items = append(items, swatchItem("Player deaths, outlined", func(c *canvas, x, y int) {
			for i := -8; i <= 8; i++ {
				c.img.SetRGBA(x+i, y, cCyan)
				c.img.SetRGBA(x+i, y+1, cCyan)
			}
		}))
	}
	lines := st.Lines && st.Show.hasLines()
	asFlows := false
	if lines {
		n := 0
		for _, e := range events {
			if e.HasK {
				n++
			}
		}
		asFlows = n > lineLimit
		label := "Killer to victim"
		if asFlows {
			label = fmt.Sprintf("Main flows (%d+ kills, ~20 m areas)", flowMin)
		}
		items = append(items, swatchItem(label, func(c *canvas, x, y int) {
			for i := -9; i <= 9; i++ {
				col := mix(cCyan, cOrange, float64(i+9)/18)
				c.img.SetRGBA(x+i, y, col)
				c.img.SetRGBA(x+i, y+1, col)
			}
		}))
	}
	if st.Obj && len(d.Objectives) > 0 {
		objLabel, cacheLabel := "Objective, in order", "Cache"
		if d.Candidates {
			objLabel, cacheLabel = "Possible objective", "Possible cache"
		}
		hasCapture := false
		for _, o := range d.Objectives {
			hasCapture = hasCapture || !o.Cache
		}
		if hasCapture {
			items = append(items, swatchItem(objLabel, func(c *canvas, x, y int) { c.badge(ft.zone, x, y, false, "A", 8) }))
		}
		for _, o := range d.Objectives {
			if o.Cache {
				items = append(items, swatchItem(cacheLabel, func(c *canvas, x, y int) { c.badge(ft.zone, x, y, true, "C", 8) }))
				break
			}
		}
	}
	if st.Spawn && len(d.Zones) > 0 {
		items = append(items, swatchItem("Spawn zone (resupply), while attacking", func(c *canvas, x, y int) {
			for i := -9; i <= 9; i++ {
				for _, dy := range []int{-6, 6} {
					if ((i+9)/3)%2 == 0 {
						c.img.SetRGBA(x+i, y+dy, cViolet)
					}
				}
			}
			for j := -6; j <= 6; j++ {
				for _, dx := range []int{-9, 9} {
					if ((j+6)/3)%2 == 0 {
						c.img.SetRGBA(x+dx, y+j, cViolet)
					}
				}
			}
		}))
	}
	items = append(items, textItem(ft.small, cMuted, "Floor plan from the nav mesh; lighter = higher"))
	rows := layoutLegend(items, width-2*heatPad)

	p0 := newPanel(nil, d, heatPad, heatTop, mw)
	height := heatTop + p0.h + 20 + 40*len(rows)
	c := newCanvas(width, height)
	p := newPanel(c, d, heatPad, heatTop, mw)

	c.text(ft.title, cInk, heatPad, 34, d.Map+" · "+st.Show.title())
	c.text(ft.sub, cMuted, heatPad, 58, subtitle(d, st, len(events)))

	p.floor(d, 0)
	p.heat(p.field(points, heatSigma), st.Show.ramp())
	if contours {
		p.contours(p.field(positions(deaths, showPlayerDeaths), 250), cCyan)
	}
	p.objectives(d, st.Spawn, st, false)
	if lines {
		p.lines(events)
	}
	if rings {
		for _, e := range deaths {
			x, y := p.px(e.VX, e.VY)
			c.ring(x, y, cCyan)
		}
	}
	if st.Obj {
		// Badges on top of everything else.
		p.objectives(d, false, st, false)
	}
	drawLegend(c, rows, heatPad, heatTop+p.h+30)
	return encodePNG(c)
}

func subtitle(d *heatData, st heatState, n int) string {
	var parts []string
	parts = append(parts, fmt.Sprintf("%d %s", n, eventNoun(st.Show, n)))
	if st.Phase != "" {
		parts = append(parts, phaseLabel(st.Phase))
	}
	if d.Filter != "" {
		parts = append(parts, d.Filter)
	}
	parts = append(parts, d.Mode, windowLabel(d))
	return strings.Join(parts, " · ")
}

func eventNoun(s heatShow, n int) string {
	one, many := "kill", "kills"
	switch s {
	case showPlayerDeaths, showBotsDiedOther:
		one, many = "death", "deaths"
	case showDamageTaken:
		one, many = "death or hit", "deaths and hits"
	case showExplosions:
		one, many = "explosion", "explosions"
	}
	if n == 1 {
		return one
	}
	return many
}

func phaseLabel(p string) string {
	if p == "!" {
		return "counterattacks"
	}
	return "attacking " + p
}

func windowLabel(d *heatData) string {
	if d.From.IsZero() || d.From.Year() < 2000 {
		return "all time, " + d.Server
	}
	return fmt.Sprintf("%s to %s UTC, %s", d.From.Format("2 Jan 2006"), d.To.Add(-1).Format("2 Jan 2006"), d.Server)
}

func renderCompare(d *heatData, st heatState) ([]byte, error) {
	ft := loadHeatFonts()
	other := st.Compare
	if other == "" || other == st.Show {
		other = showPlayerDeaths
		if st.Show == showPlayerDeaths {
			other = showBotsKilled
		}
	}
	const gap = 24
	pw := mapWidth(d, 620)
	width := 2*pw + gap + 2*heatPad
	a, b := d.selected(st, st.Show), d.selected(st, other)
	items := []legendItem{
		barItem(st.Show.label(), st.Show.ramp(), ""),
		barItem(other.label(), other.ramp(), ""),
		textItem(ft.small, cMuted, "Each panel scaled to its own peak"),
	}
	rows := layoutLegend(items, width-2*heatPad)
	p0 := newPanel(nil, d, 0, 0, pw)
	height := heatTop + 28 + p0.h + 20 + 40*len(rows)
	c := newCanvas(width, height)
	c.text(ft.title, cInk, heatPad, 34, d.Map+" · "+strings.ToLower(st.Show.label())+" vs "+strings.ToLower(other.label()))
	parts := []string{fmt.Sprintf("%d %s, %d %s", len(a), eventNoun(st.Show, len(a)), len(b), eventNoun(other, len(b)))}
	if st.Phase != "" {
		parts = append(parts, phaseLabel(st.Phase))
	}
	if d.Filter != "" {
		parts = append(parts, d.Filter)
	}
	parts = append(parts, d.Mode, windowLabel(d))
	c.text(ft.sub, cMuted, heatPad, 58, strings.Join(parts, " · "))
	var p panel
	for i, s := range []heatShow{st.Show, other} {
		p = newPanel(c, d, heatPad+i*(pw+gap), heatTop+28, pw)
		c.text(ft.panel, cInk, p.ox, heatTop+16, s.label())
		p.floor(d, 0)
		ev := a
		if i == 1 {
			ev = b
		}
		p.heat(p.field(positions(ev, s), heatSigma), s.ramp())
		p.objectives(d, st.Spawn, st, true)
	}
	drawLegend(c, rows, heatPad, heatTop+28+p.h+30)
	return encodePNG(c)
}

// renderDifference shades where players die more (cyan) or less (orange)
// than the map-wide ratio of player deaths to bots killed predicts. Areas with
// few events fade out.
func renderDifference(d *heatData, st heatState) ([]byte, error) {
	ft := loadHeatFonts()
	mw := mapWidth(d, heatMapW)
	width := mw + 2*heatPad
	deaths, kills := d.selected(st, showPlayerDeaths), d.selected(st, showBotsKilled)
	diverge := legendItem{w: 0}
	label := textWidth(ft.small, "Players die") + 12
	diverge.w = label + 380
	diverge.draw = func(c *canvas, x, y int) {
		c.text(ft.small, cMuted, x, y+4, "Players die")
		bx := x + label
		for i := 0; i < 380; i++ {
			t := float64(i)/379*2 - 1
			col := mix(cGrey, cCyan, t)
			if t < 0 {
				col = mix(cGrey, cOrange, -t)
			}
			for j := -6; j <= 6; j++ {
				c.img.SetRGBA(bx+i, y+j-1, mix(cLegendBg, col, 0.35+0.55*math.Abs(t)))
			}
		}
		c.text(ft.small, cMuted, bx, y+22, "less than their share")
		mid := "as expected"
		c.text(ft.small, cMuted, bx+190-textWidth(ft.small, mid)/2, y+22, mid)
		more := "more (2.8x or over)"
		c.text(ft.small, cMuted, bx+380-textWidth(ft.small, more), y+22, more)
	}
	items := []legendItem{diverge, textItem(ft.small, cMuted, "Share = player deaths per bot killed, map-wide; faint where there are few events")}
	rows := layoutLegend(items, width-2*heatPad)
	p0 := newPanel(nil, d, 0, 0, mw)
	height := heatTop + p0.h + 20 + 40*len(rows)
	c := newCanvas(width, height)
	p := newPanel(c, d, heatPad, heatTop, mw)
	c.text(ft.title, cInk, heatPad, 34, d.Map+" · where players lose their fights")
	parts := []string{fmt.Sprintf("%d player deaths, %d bots killed", len(deaths), len(kills))}
	if st.Phase != "" {
		parts = append(parts, phaseLabel(st.Phase))
	}
	if d.Filter != "" {
		parts = append(parts, d.Filter)
	}
	parts = append(parts, d.Mode, windowLabel(d))
	c.text(ft.sub, cMuted, heatPad, 58, strings.Join(parts, " · "))
	p.floor(d, 0)
	if len(deaths) > 0 && len(kills) > 0 {
		fp := p.field(positions(deaths, showPlayerDeaths), 300)
		fb := p.field(positions(kills, showBotsKilled), 300)
		share := float64(len(deaths)) / float64(len(kills))
		for y := p.oy; y < p.oy+p.h; y++ {
			for x := p.ox; x < p.ox+p.w; x++ {
				obs, exp := fp.at(p, x, y), fb.at(p, x, y)*share
				evidence := obs + exp
				if evidence < 0.4 {
					continue
				}
				t := math.Max(-1, math.Min(1, math.Log2((obs+1)/(exp+1))/1.5))
				col := mix(cGrey, cCyan, t)
				if t < 0 {
					col = mix(cGrey, cOrange, -t)
				}
				c.blend(x, y, col, math.Min(1, evidence/3)*(0.35+0.55*math.Abs(t)))
			}
		}
	}
	p.objectives(d, st.Spawn, st, false)
	drawLegend(c, rows, heatPad, heatTop+p.h+30)
	return encodePNG(c)
}

func encodePNG(c *canvas) ([]byte, error) {
	var buf bytes.Buffer
	enc := png.Encoder{CompressionLevel: png.BestSpeed}
	if err := enc.Encode(&buf, c.img); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}
