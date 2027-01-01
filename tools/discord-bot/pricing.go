package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"maps"
	"math"
	"math/rand/v2"
	"net/http"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Model pricing catalog defaults and bounds (matching toolgate's pricing design).
const (
	defaultModelPricingURL     = "https://models.dev/api.json"
	defaultModelPricingRefresh = 24 * time.Hour
	minModelPricingRefresh     = 5 * time.Minute

	pricingFetchTimeout      = 15 * time.Second
	pricingMaxBodyBytes      = 32 << 20
	pricingInitialRetryDelay = time.Minute
	pricingMaxRedirects      = 5
	pricingMaxRefreshJitter  = 15 * time.Second
	tokensPerMillion         = 1e6
)

// canonicalPricingProviders are the only providers parsed from the catalog so
// third-party resellers cannot override or flip first-party list prices.
var canonicalPricingProviders = []string{"google", "anthropic", "openai"}

// pricingEffortSuffixes are trailing reasoning-effort tags stripped during
// fallback lookup when a model ID carries an effort suffix.
var pricingEffortSuffixes = []string{"-none", "-low", "-medium", "-high", "-xhigh", "-max"}

// pricingRates holds USD prices per 1,000,000 tokens for one model.
type pricingRates struct {
	Input      float64
	Output     float64
	CacheRead  float64
	CacheWrite float64
}

// pricingLookup resolves token pricing for a model ID.
type pricingLookup interface {
	Lookup(model string) (pricingRates, bool)
}

// pricingCatalog holds an in-memory pricing table refreshed from a remote
// models.dev-compatible JSON URL. Lookups are lock-free; refreshes keep the
// previous table on any failure.
type pricingCatalog struct {
	url      string
	refresh  time.Duration
	client   *http.Client
	logger   *slog.Logger
	maxBytes int64

	table atomic.Pointer[map[string]pricingRates]

	mu   sync.Mutex
	etag string
}

func newPricingCatalog(catalogURL string, refresh time.Duration, client *http.Client, logger *slog.Logger) *pricingCatalog {
	if refresh <= 0 {
		refresh = defaultModelPricingRefresh
	}
	if client == nil {
		client = &http.Client{
			Timeout:       pricingFetchTimeout,
			CheckRedirect: checkPricingRedirect,
		}
	}
	if logger == nil {
		logger = slog.Default()
	}
	return &pricingCatalog{
		url:      catalogURL,
		refresh:  refresh,
		client:   client,
		logger:   logger,
		maxBytes: pricingMaxBodyBytes,
	}
}

func checkPricingRedirect(req *http.Request, via []*http.Request) error {
	if len(via) >= pricingMaxRedirects {
		return fmt.Errorf("stopped after %d redirects", pricingMaxRedirects)
	}
	if len(via) > 0 && strings.EqualFold(via[len(via)-1].URL.Scheme, "https") && strings.EqualFold(req.URL.Scheme, "http") {
		return errors.New("refusing redirect downgrade from https to http")
	}
	return nil
}

// Lookup returns the pricing rates for model, trying exact match, effort
// suffix stripping, and provider/resource prefix stripping (e.g. "models/gemini-helium").
func (c *pricingCatalog) Lookup(model string) (pricingRates, bool) {
	if c == nil {
		return pricingRates{}, false
	}
	tablePtr := c.table.Load()
	if tablePtr == nil {
		return pricingRates{}, false
	}
	table := *tablePtr

	name := strings.ToLower(strings.TrimSpace(model))
	if name == "" {
		return pricingRates{}, false
	}
	if rates, ok := lookupPricingCandidate(table, name); ok {
		return rates, true
	}
	if idx := strings.LastIndexByte(name, '/'); idx >= 0 && idx+1 < len(name) {
		return lookupPricingCandidate(table, name[idx+1:])
	}
	return pricingRates{}, false
}

func lookupPricingCandidate(table map[string]pricingRates, name string) (pricingRates, bool) {
	if rates, ok := table[name]; ok {
		return rates, true
	}
	if base, ok := stripPricingEffortSuffix(name); ok {
		if rates, found := table[base]; found {
			return rates, true
		}
	}
	return pricingRates{}, false
}

func stripPricingEffortSuffix(name string) (string, bool) {
	for _, suffix := range pricingEffortSuffixes {
		if trimmed, ok := strings.CutSuffix(name, suffix); ok && trimmed != "" {
			return trimmed, true
		}
	}
	return "", false
}

// RefreshOnce fetches the pricing catalog once, sending If-None-Match when an
// ETag is cached. On any error or non-200/304 status the previous table is kept.
func (c *pricingCatalog) RefreshOnce(ctx context.Context) error {
	c.mu.Lock()
	defer c.mu.Unlock()

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.url, nil)
	if err != nil {
		return fmt.Errorf("build pricing catalog request: %w", err)
	}
	if c.etag != "" {
		req.Header.Set("If-None-Match", c.etag)
	}

	resp, err := c.client.Do(req)
	if err != nil {
		return fmt.Errorf("fetch pricing catalog: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode == http.StatusNotModified {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return nil
	}
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("fetch pricing catalog: unexpected status %d", resp.StatusCode)
	}

	limit := c.maxBytes
	if limit <= 0 {
		limit = pricingMaxBodyBytes
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return fmt.Errorf("read pricing catalog: %w", err)
	}
	if int64(len(body)) > limit {
		return fmt.Errorf("pricing catalog exceeded %d bytes", limit)
	}

	next, err := parseModelsDevBytes(body, c.logger)
	if err != nil {
		return err
	}
	c.table.Store(&next)
	if etag := resp.Header.Get("ETag"); etag != "" {
		c.etag = etag
	}
	c.logger.Info("updated model pricing catalog", "models", len(next))
	return nil
}

