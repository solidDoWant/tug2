package main

import (
	"fmt"
	"math"
	"math/rand/v2"
	"slices"
	"strings"
)

// The model behind suggest_loadout's picks, from loadoutStats.
//
// Weapons and gear: a ridge regression of each life's lifts (minus 1) on the
// items it carried, fitted for all items together, so an item carried
// alongside a good one doesn't take its credit. It is fitted scope by scope,
// broad to narrow (mode, class, class on maps of one range, class on one map):
// each scope's coefficients are pulled toward the scope above's by
// ridgeLambda lives' worth, and each scope's own data is only the lives
// outside the next, narrower scope (every sum subtracts), so no life counts
// twice. An item with fewer than minStatPlayers players in a scope keeps the
// scope above's coefficient there.
//
// Attachments: for each weapon, how lives with the attachment on it went
// against all lives with that weapon, shrunk the same way.
//
// Each coefficient also gets a variance, so picks can be drawn by Thompson
// sampling: each suggestion is the best loadout under one draw of every
// item's effect from its uncertainty. A well-measured item stays where it is;
// an untested one is sometimes tried, which is how it gets measured.

// ridgeLambda is how many lives' worth the scope above counts for.
const ridgeLambda = 30.0

// itemModel is one chain's fitted coefficients: each item's effect on each
// lift (0 = none) and its variance.
type itemModel struct {
	Beta     map[string][nMetrics]float64
	Var      map[string][nMetrics]float64
	PriorVar [nMetrics]float64
}

func chainKey(chain []statKey, lambda float64) string {
	var b strings.Builder
	for _, k := range chain {
		fmt.Fprintf(&b, "%s|%s|%s;", k.Class, k.Range, k.Map)
	}
	fmt.Fprintf(&b, "%g", lambda)
	return b.String()
}

// usableChain is the chain's scopes that have enough players to learn from.
func (s *loadoutStats) usableChain(chain []statKey) []statKey {
	var out []statKey
	for _, k := range chain {
		if t := s.get(k).Totals; t.Players >= minStatPlayers && t.W > 0 {
			out = append(out, k)
		}
	}
	return out
}

// model fits (or returns the cached fit for) one chain.
func (s *loadoutStats) model(chain []statKey, lambda float64) *itemModel {
	key := chainKey(chain, lambda)
	s.mu.Lock()
	defer s.mu.Unlock()
	if m := s.models[key]; m != nil {
		return m
	}
	m := fitItemModel(s, s.usableChain(chain), lambda)
	s.models[key] = m
	return m
}

// residualVariance is the spread of single lives' lifts in a scope, which
// sets how uncertain an estimate from so many lives is. It has a floor: a
// few similar lives say little about how much lives vary.
func residualVariance(t lifeStat) (out [nMetrics]float64) {
	const floor, guess = 0.05, 0.25 // a guess for no data: lifts mostly within 0.5..1.5
	for m := range nMetrics {
		out[m] = guess
		if t.W > 0 {
			out[m] = max(t.Q[m]/t.W, floor)
		}
	}
	return out
}

