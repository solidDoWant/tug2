package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/anthropics/anthropic-sdk-go/v2"
)

type anthropicLLM struct {
	client anthropic.Client
	cfg    *Config
}

func newAnthropicLLM(cfg *Config) *anthropicLLM {
	return &anthropicLLM{
		// The default client reads its credentials from the environment: an
		// API key, or workload identity federation (see Config.parseAnthropicAuth).
		client: anthropic.NewClient(),
		cfg:    cfg,
	}
}

func (a *anthropicLLM) CheckAccess(ctx context.Context) error {
	if _, err := a.client.Models.Get(ctx, a.cfg.Model, anthropic.ModelGetParams{}); err != nil {
		return fmt.Errorf("checking Claude API access for model %q: %w", a.cfg.Model, err)
	}
	return nil
}

func buildMessages(history []Turn) []anthropic.MessageParam {
	turns := mergeHistory(history)
	messages := make([]anthropic.MessageParam, 0, len(turns))
	for _, t := range turns {
		if t.fromBot {
			messages = append(messages, anthropic.NewAssistantMessage(anthropic.NewTextBlock(t.text)))
		} else {
			messages = append(messages, anthropic.NewUserMessage(anthropic.NewTextBlock(t.text)))
		}
	}
	return messages
}

func (a *anthropicLLM) NewChat(system string, tools []llmToolDef, history []Turn) llmChat {
	messages := buildMessages(history)

	toolParams := make([]anthropic.ToolUnionParam, 0, len(tools))
	for _, d := range tools {
		p := anthropic.ToolParam{
			Name:        d.Name,
			Description: anthropic.String(d.Description),
			InputSchema: anthropic.ToolInputSchemaParam{
				Properties:  d.Properties,
				Required:    d.Required,
				ExtraFields: map[string]any{"additionalProperties": false},
			},
		}
		toolParams = append(toolParams, anthropic.ToolUnionParam{OfTool: &p})
	}

	return &anthropicChat{
		client: a.client,
		params: anthropic.MessageNewParams{
			Model:     anthropic.Model(a.cfg.Model),
			MaxTokens: a.cfg.MaxTokens,
			System: []anthropic.TextBlockParam{{
				Text: system,
				// Cache the tools + system prompt; they never change at runtime.
				CacheControl: anthropic.NewCacheControlEphemeralParam(),
			}},
			Tools:        toolParams,
			OutputConfig: anthropic.OutputConfigParam{Effort: anthropic.OutputConfigEffort(a.cfg.Effort)},
			// Automatic caching: a breakpoint on the last block of every request,
			// so each tool round reads the conversation so far from the cache, and
			// a follow-up in the thread reads the shared history. The explicit
			// marker on the system prompt keeps a read point for tools + system
			// whatever happens in the messages. 5-minute TTL; reads refresh it.
			CacheControl: anthropic.NewCacheControlEphemeralParam(),
		},
		messages: messages,
	}
}

func (a *anthropicLLM) Title(ctx context.Context, system, convo string) (llmResponse, error) {
	resp, err := a.client.Messages.New(ctx, anthropic.MessageNewParams{
		Model:        anthropic.Model(a.cfg.Model),
		MaxTokens:    titleMaxTokens,
		System:       []anthropic.TextBlockParam{{Text: system}},
		OutputConfig: anthropic.OutputConfigParam{Effort: anthropic.OutputConfigEffortLow},
		Messages: []anthropic.MessageParam{
			anthropic.NewUserMessage(anthropic.NewTextBlock("<conversation>\n" + convo + "\n</conversation>")),
		},
	})
	if err != nil {
		return llmResponse{}, err
	}
	return parseAnthropicResponse(resp), nil
}

type anthropicChat struct {
	client   anthropic.Client
	params   anthropic.MessageNewParams
	messages []anthropic.MessageParam
}

func (c *anthropicChat) Send(ctx context.Context) (llmResponse, error) {
	c.params.Messages = c.messages
	resp, err := c.client.Messages.New(ctx, c.params)
	if err != nil {
		return llmResponse{}, err
	}
	// Keep the assistant turn exactly as returned (thinking blocks included)
	// before answering its tool calls.
	c.messages = append(c.messages, resp.ToParam())
	return parseAnthropicResponse(resp), nil
}

func (c *anthropicChat) AppendToolResults(results []llmToolResult) {
	blocks := make([]anthropic.ContentBlockParamUnion, 0, len(results))
	for _, r := range results {
		blocks = append(blocks, anthropic.NewToolResultBlock(r.ID, r.Content, r.IsError))
	}
	c.messages = append(c.messages, anthropic.NewUserMessage(blocks...))
}

func parseAnthropicResponse(resp *anthropic.Message) llmResponse {
	var textParts []string
	var toolCalls []llmToolCall
	for _, block := range resp.Content {
		switch b := block.AsAny().(type) {
		case anthropic.TextBlock:
			if t := strings.TrimSpace(b.Text); t != "" {
				textParts = append(textParts, t)
			}
		case anthropic.ToolUseBlock:
			toolCalls = append(toolCalls, llmToolCall{
				ID:    b.ID,
				Name:  b.Name,
				Input: json.RawMessage(b.JSON.Input.Raw()),
			})
		}
	}

	stop := stopEndTurn
	switch resp.StopReason {
	case anthropic.StopReasonToolUse:
		stop = stopToolUse
	case anthropic.StopReasonMaxTokens:
		stop = stopMaxTokens
	case anthropic.StopReasonRefusal:
		stop = stopRefusal
	}

	return llmResponse{
		Text:       strings.Join(textParts, "\n\n"),
		ToolCalls:  toolCalls,
		StopReason: stop,
		Usage: llmUsage{
			InputTokens:      resp.Usage.InputTokens,
			CacheReadTokens:  resp.Usage.CacheReadInputTokens,
			CacheWriteTokens: resp.Usage.CacheCreationInputTokens,
			OutputTokens:     resp.Usage.OutputTokens,
		},
	}
}
