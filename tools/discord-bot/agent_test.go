package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/anthropics/anthropic-sdk-go/v2"
)

// fakeModel stands in for the Messages API: it asks for a tool on every call
// until tool_choice is "none", then answers. Each call reports inputTokens.
type fakeModel struct {
	mu          sync.Mutex
	calls       int
	inputTokens int
	// cacheReadTokens is reported as read from the cache on every call.
	cacheReadTokens int
	// ignoreLimit makes the model keep asking for tools regardless.
	ignoreLimit bool
	// toolsPerCall is how many tool calls each response asks for (default 1).
	toolsPerCall  int
	toolChoices   []string
	cacheControls []string
}

func (f *fakeModel) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ToolChoice struct {
			Type string `json:"type"`
		} `json:"tool_choice"`
		CacheControl struct {
			Type string `json:"type"`
		} `json:"cache_control"`
		Messages []json.RawMessage `json:"messages"`
	}
	json.NewDecoder(r.Body).Decode(&req)
	// The bot withholds results with "Not run: ..." when a limit is reached;
	// a well-behaved model then answers instead of asking for more.
	limitHit := len(req.Messages) > 0 && strings.Contains(string(req.Messages[len(req.Messages)-1]), "Not run: this question")

	f.mu.Lock()
	f.calls++
	n := f.calls
	f.toolChoices = append(f.toolChoices, req.ToolChoice.Type)
	f.cacheControls = append(f.cacheControls, req.CacheControl.Type)
	f.mu.Unlock()

	calls := max(f.toolsPerCall, 1)
	var uses []string
	for i := range calls {
		uses = append(uses, fmt.Sprintf(`{"type":"tool_use","id":"tu_%d_%d","name":"probe","input":{}}`, n, i))
	}
	content := "[" + strings.Join(uses, ",") + "]"
	stop := "tool_use"
	if limitHit && !f.ignoreLimit {
		content = `[{"type":"text","text":"Here's what I found so far."}]`
		stop = "end_turn"
	}
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprintf(w, `{"id":"msg_%d","type":"message","role":"assistant","model":"fake","content":%s,"stop_reason":%q,"usage":{"input_tokens":%d,"cache_read_input_tokens":%d,"output_tokens":10}}`,
		n, content, stop, f.inputTokens, f.cacheReadTokens)
}

func newTestAgent(t *testing.T, model *fakeModel, cfg *Config) (*Agent, *int) {
	server := httptest.NewServer(model)
	t.Cleanup(server.Close)
	t.Setenv("ANTHROPIC_BASE_URL", server.URL)
	t.Setenv("ANTHROPIC_API_KEY", "test")

	toolRuns := 0
	ts := &Toolset{tools: map[string]tool{}}
	ts.add("probe", "test tool", map[string]any{}, nil, func(context.Context, *toolContext, json.RawMessage) (any, error) {
		toolRuns++
		return map[string]string{"ok": "yes"}, nil
	})
	p := ts.tools["probe"].param
	ts.params = append(ts.params, anthropicToolUnion(&p))
	return NewAgent(cfg, ts, false, nil), &toolRuns
}

func TestTokenBudgetCountsCacheReadsAtATenth(t *testing.T) {
	// Each call: 1k new input, 36k (the tools and system prompt) read from the
	// cache. In full that is 37k a call, and a 150k budget would stop after
	// four; weighted it is about 4.6k, so the 8 rounds run out first.
	model := &fakeModel{inputTokens: 1000, cacheReadTokens: 36000}
	cfg := &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 8, TokensPerQuestion: 150000}
	agent, toolRuns := newTestAgent(t, model, cfg)
	ans, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "read everything"}})
	if err != nil {
		t.Fatal(err)
	}
	if ans.Limit != "rounds" || *toolRuns != 8 {
		t.Errorf("limit %q after %d tool runs; want rounds after 8", ans.Limit, *toolRuns)
	}
	if ans.Tokens > 50000 {
		t.Errorf("tokens = %d, want the cache reads counted at a tenth", ans.Tokens)
	}
}

func TestAgentStopsAtTokenBudget(t *testing.T) {
	model := &fakeModel{inputTokens: 40000}
	cfg := &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 50, TokensPerQuestion: 100000}
	agent, toolRuns := newTestAgent(t, model, cfg)

	ans, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "read everything"}})
	if err != nil {
		t.Fatal(err)
	}
	// Every call here is 40k of uncached input. The next call's estimate
	// assumes it rereads the conversation from the cache (a tenth: ~4k), so
	// after call 2 (80k) one more runs (120k); after call 3 another would
	// reach 124k, so its results are withheld and call 4 wraps up. With no
	// cache hits the budget is overshot by at most one call.
	if *toolRuns != 3 || model.calls != 4 {
		t.Errorf("tool runs = %d, model calls = %d; want 3 and 4", *toolRuns, model.calls)
	}
	// tool_choice must never change (it would invalidate the cached
	// conversation), and every request uses automatic caching.
	for i := range model.toolChoices {
		if model.toolChoices[i] != "" || model.cacheControls[i] != "ephemeral" {
			t.Errorf("call %d: tool_choice %q, cache_control %q", i, model.toolChoices[i], model.cacheControls[i])
		}
	}
	if !strings.Contains(ans.Text, "what I found so far") {
		t.Errorf("answer = %q", ans.Text)
	}
}

