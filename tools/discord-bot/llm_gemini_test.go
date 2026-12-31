package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"google.golang.org/genai"
)

func TestParseLLMProviderAndGeminiAuth(t *testing.T) {
	tests := []struct {
		name         string
		env          map[string]string
		wantProvider string
		wantModel    string
		wantAuth     string
		wantKey      string
		wantErr      string
	}{
		{
			name:         "auto-detects gemini from GEMINI_API_KEY",
			env:          map[string]string{"GEMINI_API_KEY": "AIza-test"},
			wantProvider: providerGemini,
			wantModel:    defaultGeminiModel,
			wantAuth:     authAPIKey,
			wantKey:      "AIza-test",
		},
		{
			name:         "auto-detects gemini from GOOGLE_API_KEY",
			env:          map[string]string{"GOOGLE_API_KEY": "AIza-google"},
			wantProvider: providerGemini,
			wantModel:    defaultGeminiModel,
			wantAuth:     authAPIKey,
			wantKey:      "AIza-google",
		},
		{
			name:         "auto-detects gemini from model prefix",
			env:          map[string]string{"LLM_MODEL": "gemini-2.5-pro", "GEMINI_API_KEY": "AIza-test", "ANTHROPIC_API_KEY": "sk-ant"},
			wantProvider: providerGemini,
			wantModel:    "gemini-2.5-pro",
			wantAuth:     authAPIKey,
			wantKey:      "AIza-test",
		},
		{
			name:         "explicit LLM_PROVIDER=gemini with both keys set",
			env:          map[string]string{"LLM_PROVIDER": "gemini", "GEMINI_API_KEY": "AIza-test", "ANTHROPIC_API_KEY": "sk-ant"},
			wantProvider: providerGemini,
			wantModel:    defaultGeminiModel,
			wantAuth:     authAPIKey,
			wantKey:      "AIza-test",
		},
		{
			name:         "explicit LLM_PROVIDER=anthropic with both keys set",
			env:          map[string]string{"LLM_PROVIDER": "anthropic", "GEMINI_API_KEY": "AIza-test", "ANTHROPIC_API_KEY": "sk-ant"},
			wantProvider: providerAnthropic,
			wantModel:    defaultAnthropicModel,
			wantAuth:     authAPIKey,
		},
		{
			name:    "ambiguous when both provider credentials set without LLM_PROVIDER",
			env:     map[string]string{"GEMINI_API_KEY": "AIza-test", "ANTHROPIC_API_KEY": "sk-ant"},
			wantErr: "both Anthropic and Gemini credentials are set",
		},
		{
			name:    "explicit gemini without key",
			env:     map[string]string{"LLM_PROVIDER": "gemini"},
			wantErr: "credentials for the Gemini API are required",
		},
		{
			name:    "mismatched GEMINI_API_KEY and GOOGLE_API_KEY",
			env:     map[string]string{"GEMINI_API_KEY": "key-a", "GOOGLE_API_KEY": "key-b"},
			wantErr: "different values",
		},
		{
			name:    "unsupported LLM_PROVIDER",
			env:     map[string]string{"LLM_PROVIDER": "openai", "GEMINI_API_KEY": "AIza-test"},
			wantErr: "LLM_PROVIDER must be one of",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			wifEnv(t, tt.env)
			cfg, err := ParseConfig()
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("want error containing %q, got %v", tt.wantErr, err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if cfg.LLMProvider != tt.wantProvider {
				t.Errorf("provider = %q, want %q", cfg.LLMProvider, tt.wantProvider)
			}
			if cfg.Model != tt.wantModel {
				t.Errorf("model = %q, want %q", cfg.Model, tt.wantModel)
			}
			if cfg.LLMAuth != tt.wantAuth {
				t.Errorf("auth = %q, want %q", cfg.LLMAuth, tt.wantAuth)
			}
			if tt.wantKey != "" && cfg.GeminiAPIKey != tt.wantKey {
				t.Errorf("gemini key = %q, want %q", cfg.GeminiAPIKey, tt.wantKey)
			}
		})
	}
}

func TestGeminiThinkingConfig(t *testing.T) {
	// Gemini 3+ models use ThinkingLevel.
	tc3 := geminiThinkingConfig("gemini-3.8-flash", "high")
	if tc3 == nil || tc3.ThinkingLevel != genai.ThinkingLevelHigh || tc3.ThinkingBudget != nil {
		t.Errorf("gemini-3.8-flash high = %+v, want ThinkingLevel=HIGH", tc3)
	}
	tc3Max := geminiThinkingConfig("models/gemini-3.8-pro", "max")
	if tc3Max == nil || tc3Max.ThinkingLevel != genai.ThinkingLevelXhigh {
		t.Errorf("gemini-3.8-pro max = %+v, want ThinkingLevel=XHIGH", tc3Max)
	}

	// Gemini 2.5 models use numeric ThinkingBudget.
	tc25 := geminiThinkingConfig("gemini-2.5-flash", "low")
	if tc25 == nil || tc25.ThinkingBudget == nil || *tc25.ThinkingBudget != 1024 || tc25.ThinkingLevel != "" {
		t.Errorf("gemini-2.5-flash low = %+v, want ThinkingBudget=1024", tc25)
	}
}