func fitItemModel(st *loadoutStats, levels []statKey, lambda float64) *itemModel {
	m := &itemModel{Beta: map[string][nMetrics]float64{}, Var: map[string][nMetrics]float64{}}
	sigma := residualVariance(lifeStat{})
	for li, k := range levels {
		sc := st.get(k)
		var child *scopeStats
		if li+1 < len(levels) {
			child = st.get(levels[li+1])
		}
		sigma = residualVariance(sc.Totals)

		// The items this scope can say something about, and their own sums.
		own := map[string]lifeStat{}
		var elig []string
		for name, s := range sc.Items {
			o := s
			if child != nil {
				o = s.minus(child.Items[name])
			}
			own[name] = o
			if s.Players >= minStatPlayers && o.W > 1e-9 {
				elig = append(elig, name)
			}
		}
		if len(elig) == 0 {
			continue
		}
		slices.Sort(elig)
		idx := map[string]int{}
		for i, name := range elig {
			idx[name] = i
		}
		// The last column is an intercept, barely penalised: effects are
		// against an average life in the scope, so an item every life carries
		// doesn't take the scope's baseline as its effect.
		n := len(elig) + 1
		ic := n - 1
		a := make([]float64, n*n)
		b := make([][nMetrics]float64, n)
		for i, name := range elig {
			o := own[name]
			a[i*n+i] = o.W + lambda
			a[i*n+ic], a[ic*n+i] = o.W, o.W
			prior := m.Beta[name]
			for mm := range nMetrics {
				b[i][mm] = (o.Y[mm] - o.W) + lambda*prior[mm]
			}
		}
		totals := sc.Totals
		if child != nil {
			totals = totals.minus(child.Totals)
		}
		a[ic*n+ic] = totals.W + 1e-3
		for mm := range nMetrics {
			b[ic][mm] = totals.Y[mm] - totals.W
		}
		// Items this scope can't say anything about keep the scope above's
		// coefficient, so their lives' part of the intercept moves right.
		for name, o := range own {
			if _, ok := idx[name]; ok || o.W <= 1e-9 {
				continue
			}
			pb := m.Beta[name]
			for mm := range nMetrics {
				b[ic][mm] -= o.W * pb[mm]
			}
		}
		for p, w := range sc.Pairs {
			if child != nil {
				w -= child.Pairs[p]
			}
			if w <= 1e-9 {
				continue
			}
			i, iok := idx[p.A]
			j, jok := idx[p.B]
			switch {
			case iok && jok:
				a[i*n+j] += w
				a[j*n+i] += w
			case iok: // B keeps the scope above's coefficient: move it to the right.
				pb := m.Beta[p.B]
				for mm := range nMetrics {
					b[i][mm] -= w * pb[mm]
				}
			case jok:
				pa := m.Beta[p.A]
				for mm := range nMetrics {
					b[j][mm] -= w * pa[mm]
				}
			}
		}
		l, ok := cholesky(a, n)
		if !ok {
			continue // can't happen with lambda > 0; leave the scope above's fit
		}
		for mm := range nMetrics {
			col := make([]float64, n)
			for i := range n {
				col[i] = b[i][mm]
			}
			x := choleskySolve(l, n, col)
			for i, name := range elig {
				beta := m.Beta[name]
				beta[mm] = x[i]
				m.Beta[name] = beta
			}
		}
		inv := choleskyInverseDiag(l, n)
		for i, name := range elig {
			var v [nMetrics]float64
			for mm := range nMetrics {
				v[mm] = sigma[mm] * inv[i]
			}
			m.Var[name] = v
		}
	}
	for mm := range nMetrics {
		m.PriorVar[mm] = sigma[mm] / lambda
	}
	return m
}

// cholesky factors the symmetric positive definite n x n matrix a (row-major)
// as L L^T, returning L.
func cholesky(a []float64, n int) ([]float64, bool) {
	l := make([]float64, n*n)
	for i := range n {
		for j := 0; j <= i; j++ {
			sum := a[i*n+j]
			for k := range j {
				sum -= l[i*n+k] * l[j*n+k]
			}
			if i == j {
				if sum <= 0 {
					return nil, false
				}
				l[i*n+i] = math.Sqrt(sum)
			} else {
				l[i*n+j] = sum / l[j*n+j]
			}
		}
	}
	return l, true
}

func choleskySolve(l []float64, n int, b []float64) []float64 {
	y := make([]float64, n)
	for i := range n {
		sum := b[i]
		for k := range i {
			sum -= l[i*n+k] * y[k]
		}
		y[i] = sum / l[i*n+i]
	}
	x := make([]float64, n)
	for i := n - 1; i >= 0; i-- {
		sum := y[i]
		for k := i + 1; k < n; k++ {
			sum -= l[k*n+i] * x[k]
		}
		x[i] = sum / l[i*n+i]
	}
	return x
}

