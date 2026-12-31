package main

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"google.golang.org/genai"
)

type geminiLLM struct {
	client *genai.Client
	cfg    *Config
}

func newGeminiLLM(cfg *Config) (*geminiLLM, error) {
	cc := &genai.ClientConfig{
		APIKey:  cfg.GeminiAPIKey,
		Backend: genai.BackendGeminiAPI,
	}
	if cfg.GeminiBaseURL != "" {
		cc.HTTPOptions = genai.HTTPOptions{BaseURL: cfg.GeminiBaseURL}
	}
	client, err := genai.NewClient(context.Background(), cc)
	if err != nil {
		return nil, fmt.Errorf("creating Gemini API client: %w", err)
	}
	return &geminiLLM{client: client, cfg: cfg}, nil
}

func (g *geminiLLM) CheckAccess(ctx context.Context) error {
	if _, err := g.client.Models.Get(ctx, g.cfg.Model, nil); err != nil {
		return fmt.Errorf("checking Gemini API access for model %q: %w", g.cfg.Model, err)
	}
	return nil
}

func (g *geminiLLM) NewChat(system string, tools []llmToolDef, history []Turn) llmChat {
	turns := mergeHistory(history)
	contents := make([]*genai.Content, 0, len(turns))
	for _, t := range turns {
		role := genai.Role(genai.RoleUser)
		if t.fromBot {
			role = genai.Role(genai.RoleModel)
		}
		contents = append(contents, genai.NewContentFromText(t.text, role))
	}

	var genaiTools []*genai.Tool
	if len(tools) > 0 {
		decls := make([]*genai.FunctionDeclaration, 0, len(tools))
		for _, d := range tools {
			props := d.Properties
			if props == nil {
				props = map[string]any{}
			}
			schema := map[string]any{
				"type":                 "object",
				"properties":           props,
				"additionalProperties": false,
			}
			if len(d.Required) > 0 {
				schema["required"] = d.Required
			}
			decls = append(decls, &genai.FunctionDeclaration{
				Name:                 d.Name,
				Description:          d.Description,
				ParametersJsonSchema: schema,
			})
		}
		genaiTools = []*genai.Tool{{FunctionDeclarations: decls}}
	}

	return &geminiChat{
		client: g.client,
		model:  g.cfg.Model,
		config: &genai.GenerateContentConfig{
			SystemInstruction: genai.NewContentFromText(system, genai.RoleUser),
			Tools:             genaiTools,
			MaxOutputTokens:   int32(g.cfg.MaxTokens),
			ThinkingConfig:    geminiThinkingConfig(g.cfg.Model, g.cfg.Effort),
		},
		contents: contents,
	}
}

func (g *geminiLLM) Title(ctx context.Context, system, convo string) (llmResponse, error) {
	contents := []*genai.Content{
		genai.NewContentFromText("<conversation>\n"+convo+"\n</conversation>", genai.RoleUser),
	}
	cfg := &genai.GenerateContentConfig{
		SystemInstruction: genai.NewContentFromText(system, genai.RoleUser),
		MaxOutputTokens:   titleMaxTokens,
		ThinkingConfig:    geminiThinkingConfig(g.cfg.Model, "low"),
	}
	resp, err := g.client.Models.GenerateContent(ctx, g.cfg.Model, contents, cfg)
	if err != nil {
		return llmResponse{}, err
	}
	parsed, _ := parseGeminiResponse(resp)
	return parsed, nil
}

type geminiChat struct {
	client   *genai.Client
	model    string
	config   *genai.GenerateContentConfig
	contents []*genai.Content
}

func (c *geminiChat) Send(ctx context.Context) (llmResponse, error) {
	resp, err := c.client.Models.GenerateContent(ctx, c.model, c.contents, c.config)
	if err != nil {
		return llmResponse{}, err
	}
	parsed, modelContent := parseGeminiResponse(resp)
	if modelContent != nil {
		// Preserve the model's exact Content (including thought signatures on
		// Parts) so subsequent tool rounds stay valid.
		if modelContent.Role == "" {
			modelContent.Role = genai.RoleModel
		}
		c.contents = append(c.contents, modelContent)
	}
	return parsed, nil
}

