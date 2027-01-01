package main

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
)

func TestPricingCatalogRefreshAndLookup(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.Header.Get("If-None-Match") == `"v1"` {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", `"v1"`)
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, `{
			"google": {
				"models": {
					"gemini-helium": {
						"cost": {"input": 1.5, "output": 7.5, "cache_read": 0.075, "cache_write": 0}
					}
				}
			},
			"anthropic": {
				"models": {
					"claude-sonnet-5-5": {
						"cost": {"input": 2.0, "output": 10.0, "cache_read": 0.1, "cache_write": 2.5}
					}
				}
			},
			"reseller": {
				"models": {
					"gemini-helium": {
						"cost": {"input": 99.0, "output": 99.0}
					}
				}
			}
		}`)
	}))
	defer srv.Close()

	cat := newPricingCatalog(srv.URL, time.Hour, srv.Client(), slog.New(slog.NewTextHandler(io.Discard, nil)))
	if err := cat.RefreshOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	// Second refresh should get 304 Not Modified and keep the table.
	if err := cat.RefreshOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if hits.Load() != 2 {
		t.Errorf("hits = %d, want 2", hits.Load())
	}

	// Exact match (reseller must not override canonical google provider).
	r, ok := cat.Lookup("gemini-helium")
	if !ok || r.Input != 1.5 || r.Output != 7.5 || r.CacheRead != 0.075 || r.CacheWrite != 0 {
		t.Fatalf("gemini-helium = %+v, %v", r, ok)
	}
	// Effort suffix and models/ prefix stripping.
	if _, ok := cat.Lookup("models/gemini-helium-low"); !ok {
		t.Error("expected models/gemini-helium-low to resolve via prefix + effort stripping")
	}
	if r2, ok := cat.Lookup("claude-sonnet-5-5-high"); !ok || r2.CacheWrite != 2.5 {
		t.Errorf("claude-sonnet-5-5-high = %+v, %v", r2, ok)
	}
	if _, ok := cat.Lookup("unknown-model"); ok {
		t.Error("unknown-model should not resolve")
	}
}

func TestModelCostUSDMetrics(t *testing.T) {
	cat := newPricingCatalog("https://example.invalid/api.json", time.Hour, nil, slog.New(slog.NewTextHandler(io.Discard, nil)))
	table := map[string]pricingRates{
		"gemini-helium": {Input: 1.5, Output: 7.5, CacheRead: 0.075, CacheWrite: 0},
	}
	cat.table.Store(&table)

	cfg := &Config{LLMProvider: providerGemini, Model: "gemini-helium", Effort: "low", LLMAuth: authAPIKey}
	m := NewMetrics(cfg)
	m.SetPricing(cat)

	m.ModelRequest("gemini-helium", 100*time.Millisecond, &llmUsage{
		InputTokens:      1_000_000,
		CacheReadTokens:  1_000_000,
		CacheWriteTokens: 0,
		OutputTokens:     1_000_000,
	}, nil)

	check := func(kind string, want float64) {
		t.Helper()
		got := testutil.ToFloat64(m.modelCostUSD.WithLabelValues("gemini-helium", kind))
		if math.Abs(got-want) > 1e-9 {
			t.Errorf("cost %s = %v, want %v", kind, got, want)
		}
	}
	check("input", 1.5)
	check("cache_read", 0.075)
	check("cache_write", 0)
	check("output", 7.5)

	// CacheWrite == 0 falls back to Input rate when cache_write tokens are present.
	if got := tokenCostUSD("cache_write", 1_000_000, pricingRates{Input: 2.0}); math.Abs(got-2.0) > 1e-9 {
		t.Errorf("cache_write fallback = %v, want 2.0", got)
	}
}

func TestParseModelPricingConfig(t *testing.T) {
	wifEnv(t, map[string]string{"GEMINI_API_KEY": "k"})
	cfg, err := ParseConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.ModelPricingURL != defaultModelPricingURL || cfg.ModelPricingRefresh != defaultModelPricingRefresh {
		t.Errorf("defaults = %q, %s", cfg.ModelPricingURL, cfg.ModelPricingRefresh)
	}

	wifEnv(t, map[string]string{"GEMINI_API_KEY": "k", "MODEL_PRICING_URL": "off"})
	cfg, err = ParseConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.ModelPricingURL != "" {
		t.Errorf("off URL = %q, want empty", cfg.ModelPricingURL)
	}

	wifEnv(t, map[string]string{"GEMINI_API_KEY": "k", "MODEL_PRICING_URL": "ftp://bad"})
	if _, err := ParseConfig(); err == nil || !strings.Contains(err.Error(), "MODEL_PRICING_URL") {
		t.Errorf("bad URL err = %v", err)
	}

	wifEnv(t, map[string]string{"GEMINI_API_KEY": "k", "MODEL_PRICING_REFRESH": "1m"})
	if _, err := ParseConfig(); err == nil || !strings.Contains(err.Error(), "MODEL_PRICING_REFRESH") {
		t.Errorf("too short refresh err = %v", err)
	}
}