// choleskyInverseDiag is the diagonal of (L L^T)^-1.
func choleskyInverseDiag(l []float64, n int) []float64 {
	out := make([]float64, n)
	e := make([]float64, n)
	for i := range n {
		clear(e)
		e[i] = 1
		out[i] = choleskySolve(l, n, e)[i]
	}
	return out
}

// marginal is a chain's shrunk mean lifts for the lives get picks out (for
// attachments), starting from prior, with the narrowest scope with enough
// players and its total weight there.
func marginal(levels []statKey, get func(statKey) lifeStat, prior [nMetrics]float64, lambda float64) (post [nMetrics]float64, at statKey, st lifeStat, ok bool) {
	post = prior
	var keys []statKey
	var data []lifeStat
	for _, k := range levels {
		if v := get(k); v.Players >= minStatPlayers && v.W > 0 {
			keys, data = append(keys, k), append(data, v)
		}
	}
	for i, v := range data {
		own := v
		if i+1 < len(data) {
			own = v.minus(data[i+1])
		}
		if own.W > 1e-9 {
			for m := range nMetrics {
				post[m] = (own.Y[m] + lambda*post[m]) / (own.W + lambda)
			}
		}
	}
	if len(data) == 0 {
		return post, statKey{}, lifeStat{}, false
	}
	return post, keys[len(keys)-1], data[len(data)-1], true
}

// ---------------------------------------------------------------------------
// Scoring
// ---------------------------------------------------------------------------

// How suggest_loadout weighs items.
var (
	loadoutPicks   = []string{"best", "popular", "underrated", "random"}
	loadoutFocuses = []string{"balanced", "kills", "survival", "damage", "objectives", "teamwork"}
	// loadoutVariety scales the Thompson draws.
	loadoutVariety = map[string]float64{"low": 0.25, "normal": 0.6, "high": 1.2}
	loadoutRanges  = []string{"close", "medium", "long"}
)

// focusWeights is how much each lift counts. balanced depends on the class:
// a medic is there to revive and heal.
func focusWeights(focus, classID string) (w [nMetrics]float64) {
	switch focus {
	case "kills":
		w[mKills] = 1
	case "survival":
		w[mSurvival] = 1
	case "damage":
		w[mDamage] = 1
	case "objectives":
		w[mObjectives] = 1
	case "teamwork":
		w[mTeamwork] = 1
	default:
		if strings.Contains(strings.ToLower(classID), "medic") {
			w = [nMetrics]float64{mKills: 0.15, mSurvival: 0.25, mDamage: 0.05, mObjectives: 0.15, mTeamwork: 0.4, mTeamKills: -0.15}
		} else {
			w = [nMetrics]float64{mKills: 0.3, mSurvival: 0.25, mDamage: 0.1, mObjectives: 0.25, mTeamwork: 0.1, mTeamKills: -0.15}
		}
	}
	return w
}

// popScale brings popularity (log share ratios, a few units) to the scale of
// performance (lift changes, tenths).
const popScale = 0.15

// costWeight is how much of a score spending the whole budget is worth, when
// the budget is the point (a budget below the starting supply, or a cheap
// build): equal items, the cheaper one wins.
const costWeight = 0.3

// itemEvidence is what the model may say about an item: the raw numbers of
// the narrowest scope with enough players, and the model's estimate.
type itemEvidence struct {
	Scope    string            `json:"scope"`
	Lives    int               `json:"lives"`
	Players  int               `json:"players"`
	VsAvg    map[string]string `json:"vs_their_average"`
	Estimate string            `json:"estimated_effect"`
	UsedIn   string            `json:"used_in,omitempty"`
}

type itemScore struct {
	mean, sd float64
	evidence *itemEvidence
}

