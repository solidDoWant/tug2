package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"sort"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/jackc/pgx/v5"
)

// The loadout backtest: does the model behind suggest_loadout predict
// anything? It fits the model on older lives and checks it against later ones
// it hasn't seen. For each later life it predicts how the loadout carried
// would do (the summed item and attachment effects for the life's class and
// map) and compares that with how the life actually went (its lifts against
// the player's own average). A model that's learning something ranks the
// later lives better than chance: a positive rank correlation, and better
// actual results in the top fifth of predictions than in the bottom. It also
// tries several settings, so ridgeLambda and loadoutHalfLifeDays can be
// chosen from data rather than guessed.
//
//	STATS_DB_URL=... discord-bot loadout-backtest -schema public -mode checkpoint
//
// It only reads, in a read-only transaction, but runs long queries: point it
// at a replica or run it off-peak on a big window.

type backtestLife struct {
	class, rangeBand, mapName string
	lift                      [nMetrics]float64
	items                     []string
	upgrades                  []upgradeKey
}

// loadoutBacktestLivesSelect is one row per life of the window.
const loadoutBacktestLivesSelect = `
SELECT s.class_template, s.range_band, s.map_name, s.lift,
       ARRAY(SELECT li.item FROM life_items li WHERE li.spawn_id = s.spawn_id),
       %s
FROM scored s`

func (d *PostgresStatsDB) backtestLives(ctx context.Context, schema string, w loadoutWindow, timeout time.Duration) ([]backtestLife, error) {
	var out []backtestLife
	err := d.inReadOnlyTxFor(ctx, schema, timeout, timeout+time.Minute, func(ctx context.Context, tx pgx.Tx) error {
		spawns, upgrades, err := loadoutTables(ctx, tx)
		if err != nil {
			return err
		}
		if !spawns {
			return errors.New("this schema has no spawn tables")
		}
		ups := `ARRAY[]::text[]`
		if upgrades {
			ups = `ARRAY(SELECT lu.weapon || '|' || lu.upgrade FROM life_upgrades lu WHERE lu.spawn_id = s.spawn_id)`
		}
		rows, err := tx.Query(ctx, loadoutLivesQuery(upgrades)+fmt.Sprintf(loadoutBacktestLivesSelect, ups), w.args()...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var l backtestLife
			var lift []float64
			var ups []string
			if err := rows.Scan(&l.class, &l.rangeBand, &l.mapName, &lift, &l.items, &ups); err != nil {
				return err
			}
			copy(l.lift[:], lift)
			for _, u := range ups {
				if w, a, ok := strings.Cut(u, "|"); ok {
					l.upgrades = append(l.upgrades, upgradeKey{w, a})
				}
			}
			out = append(out, l)
		}
		return rows.Err()
	})
	return out, err
}

// predictLife is the model's expected change in the focus's lifts for a life
// with these items: the performance part of suggest_loadout's scores, without
// popularity or cost.
func predictLife(st *loadoutStats, l backtestLife, focus string, lambda float64) float64 {
	chain := []statKey{{}, {Class: l.class}}
	if l.rangeBand != "" && l.rangeBand != "unknown" {
		chain = append(chain, statKey{Class: l.class, Range: l.rangeBand})
	}
	chain = append(chain, statKey{Class: l.class, Range: l.rangeBand, Map: l.mapName})
	levels := st.usableChain(chain)
	model := st.model(chain, lambda)
	weights := focusWeights(focus, l.class)
	comp := func(v [nMetrics]float64) float64 {
		sum := 0.0
		for m := range nMetrics {
			sum += weights[m] * v[m]
		}
		return sum
	}
	pred := 0.0
	for _, it := range l.items {
		pred += comp(model.Beta[it])
	}
	ones := [nMetrics]float64{1, 1, 1, 1, 1, 1}
	for _, u := range l.upgrades {
		base, _, _, _ := marginal(levels, func(k statKey) lifeStat { return st.get(k).Items[u.Weapon] }, ones, lambda)
		post, _, _, _ := marginal(levels, func(k statKey) lifeStat { return st.get(k).Upgrades[u] }, base, lambda)
		var d [nMetrics]float64
		for m := range nMetrics {
			d[m] = post[m] - base[m]
		}
		pred += comp(d)
	}
	return pred
}

func actualLife(l backtestLife, focus string) float64 {
	weights := focusWeights(focus, l.class)
	sum := 0.0
	for m := range nMetrics {
		sum += weights[m] * (l.lift[m] - 1)
	}
	return sum
}

// spearman is the rank correlation of x and y (ties get their mean rank).
func spearman(x, y []float64) float64 {
	rank := func(v []float64) []float64 {
		idx := make([]int, len(v))
		for i := range idx {
			idx[i] = i
		}
		sort.SliceStable(idx, func(a, b int) bool { return v[idx[a]] < v[idx[b]] })
		r := make([]float64, len(v))
		for i := 0; i < len(idx); {
			j := i
			for j+1 < len(idx) && v[idx[j+1]] == v[idx[i]] {
				j++
			}
			for k := i; k <= j; k++ {
				r[idx[k]] = float64(i+j)/2 + 1
			}
			i = j + 1
		}
		return r
	}
	rx, ry := rank(x), rank(y)
	n := float64(len(x))
	if n < 3 {
		return math.NaN()
	}
	var mx, my float64
	for i := range rx {
		mx += rx[i]
		my += ry[i]
	}
	mx, my = mx/n, my/n
	var sxy, sxx, syy float64
	for i := range rx {
		sxy += (rx[i] - mx) * (ry[i] - my)
		sxx += (rx[i] - mx) * (rx[i] - mx)
		syy += (ry[i] - my) * (ry[i] - my)
	}
	if sxx == 0 || syy == 0 {
		return 0
	}
	return sxy / math.Sqrt(sxx*syy)
}