func TestAgentStopsAtContextCap(t *testing.T) {
	model := &fakeModel{inputTokens: 70000}
	cfg := &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 50, MaxContextTokens: 80000}
	agent, toolRuns := newTestAgent(t, model, cfg)
	agent.tools.tools["probe"] = tool{param: agent.tools.tools["probe"].param,
		run: func(context.Context, *toolContext, json.RawMessage) (any, error) {
			*toolRuns++
			return strings.Repeat("x", 60000), nil // ~20k tokens: 70k + 20k > 80k
		}}

	if _, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "q"}}); err != nil {
		t.Fatal(err)
	}
	if model.calls != 2 {
		t.Errorf("model calls = %d; want the second call to be the wrap-up", model.calls)
	}
}

// TestAgentFinalCallIgnoresMoreTools covers a model that keeps asking for
// tools after being told to stop: the bot answers instead of looping.
func TestAgentFinalCallIgnoresMoreTools(t *testing.T) {
	model := &fakeModel{inputTokens: 10, ignoreLimit: true}
	cfg := &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 2}
	agent, _ := newTestAgent(t, model, cfg)
	ans, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "q"}})
	if err != nil {
		t.Fatal(err)
	}
	if model.calls != 4 || !strings.Contains(ans.Text, "more lookups than I'm allowed") {
		t.Errorf("calls = %d, answer %q", model.calls, ans.Text)
	}
}

func TestAgentCapsToolCallsPerRound(t *testing.T) {
	model := &fakeModel{inputTokens: 10, toolsPerCall: 10}
	cfg := &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 1, MaxToolCallsPerRound: 4}
	agent, toolRuns := newTestAgent(t, model, cfg)

	if _, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "q"}}); err != nil {
		t.Fatal(err)
	}
	if *toolRuns != 4 {
		t.Errorf("tool runs = %d, want 4 of the 10 requested", *toolRuns)
	}
}

func TestAgentStopsAtRoundLimit(t *testing.T) {
	model := &fakeModel{inputTokens: 10}
	cfg := &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 3}
	agent, toolRuns := newTestAgent(t, model, cfg)

	ans, err := agent.Answer(context.Background(), "1", []Turn{{Author: "TestUserOne", Text: "q"}})
	if err != nil {
		t.Fatal(err)
	}
	if *toolRuns != 3 || model.calls != 5 || ans.Text == "" {
		t.Errorf("tool runs = %d, model calls = %d, answer %q; want 3, 5 and an answer", *toolRuns, model.calls, ans.Text)
	}
}

func anthropicToolUnion(p *anthropic.ToolParam) anthropic.ToolUnionParam {
	return anthropic.ToolUnionParam{OfTool: p}
}

// TestAgentToolsSeeAsker checks the tools get the display name of the user
// being answered: the latest user message, not the thread's first poster.
func TestAgentToolsSeeAsker(t *testing.T) {
	server := httptest.NewServer(&fakeModel{inputTokens: 10})
	t.Cleanup(server.Close)
	t.Setenv("ANTHROPIC_BASE_URL", server.URL)
	t.Setenv("ANTHROPIC_API_KEY", "test")

	var askers []string
	ts := &Toolset{tools: map[string]tool{}}
	ts.add("probe", "test tool", map[string]any{}, nil, func(_ context.Context, tc *toolContext, _ json.RawMessage) (any, error) {
		askers = append(askers, tc.asker)
		return map[string]string{"ok": "yes"}, nil
	})
	p := ts.tools["probe"].param
	ts.params = append(ts.params, anthropicToolUnion(&p))
	agent := NewAgent(&Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 1}, ts, false, nil)

	history := []Turn{
		{Author: "TestUserOne", Text: "first"},
		{FromBot: true, Text: "reply"},
		{Author: "discordtwo [TestPlayerBeta]", Text: "my stats?"},
	}
	if _, err := agent.Answer(context.Background(), "1", history); err != nil {
		t.Fatal(err)
	}
	if len(askers) == 0 || askers[0] != "discordtwo [TestPlayerBeta]" {
		t.Errorf("tools saw askers %q", askers)
	}
}

// TestAgentLogsCarryRequest checks that every line logged while answering
// carries the request's attributes, so one question's lines can be found.
func TestAgentLogsCarryRequest(t *testing.T) {
	model := &fakeModel{inputTokens: 10}
	agent, _ := newTestAgent(t, model, &Config{Model: "fake", Effort: "low", MaxTokens: 1000, MaxToolRounds: 2})

	var buf strings.Builder
	log := slog.New(slog.NewJSONHandler(&buf, nil)).With("message", "1570182411365388421", "thread", "1570182411365388422")
	if _, err := agent.Answer(withLogger(context.Background(), log), "1", []Turn{{Author: "TestUserOne", Text: "q"}}); err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(buf.String()), "\n")
	var tools, models int
	for _, line := range lines {
		var rec map[string]any
		if err := json.Unmarshal([]byte(line), &rec); err != nil {
			t.Fatalf("%q: %v", line, err)
		}
		if rec["message"] != "1570182411365388421" || rec["thread"] != "1570182411365388422" {
			t.Errorf("line without the request's attributes: %s", line)
		}
		switch rec["msg"] {
		case "tool call":
			tools++
		case "model response":
			models++
		}
	}
	if tools == 0 || models == 0 {
		t.Errorf("logged %d tool calls and %d model responses:\n%s", tools, models, buf.String())
	}
}