// loadoutScorer scores items for one class, scope chain, pick and focus.
type loadoutScorer struct {
	stats        *loadoutStats
	chain        []statKey // broad to narrow, as asked
	levels       []statKey // the chain's scopes with enough players
	model        *itemModel
	pick, focus  string
	weights      [nMetrics]float64
	variety      float64
	costPerPoint float64 // score per supply point; 0 when cost doesn't matter
	className    string
	mapName      string
	optionCounts map[string]int // "weapon/<slot>" or "gear/<slot>" -> items offered
	upgradeSlots map[string]int // weapon "/" upgrade slot -> upgrades offered
	m            *loadoutMode
	cache        map[string]itemScore

	// The current Thompson draw: an offset per item, drawn when first needed.
	drawRng *rand.Rand
	draw    map[string]float64
}

type scorerOptions struct {
	mapName, rangeBand string
	pick, focus        string
	variety            float64
	budget             int
	costMatters        bool
}

func newLoadoutScorer(stats *loadoutStats, m *loadoutMode, c *loadoutClass, o scorerOptions) *loadoutScorer {
	s := &loadoutScorer{stats: stats, pick: o.pick, focus: o.focus, variety: o.variety, className: c.Name, mapName: o.mapName,
		weights: focusWeights(o.focus, c.ID), optionCounts: map[string]int{}, upgradeSlots: map[string]int{}, m: m, cache: map[string]itemScore{}}
	if o.costMatters && o.budget > 0 {
		s.costPerPoint = costWeight / float64(o.budget)
	}
	class := strings.ToLower(c.ID)
	s.chain = []statKey{{}, {Class: class}}
	band := o.rangeBand
	if o.mapName != "" {
		band = "unknown"
		if info, ok := stats.Maps[o.mapName]; ok {
			band = info.Range
		}
	}
	if band != "" && band != "unknown" {
		s.chain = append(s.chain, statKey{Class: class, Range: band})
	}
	if o.mapName != "" {
		s.chain = append(s.chain, statKey{Class: class, Range: band, Map: o.mapName})
	}
	s.levels = stats.usableChain(s.chain)
	s.model = stats.model(s.chain, ridgeLambda)
	items := m.items
	for id, w := range items.Weapons {
		if unlocked(c, id, w.Restricted) {
			s.optionCounts["weapon/"+weaponSlotOf(w)]++
		}
	}
	for id, g := range items.Gear {
		if unlocked(c, id, g.Restricted) {
			s.optionCounts["gear/"+g.Slot]++
		}
	}
	for id, u := range items.Upgrades {
		if unlocked(c, id, u.Restricted) {
			for _, w := range u.Weapons {
				s.upgradeSlots[w+"/"+u.Slot]++
			}
		}
	}
	return s
}

func (s *loadoutScorer) scopeName(k statKey) string {
	switch {
	case k.Map != "":
		return s.className + " on " + k.Map
	case k.Range != "":
		return s.className + " on " + k.Range + "-range maps"
	case k.Class != "":
		return s.className
	}
	return "all classes in " + s.m.Mode
}

// popularity is log(share / even share) for one of n options; 0 without data.
func popularity(weight, total float64, n int) float64 {
	if n <= 0 || total <= 0 {
		return 0
	}
	return math.Log(float64(n) * (weight + 1) / (total + float64(n)))
}

// popularityScope is the narrowest usable scope whose lives (from total)
// say what's carried there.
func (s *loadoutScorer) popularityScope(total func(statKey) lifeStat) (statKey, float64, bool) {
	for i := len(s.levels) - 1; i >= 0; i-- {
		if t := total(s.levels[i]); t.Players >= minStatPlayers && t.W > 0 {
			return s.levels[i], t.W, true
		}
	}
	return statKey{}, 0, false
}

func (s *loadoutScorer) composite(v [nMetrics]float64) float64 {
	sum := 0.0
	for m := range nMetrics {
		sum += s.weights[m] * v[m]
	}
	return sum
}

func (s *loadoutScorer) compositeSD(v [nMetrics]float64) float64 {
	sum := 0.0
	for m := range nMetrics {
		sum += s.weights[m] * s.weights[m] * v[m]
	}
	return math.Sqrt(sum)
}