func (c *geminiChat) AppendToolResults(results []llmToolResult) {
	parts := make([]*genai.Part, 0, len(results))
	for _, r := range results {
		payload := map[string]any{"output": r.Content}
		if r.IsError {
			payload = map[string]any{"error": r.Content}
		}
		parts = append(parts, &genai.Part{
			FunctionResponse: &genai.FunctionResponse{
				ID:       r.ID,
				Name:     r.Name,
				Response: payload,
			},
		})
	}
	c.contents = append(c.contents, genai.NewContentFromParts(parts, genai.RoleUser))
}

func parseGeminiResponse(resp *genai.GenerateContentResponse) (llmResponse, *genai.Content) {
	var usage llmUsage
	if u := resp.UsageMetadata; u != nil {
		cacheRead := int64(u.CachedContentTokenCount)
		// PromptTokenCount is the total effective prompt size (including cached
		// tokens), so subtract cached tokens to get uncached input.
		input := max(int64(u.PromptTokenCount)-cacheRead, 0)
		usage = llmUsage{
			InputTokens:     input,
			CacheReadTokens: cacheRead,
			OutputTokens:    int64(u.CandidatesTokenCount) + int64(u.ThoughtsTokenCount),
		}
	}

	if len(resp.Candidates) == 0 {
		stop := stopEndTurn
		if resp.PromptFeedback != nil && resp.PromptFeedback.BlockReason != "" {
			stop = stopRefusal
		}
		return llmResponse{StopReason: stop, Usage: usage}, nil
	}

	cand := resp.Candidates[0]
	var textParts []string
	var toolCalls []llmToolCall
	if cand.Content != nil {
		for _, p := range cand.Content.Parts {
			if p == nil {
				continue
			}
			if !p.Thought {
				if t := strings.TrimSpace(p.Text); t != "" {
					textParts = append(textParts, t)
				}
			}
			if fc := p.FunctionCall; fc != nil {
				raw := json.RawMessage("{}")
				if fc.Args != nil {
					if b, err := json.Marshal(fc.Args); err == nil {
						raw = b
					}
				}
				toolCalls = append(toolCalls, llmToolCall{
					ID:    fc.ID,
					Name:  fc.Name,
					Input: raw,
				})
			}
		}
	}

	stop := stopEndTurn
	switch {
	case len(toolCalls) > 0:
		stop = stopToolUse
	case cand.FinishReason == genai.FinishReasonMaxTokens:
		stop = stopMaxTokens
	case isGeminiRefusal(cand.FinishReason):
		stop = stopRefusal
	}

	return llmResponse{
		Text:       strings.Join(textParts, "\n\n"),
		ToolCalls:  toolCalls,
		StopReason: stop,
		Usage:      usage,
	}, cand.Content
}

func isGeminiRefusal(r genai.FinishReason) bool {
	switch r {
	case genai.FinishReasonSafety,
		genai.FinishReasonRecitation,
		genai.FinishReasonBlocklist,
		genai.FinishReasonProhibitedContent,
		genai.FinishReasonSPII,
		genai.FinishReasonModelArmor:
		return true
	default:
		return false
	}
}

// geminiThinkingConfig maps LLM_EFFORT onto Gemini's thinking controls.
// Gemini 2.5 models use numeric ThinkingBudget; Gemini 3+ models use
// discrete ThinkingLevel values (and reject ThinkingBudget on newer families).
func geminiThinkingConfig(model, effort string) *genai.ThinkingConfig {
	name := strings.TrimPrefix(strings.ToLower(model), "models/")
	if strings.HasPrefix(name, "gemini-2.5-") {
		var budget int32
		switch effort {
		case "low":
			budget = 1024
		case "medium":
			budget = 4096
		case "high":
			budget = 16384
		case "xhigh", "max":
			budget = 24576
		default:
			return nil
		}
		return &genai.ThinkingConfig{ThinkingBudget: &budget}
	}

	var level genai.ThinkingLevel
	switch effort {
	case "low":
		level = genai.ThinkingLevelLow
	case "medium":
		level = genai.ThinkingLevelMedium
	case "high":
		level = genai.ThinkingLevelHigh
	case "xhigh", "max":
		level = genai.ThinkingLevelXhigh
	default:
		return nil
	}
	return &genai.ThinkingConfig{ThinkingLevel: level}
}