func TestGeminiEndToEnd(t *testing.T) {
	var mu sync.Mutex
	var apiKeys []string
	var generateCalls int
	var sawThoughtSig bool
	var sawToolResponse bool

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		apiKeys = append(apiKeys, r.Header.Get("x-goog-api-key"))
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")

		// Model metadata lookup (CheckAccess).
		if r.Method == http.MethodGet && strings.Contains(r.URL.Path, "/models/") {
			fmt.Fprint(w, `{"name":"models/gemini-3.8-flash","displayName":"Gemini Test"}`)
			return
		}
		// Content generation (Answer tool round + final answer + Title).
		if r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, ":generateContent") {
			var body map[string]any
			json.NewDecoder(r.Body).Decode(&body)
			raw, _ := json.Marshal(body)

			mu.Lock()
			generateCalls++
			call := generateCalls
			if strings.Contains(string(raw), "c2lnX2FiYzEyMw==") {
				sawThoughtSig = true
			}
			if strings.Contains(string(raw), "functionResponse") && strings.Contains(string(raw), "42 kills") {
				sawToolResponse = true
			}
			mu.Unlock()

			// Thread title call has no tools.
			if body["tools"] == nil {
				fmt.Fprint(w, `{
					"candidates":[{"content":{"role":"model","parts":[{"text":"\"Player kill count\""}]},"finishReason":"STOP"}],
					"usageMetadata":{"promptTokenCount":50,"candidatesTokenCount":6}
				}`)
				return
			}
			if call == 1 {
				// Ask for a tool call with a thought part + thoughtSignature.
				fmt.Fprint(w, `{
					"candidates":[{"content":{"role":"model","parts":[
						{"text":"thinking...","thought":true,"thoughtSignature":"c2lnX2FiYzEyMw=="},
						{"functionCall":{"id":"fc_1","name":"probe","args":{"who":"alice"}},"thoughtSignature":"c2lnX2FiYzEyMw=="}
					]},"finishReason":"STOP"}],
					"usageMetadata":{"promptTokenCount":37000,"cachedContentTokenCount":36000,"candidatesTokenCount":20,"thoughtsTokenCount":15}
				}`)
				return
			}
			// Final text answer after tool result.
			fmt.Fprint(w, `{
				"candidates":[{"content":{"role":"model","parts":[
					{"text":"internal thought","thought":true},
					{"text":"Alice has 42 kills."}
				]},"finishReason":"STOP"}],
				"usageMetadata":{"promptTokenCount":38000,"cachedContentTokenCount":37000,"candidatesTokenCount":12,"thoughtsTokenCount":8}
			}`)
			return
		}
		http.Error(w, "unexpected path: "+r.Method+" "+r.URL.Path, http.StatusNotFound)
	})

	server := httptest.NewServer(handler)
	defer server.Close()

	wifEnv(t, map[string]string{
		"GEMINI_API_KEY":  "AIza-test-key",
		"GEMINI_BASE_URL": server.URL + "/",
		"LLM_MODEL":       "gemini-3.8-flash",
	})
	cfg, err := ParseConfig()
	if err != nil {
		t.Fatal(err)
	}

	ts := &Toolset{tools: map[string]tool{}}
	var gotInput string
	ts.add("probe", "test tool", map[string]any{"who": prop("string", "player")}, []string{"who"},
		func(_ context.Context, _ *toolContext, input json.RawMessage) (any, error) {
			gotInput = string(input)
			return map[string]string{"summary": "42 kills"}, nil
		})
	ts.buildParams()

	agent, err := NewAgent(cfg, ts, false, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := agent.CheckAccess(context.Background()); err != nil {
		t.Fatal(err)
	}

	ans, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "how many kills?"}})
	if err != nil {
		t.Fatal(err)
	}
	if ans.Text != "Alice has 42 kills." {
		t.Errorf("answer = %q, want %q", ans.Text, "Alice has 42 kills.")
	}
	if !strings.Contains(gotInput, "alice") {
		t.Errorf("tool input = %q, want alice", gotInput)
	}
	// Call 1: uncached 1000 + cacheRead 36000/10 (3600) + output (20+15=35) = 4635
	// Call 2: uncached 1000 + cacheRead 37000/10 (3700) + output (12+8=20) = 4720
	// Total: 9355
	if ans.Tokens != 9355 {
		t.Errorf("tokens = %d, want 9355", ans.Tokens)
	}

	title, err := agent.Title(context.Background(), []Turn{{Author: "TestUserOne", Text: "how many kills?"}})
	if err != nil {
		t.Fatal(err)
	}
	if title != "Player kill count" {
		t.Errorf("title = %q, want %q", title, "Player kill count")
	}

	mu.Lock()
	defer mu.Unlock()
	if !sawToolResponse {
		t.Error("second Gemini call did not include functionResponse with tool output")
	}
	if !sawThoughtSig {
		t.Error("second Gemini call did not echo back thoughtSignature from the first response")
	}
	for i, k := range apiKeys {
		if k != "AIza-test-key" {
			t.Errorf("request %d api key = %q, want AIza-test-key", i, k)
		}
	}
}