// combine turns performance, its uncertainty and popularity into a score.
// Popularity is bounded: for best it only breaks near-ties, and an item
// nobody has tried yet isn't buried by it.
func (s *loadoutScorer) combine(perf, sd, pop float64) (float64, float64) {
	pop = popScale * max(-2, min(2, pop))
	switch s.pick {
	case "popular":
		return pop, 0.05
	case "underrated":
		// Popular items lose; rare ones don't gain just for being rare.
		return perf - 0.5*max(pop, 0), sd
	case "random":
		return 0, 0
	}
	return perf + 0.25*pop, sd
}

func pct(x float64) string { return fmt.Sprintf("%+.0f%%", (x-1)*100) }

func (s *loadoutScorer) evidence(at statKey, st lifeStat, estimate float64, used string) *itemEvidence {
	mean := st.mean()
	vs := map[string]string{}
	for m := range nMetrics {
		if m == mTeamKills && mean[m] < 1.5 {
			continue // only worth saying when it's bad
		}
		vs[metricNames[m]] = pct(mean[m])
	}
	return &itemEvidence{Scope: s.scopeName(at), Lives: st.Lives, Players: st.Players, VsAvg: vs,
		Estimate: fmt.Sprintf("%+.0f%%", estimate*100), UsedIn: used}
}

// item scores a weapon or gear item; slot is "weapon/<slot>" or "gear/<slot>".
func (s *loadoutScorer) item(id, slot string) itemScore {
	if s == nil || s.stats == nil {
		return itemScore{}
	}
	key := "i/" + id
	if v, ok := s.cache[key]; ok {
		return v
	}
	name := strings.ToLower(id)
	beta, known := s.model.Beta[name]
	vars := s.model.PriorVar
	if v, ok := s.model.Var[name]; ok {
		vars = v
	}
	perf := s.composite(beta)
	pop := 0.0
	if pk, total, found := s.popularityScope(func(k statKey) lifeStat { return s.stats.get(k).Totals }); found {
		pop = popularity(s.stats.get(pk).Items[name].W, total, s.optionCounts[slot])
	}
	mean, sd := s.combine(perf, s.compositeSD(vars), pop)
	out := itemScore{mean: mean, sd: sd}
	if known {
		if at, st, ok := s.narrowest(func(k statKey) lifeStat { return s.stats.get(k).Items[name] }); ok {
			total := s.stats.get(at).Totals
			out.evidence = s.evidence(at, st, perf, fmt.Sprintf("%.0f%% of %s lives", 100*float64(st.Lives)/float64(max(total.Lives, 1)), s.scopeName(at)))
		}
	}
	s.cache[key] = out
	return out
}

// narrowest is the narrowest usable scope where get has enough players.
func (s *loadoutScorer) narrowest(get func(statKey) lifeStat) (statKey, lifeStat, bool) {
	for i := len(s.levels) - 1; i >= 0; i-- {
		if v := get(s.levels[i]); v.Players >= minStatPlayers && v.W > 0 {
			return s.levels[i], v, true
		}
	}
	return statKey{}, lifeStat{}, false
}