// Start fetches the catalog immediately in a background goroutine and
// refreshes it periodically until ctx is canceled.
func (c *pricingCatalog) Start(ctx context.Context) <-chan struct{} {
	if strings.HasPrefix(strings.ToLower(c.url), "http://") {
		c.logger.Warn("model pricing catalog URL uses plaintext HTTP")
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		c.run(ctx)
	}()
	return done
}

func (c *pricingCatalog) run(ctx context.Context) {
	backoff := pricingInitialRetryDelay
	for {
		var wait time.Duration
		if err := c.RefreshOnce(ctx); err != nil {
			if ctx.Err() != nil {
				return
			}
			wait = min(backoff, c.refresh)
			backoff = min(backoff*2, c.refresh)
			c.logger.Warn("failed to refresh model pricing catalog", "error", err, "retryIn", wait)
		} else {
			backoff = pricingInitialRetryDelay
			wait = nextPricingRefreshWait(time.Now(), c.refresh)
		}

		timer := time.NewTimer(wait)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
	}
}

func nextPricingRefreshWait(now time.Time, refresh time.Duration) time.Duration {
	if refresh <= 0 {
		refresh = defaultModelPricingRefresh
	}
	next := now.UTC().Truncate(refresh).Add(refresh)
	wait := next.Sub(now.UTC())
	if jitterCap := min(pricingMaxRefreshJitter, refresh/4); jitterCap > 0 {
		wait += rand.N(jitterCap)
	}
	return wait
}

type modelsDevProvider struct {
	Models map[string]modelsDevModel `json:"models"`
}

type modelsDevModel struct {
	Cost *modelsDevCost `json:"cost"`
}

type modelsDevCost struct {
	Input      float64 `json:"input"`
	Output     float64 `json:"output"`
	CacheRead  float64 `json:"cache_read"`
	CacheWrite float64 `json:"cache_write"`
}

var errEmptyPricingCatalog = errors.New("pricing catalog contained no valid model rates")

func parseModelsDevBytes(data []byte, logger *slog.Logger) (map[string]pricingRates, error) {
	if logger == nil {
		logger = slog.New(slog.DiscardHandler)
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return nil, fmt.Errorf("decode pricing catalog: %w", err)
	}

	result := make(map[string]pricingRates)
	for _, provider := range canonicalPricingProviders {
		payload, ok := raw[provider]
		if !ok {
			continue
		}
		var entry modelsDevProvider
		if err := json.Unmarshal(payload, &entry); err != nil {
			logger.Warn("skipping malformed pricing provider", "provider", provider, "error", err)
			continue
		}
		mergePricingProvider(result, entry.Models)
	}
	if len(result) == 0 {
		return nil, errEmptyPricingCatalog
	}
	return result, nil
}

func mergePricingProvider(dest map[string]pricingRates, models map[string]modelsDevModel) {
	for _, modelID := range slices.Sorted(maps.Keys(models)) {
		key := strings.ToLower(strings.TrimSpace(modelID))
		if key == "" {
			continue
		}
		if _, exists := dest[key]; exists {
			continue
		}
		cost := models[modelID].Cost
		if cost == nil || !validPricingRates(cost) {
			continue
		}
		dest[key] = pricingRates{
			Input:      cost.Input,
			Output:     cost.Output,
			CacheRead:  cost.CacheRead,
			CacheWrite: cost.CacheWrite,
		}
	}
}

func validPricingRates(cost *modelsDevCost) bool {
	values := []float64{cost.Input, cost.Output, cost.CacheRead, cost.CacheWrite}
	anyPositive := false
	for _, v := range values {
		if math.IsNaN(v) || math.IsInf(v, 0) || v < 0 {
			return false
		}
		if v > 0 {
			anyPositive = true
		}
	}
	return anyPositive
}

// tokenCostUSD returns the estimated USD cost for tokens of tokenType at rates.
func tokenCostUSD(tokenType string, tokens int64, rates pricingRates) float64 {
	if tokens <= 0 {
		return 0
	}
	var perMillion float64
	switch tokenType {
	case "input":
		perMillion = rates.Input
	case "output":
		perMillion = rates.Output
	case "cache_read":
		perMillion = rates.CacheRead
	case "cache_write":
		perMillion = rates.CacheWrite
		if perMillion == 0 {
			perMillion = rates.Input
		}
	default:
		return 0
	}
	if math.IsNaN(perMillion) || math.IsInf(perMillion, 0) || perMillion <= 0 {
		return 0
	}
	return (float64(tokens) / tokensPerMillion) * perMillion
}