// backtestResult is one setting's score.
type backtestResult struct {
	HalfLife, Lambda float64
	Lives            int
	Spearman         float64
	Quintiles        [5]float64 // mean actual change, lowest predictions first
}

func scoreBacktest(st *loadoutStats, lives []backtestLife, focus string, lambda, halfLife float64) backtestResult {
	pred := make([]float64, len(lives))
	act := make([]float64, len(lives))
	for i, l := range lives {
		pred[i] = predictLife(st, l, focus, lambda)
		act[i] = actualLife(l, focus)
	}
	r := backtestResult{HalfLife: halfLife, Lambda: lambda, Lives: len(lives), Spearman: spearman(pred, act)}
	idx := make([]int, len(lives))
	for i := range idx {
		idx[i] = i
	}
	sort.SliceStable(idx, func(a, b int) bool { return pred[idx[a]] < pred[idx[b]] })
	for q := range 5 {
		lo, hi := q*len(idx)/5, (q+1)*len(idx)/5
		sum := 0.0
		for _, i := range idx[lo:hi] {
			sum += act[i]
		}
		if hi > lo {
			r.Quintiles[q] = sum / float64(hi-lo)
		}
	}
	return r
}

func parseFloats(s string) ([]float64, error) {
	var out []float64
	for _, f := range strings.Split(s, ",") {
		v, err := strconv.ParseFloat(strings.TrimSpace(f), 64)
		if err != nil || v <= 0 {
			return nil, fmt.Errorf("bad number %q", f)
		}
		out = append(out, v)
	}
	return out, nil
}

// runLoadoutBacktest is the loadout-backtest command.
func runLoadoutBacktest(ctx context.Context, args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("loadout-backtest", flag.ContinueOnError)
	schema := fs.String("schema", "public", "the server's stats schema")
	mode := fs.String("mode", "checkpoint", "game mode")
	team := fs.String("team", "", "the players' team (default: security, or insurgents for survival)")
	focus := fs.String("focus", "balanced", "what counts as doing well: "+strings.Join(loadoutFocuses, ", "))
	trainDays := fs.Int("train-days", loadoutStatsDays, "days of lives to fit on")
	testDays := fs.Int("test-days", 21, "the most recent days, held out to test on")
	lambdas := fs.String("lambda", "5,10,30,100", "ridge strengths to try (lives' worth of the scope above)")
	halfLives := fs.String("half-life", "30,60,120", "recency half-lives to try, in days")
	version := fs.Int("theater-version", 0, "the theater version whose item definitions count as current (0: don't drop item history)")
	timeout := fs.Duration("timeout", 10*time.Minute, "query timeout")
	if err := fs.Parse(args); err != nil {
		return err
	}
	ls, err := parseFloats(*lambdas)
	if err != nil {
		return err
	}
	hs, err := parseFloats(*halfLives)
	if err != nil {
		return err
	}
	if *team == "" {
		*team = "security"
		if *mode == "survival" {
			*team = "insurgents"
		}
	}
	url := os.Getenv("STATS_DB_URL")
	if url == "" {
		return errors.New("STATS_DB_URL is not set")
	}
	db, err := NewPostgresStatsDB(url)
	if err != nil {
		return err
	}
	defer db.Close()

	now := time.Now()
	cut := now.AddDate(0, 0, -*testDays)
	test := loadoutWindow{Mode: *mode, Team: *team, From: cut, To: now, HalfLifeDays: 1e6, CurrentVersion: *version}
	lives, err := db.backtestLives(ctx, *schema, test, *timeout)
	if err != nil {
		return fmt.Errorf("reading the test lives: %w", err)
	}
	fmt.Fprintf(stdout, "%s %s, focus %s: fit on %s..%s, test on %d lives %s..%s\n\n", *schema, *mode, *focus,
		cut.AddDate(0, 0, -*trainDays).Format(time.DateOnly), cut.Format(time.DateOnly), len(lives), cut.Format(time.DateOnly), now.Format(time.DateOnly))
	tw := tabwriter.NewWriter(stdout, 0, 0, 2, ' ', tabwriter.AlignRight)
	fmt.Fprintln(tw, "half-life\tlambda\tspearman\tq1 (lowest)\tq2\tq3\tq4\tq5 (highest)\t")
	for _, h := range hs {
		train := loadoutWindow{Mode: *mode, Team: *team, From: cut.AddDate(0, 0, -*trainDays), To: cut, HalfLifeDays: h, CurrentVersion: *version}
		st, err := db.loadoutStatsFor(ctx, *schema, train, *timeout)
		if err != nil {
			return fmt.Errorf("reading the training stats: %w", err)
		}
		for _, l := range ls {
			r := scoreBacktest(st, lives, *focus, l, h)
			fmt.Fprintf(tw, "%g\t%g\t%.3f\t", h, l, r.Spearman)
			for _, q := range r.Quintiles {
				fmt.Fprintf(tw, "%+.1f%%\t", q*100)
			}
			fmt.Fprintln(tw)
		}
	}
	tw.Flush()
	fmt.Fprintln(stdout, "\nspearman: rank correlation of predicted and actual (0 = no better than chance).")
	fmt.Fprintln(stdout, "q1..q5: how the test lives actually did against the players' own averages, by fifth of prediction.")
	return nil
}