// upgrade scores an attachment on weapon: how its lives did against all of
// the weapon's lives.
func (s *loadoutScorer) upgrade(weapon, id, slot string) itemScore {
	if s == nil || s.stats == nil {
		return itemScore{}
	}
	key := "u/" + weapon + "/" + id
	if v, ok := s.cache[key]; ok {
		return v
	}
	w, u := strings.ToLower(weapon), strings.ToLower(id)
	ones := [nMetrics]float64{1, 1, 1, 1, 1, 1}
	base, _, _, _ := marginal(s.levels, func(k statKey) lifeStat { return s.stats.get(k).Items[w] }, ones, ridgeLambda)
	post, at, st, ok := marginal(s.levels, func(k statKey) lifeStat { return s.stats.get(k).Upgrades[upgradeKey{w, u}] }, base, ridgeLambda)
	var delta, vars [nMetrics]float64
	sigma := residualVariance(s.stats.get(at).Totals)
	for m := range nMetrics {
		delta[m] = post[m] - base[m]
		vars[m] = sigma[m] / (st.W + ridgeLambda)
	}
	perf := s.composite(delta)
	pop := 0.0
	if pk, total, found := s.popularityScope(func(k statKey) lifeStat { return s.stats.get(k).Items[w] }); found {
		pop = popularity(s.stats.get(pk).Upgrades[upgradeKey{w, u}].W, total, s.upgradeSlots[weapon+"/"+slot]+1)
	}
	mean, sd := s.combine(perf, s.compositeSD(vars), pop)
	out := itemScore{mean: mean, sd: sd}
	if ok {
		wl := s.stats.get(at).Items[w]
		out.evidence = s.evidence(at, st, perf, fmt.Sprintf("%.0f%% of lives with that weapon", 100*float64(st.Lives)/float64(max(wl.Lives, 1))))
	}
	s.cache[key] = out
	return out
}

// startDraw begins a new Thompson draw; endDraw goes back to the means.
func (s *loadoutScorer) startDraw(rng *rand.Rand) {
	if s == nil {
		return
	}
	s.drawRng, s.draw = rng, map[string]float64{}
}

func (s *loadoutScorer) endDraw() {
	if s != nil {
		s.drawRng, s.draw = nil, nil
	}
}

// value is an item's score under the current draw (or its mean), less what
// it costs when cost matters.
func (s *loadoutScorer) value(key string, v itemScore, cost int) float64 {
	x := v.mean - s.costPerPoint*float64(cost)
	if s.draw != nil && v.sd > 0 {
		off, ok := s.draw[key]
		if !ok {
			off = s.drawRng.NormFloat64() * v.sd * s.variety
			s.draw[key] = off
		}
		x += off
	}
	return x
}

func (s *loadoutScorer) itemValue(id, slot string, cost int) float64 {
	if s == nil || s.stats == nil {
		return 0
	}
	return s.value("i/"+id, s.item(id, slot), cost)
}

func (s *loadoutScorer) upgradeValue(weapon, id, slot string, cost int) float64 {
	if s == nil || s.stats == nil {
		return 0
	}
	return s.value("u/"+weapon+"/"+id, s.upgrade(weapon, id, slot), cost)
}

// active reports whether picks follow the scores.
func (s *loadoutScorer) active() bool {
	return s != nil && s.stats != nil && s.pick != "random"
}

// loadoutValue is the sum of a loadout's item values (under the current draw,
// if any), filling in each item's evidence as it goes.
func (s *loadoutScorer) loadoutValue(l *Loadout) float64 {
	total := 0.0
	for i := range l.Gear {
		g := &l.Gear[i]
		total += s.itemValue(g.ID, "gear/"+g.Slot, g.Cost)
		g.Stats = s.item(g.ID, "gear/"+g.Slot).evidence
	}
	for i := range l.Weapons {
		w := &l.Weapons[i]
		slot := "weapon/" + weaponSlotOf(s.m.items.Weapons[w.ID])
		total += s.itemValue(w.ID, slot, w.Cost)
		w.Stats = s.item(w.ID, slot).evidence
		for j := range w.Attachments {
			a := &w.Attachments[j]
			total += s.upgradeValue(w.ID, a.ID, a.Slot, a.Cost)
			a.Stats = s.upgrade(w.ID, a.ID, a.Slot).evidence
		}
	}
	return total
}

// expectedValue is loadoutValue at the means, without the draw.
func (s *loadoutScorer) expectedValue(l *Loadout) float64 {
	d, r := s.draw, s.drawRng
	s.draw, s.drawRng = nil, nil
	defer func() { s.draw, s.drawRng = d, r }()
	return s.loadoutValue(l)
}
