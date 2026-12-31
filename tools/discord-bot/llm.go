package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
)

// Supported LLM providers.
const (
	providerAnthropic = "anthropic"
	providerGemini    = "gemini"
)

// Default model per provider when LLM_MODEL is unset.
const (
	defaultAnthropicModel = "claude-haiku-5-5"
	defaultGeminiModel    = "gemini-3.8-flash"
)

// llmUsage is one model call's token counts in provider-neutral form.
// InputTokens is uncached input only (excluding CacheReadTokens).
type llmUsage struct {
	InputTokens      int64
	CacheReadTokens  int64
	CacheWriteTokens int64
	OutputTokens     int64
}

type llmStopReason string

const (
	stopEndTurn   llmStopReason = "end_turn"
	stopToolUse   llmStopReason = "tool_use"
	stopMaxTokens llmStopReason = "max_tokens"
	stopRefusal   llmStopReason = "refusal"
)

type llmToolCall struct {
	ID    string
	Name  string
	Input json.RawMessage
}

type llmToolResult struct {
	ID      string
	Name    string
	Content string
	IsError bool
}

type llmToolDef struct {
	Name        string
	Description string
	Properties  map[string]any
	Required    []string
}

type llmResponse struct {
	Text       string
	ToolCalls  []llmToolCall
	StopReason llmStopReason
	Usage      llmUsage
}

// llmClient abstracts an LLM API provider (Anthropic Claude or Google Gemini).
type llmClient interface {
	// CheckAccess makes one cheap, unbilled request (a model lookup) to prove
	// the credentials work and that the configured model exists.
	CheckAccess(ctx context.Context) error

	// NewChat starts a multi-turn answering session from the Discord history.
	NewChat(system string, tools []llmToolDef, history []Turn) llmChat

	// Title makes a separate small, tool-free call to name a Discord thread.
	Title(ctx context.Context, system, convo string) (llmResponse, error)
}

// llmChat holds provider-native conversation state (preserving thinking blocks
// for Anthropic and thought signatures for Gemini) across tool rounds.
type llmChat interface {
	Send(ctx context.Context) (llmResponse, error)
	AppendToolResults(results []llmToolResult)
}

// newLLMClient constructs the provider client for cfg.
func newLLMClient(cfg *Config) (llmClient, error) {
	switch cfg.LLMProvider {
	case "", providerAnthropic:
		return newAnthropicLLM(cfg), nil
	case providerGemini:
		return newGeminiLLM(cfg)
	default:
		return nil, fmt.Errorf("unsupported LLM_PROVIDER %q", cfg.LLMProvider)
	}
}

type mergedTurn struct {
	fromBot bool
	text    string
}

// mergeHistory turns Discord turns into alternating user/assistant messages.
// Consecutive messages from the same side are merged (several users can talk
// in one thread), and the conversation always starts and ends with a user
// message. Each user message carries its own posting time, so the same history
// renders to the same bytes on every turn (for prompt caching).
func mergeHistory(history []Turn) []mergedTurn {
	type acc struct {
		fromBot bool
		parts   []string
	}
	var turns []acc
	for _, t := range history {
		text := strings.TrimSpace(t.Text)
		if text == "" {
			continue
		}
		if !t.FromBot {
			to := ""
			if t.ToBot {
				to = " [to you]"
			}
			text = fmt.Sprintf("[%s UTC] [%s]%s: %s", t.Posted.UTC().Format("2006-01-02 15:04"), t.Author, to, text)
		}
		if n := len(turns); n > 0 && turns[n-1].fromBot == t.FromBot {
			turns[n-1].parts = append(turns[n-1].parts, text)
			continue
		}
		if len(turns) == 0 && t.FromBot {
			continue // a leading bot message has nothing to answer
		}
		turns = append(turns, acc{fromBot: t.FromBot, parts: []string{text}})
	}
	// The last message must be the user's question.
	for len(turns) > 0 && turns[len(turns)-1].fromBot {
		turns = turns[:len(turns)-1]
	}

	out := make([]mergedTurn, 0, len(turns))
	for _, t := range turns {
		out = append(out, mergedTurn{
			fromBot: t.fromBot,
			text:    strings.Join(t.parts, "\n\n"),
		})
	}
	return out
}
