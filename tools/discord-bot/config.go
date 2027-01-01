package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// GameServer is one game server the bot can answer about: its stats-api
// deployment and its Source query (A2S) address.
type GameServer struct {
	// Name is the label users and the model use ("main", "test").
	Name string `json:"name"`
	// Description is a short note for the model, e.g. "the public server" or
	// "where balance changes are tried first".
	Description string `json:"description"`
	// StatsAPIURL is the stats-api base URL including any BASE_PATH, e.g.
	// "http://stats-api.insurgency.svc/test". Empty disables stats for it.
	StatsAPIURL string `json:"stats_api_url"`
	// PublicStatsAPIURL is the address users can reach the same stats API at
	// (including any BASE_PATH), shared when they ask how to use the API.
	// Empty means the API is not public for this server.
	PublicStatsAPIURL string `json:"public_stats_api_url"`
	// QueryAddress is the game server's host:port for A2S queries (the game
	// port; Source answers queries on it). Empty disables live status for it.
	QueryAddress string `json:"query_address"`
	// StatsDBSchema is the Postgres schema holding this server's stats tables
	// in the STATS_DB_URL database, for the query_stats tool. Empty leaves the
	// server out of query_stats.
	StatsDBSchema string `json:"stats_db_schema"`
	// LoadoutDBSchema is the Postgres schema holding this server's saved
	// loadouts in the LOADOUT_DB_URL database, for get_saved_loadouts. Empty
	// leaves the server out of it.
	LoadoutDBSchema string `json:"loadout_db_schema"`
	// LoadoutCodes adds a code to each loadout the bot suggests, which players
	// type as !loadcode <code> in game to buy it. Set it once the server runs
	// a LoadoutSaverSlots with sm_loadcode.
	LoadoutCodes bool `json:"loadout_codes"`
}

// UserLimit overrides the default limits for one Discord user. A nil field
// keeps the default; 0 means no limit.
type UserLimit struct {
	QuestionsPerHour *int `json:"questions_per_hour"`
	IssuesPerDay     *int `json:"issues_per_day"`
	// Note is free text for whoever maintains the list ("server owner").
	Note string `json:"note"`
}

// Config is the bot's runtime configuration, read from the environment.
type Config struct {
	DiscordToken string
	// ChannelIDs are the channels the bot answers @mentions in, from the
	// comma-separated DISCORD_CHANNEL_ID. Follow-ups in the threads it starts
	// there need no mention.
	ChannelIDs []string

	// StatsDBURL is the connection string for read-only SQL access to the
	// stats database (query_stats). Empty disables the tool. Unset parts come
	// from the libpq PG* environment variables.
	StatsDBURL string

	// LoadoutDBURL is the read-only connection string for the loadoutsaver
	// database (get_saved_loadouts). Empty disables the tool.
	LoadoutDBURL string

	// TraceBucket reads the round traces for map_playback's movement, from
	// TRACE_S3_ENDPOINT, TRACE_S3_BUCKET, TRACE_S3_REGION and the bucket's
	// AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY. Nil without an endpoint.
	TraceBucket *traceBucket

	// Servers is keyed by GameServer.Name; ServerOrder keeps the configured
	// order for prompts and tool enums, and its first entry is the default.
	Servers     map[string]GameServer
	ServerOrder []string

	// LLMProvider selects the model backend: providerAnthropic or providerGemini.
	LLMProvider string
	// LLMAuth records how the bot authenticates to the configured LLM API:
	// authAPIKey or authWorkloadIdentity.
	LLMAuth string
	// GeminiAPIKey is the Google AI Studio / Gemini API key (when LLMProvider is gemini).
	GeminiAPIKey string
	// GeminiBaseURL optionally overrides the Gemini API endpoint (tests/proxies).
	GeminiBaseURL string

	Model     string
	Effort    string
	MaxTokens int64
	// MaxToolRounds caps model<->tool round trips per question.
	MaxToolRounds int
	// TokensPerQuestion caps the tokens processed for one question across all
	// rounds, with cache reads counted at a tenth (see weightedTokens); 0 means
	// no cap. Reaching it ends the lookups and the model answers with what it
	// has.
	TokensPerQuestion int
	// MaxContextTokens caps the size of any single model call's input. The
	// default keeps every call under the 100K-token prompt size above which
	// Claude Haiku 5.5 charges a higher rate.
	MaxContextTokens int
	// MaxToolCallsPerRound caps how many tool calls run from one response.
	MaxToolCallsPerRound int
	// HistoryMessages caps how many thread messages are sent as context.
	HistoryMessages int
	// ThreadTitles has the model rename each thread the bot starts, with a
	// small separate call, instead of keeping the question's first words.
	ThreadTitles bool
	// ThreadArchiveMinutes is the auto-archive duration of the threads the bot
	// starts: 60, 1440, 4320 or 10080, the only values Discord accepts.
	ThreadArchiveMinutes int

	// GitHub App credentials. Issues are filed as the app ("name[bot]"), not
	// as any person. The installation is looked up from the repo at startup
	// unless GitHubInstallationID is set.
	GitHubAppID          int64
	GitHubAppPrivateKey  []byte
	GitHubInstallationID int64
	// githubAPIURL overrides https://api.github.com/ (tests only).
	githubAPIURL string
	// GitHubOwner/GitHubRepo is where bug reports and feature requests go.
	GitHubOwner string
	GitHubRepo  string
	// Labels applied to every filed issue, plus one per kind.
	IssueLabels   []string
	BugLabel      string
	FeatureLabel  string
	IssuesEnabled bool

	// Per-user limits: questions per hour, and issues filed per day.
	QuestionsPerHour int
	IssuesPerDay     int
	// MaxConcurrent caps questions being answered at once across all users.
	MaxConcurrent int
	// UserLimits overrides the per-user limits, keyed by Discord user ID.
	UserLimits map[string]UserLimit

	// ChannelDescriptions describe channels for the model, keyed by channel
	// ID. They are optional: the bot reads every channel it can access, and
	// falls back to the channel's topic when there is no description here.
	ChannelDescriptions map[string]string

	HealthAddr string
	// MetricsAddr serves Prometheus /metrics, kept off the health listener.
	MetricsAddr string
	// ModelPricingURL is a models.dev-compatible JSON catalog used to derive
	// discordbot_model_cost_usd_total. Empty disables cost estimation.
	ModelPricingURL     string
	ModelPricingRefresh time.Duration
	A2STimeout          time.Duration
}

func getEnv(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok && strings.TrimSpace(v) != "" {
		return strings.TrimSpace(v)
	}
	return fallback
}

func getEnvInt(key string, fallback int) (int, error) {
	raw := getEnv(key, "")
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.Atoi(raw)
	if err != nil || v < 0 {
		return 0, fmt.Errorf("%s must be a non-negative integer, got %q", key, raw)
	}
	return v, nil
}

func getEnvBool(key string, fallback bool) (bool, error) {
	raw := getEnv(key, "")
	if raw == "" {
		return fallback, nil
	}
	v, err := strconv.ParseBool(raw)
	if err != nil {
		return false, fmt.Errorf("%s must be true or false, got %q", key, raw)
	}
	return v, nil
}

func splitList(raw string) []string {
	var out []string
	for part := range strings.SplitSeq(raw, ",") {
		if part = strings.TrimSpace(part); part != "" {
			out = append(out, part)
		}
	}
	return out
}

// ParseConfig reads and validates the configuration. Every problem is
// reported at once so a misconfigured deployment fails with the full list.
func ParseConfig() (*Config, error) {
	var errs []error
	c := &Config{
		DiscordToken:  getEnv("DISCORD_TOKEN", ""),
		ChannelIDs:    splitList(getEnv("DISCORD_CHANNEL_ID", "")),
		LLMProvider:   strings.ToLower(getEnv("LLM_PROVIDER", "")),
		GeminiBaseURL: getEnv("GEMINI_BASE_URL", ""),
		Model:         getEnv("LLM_MODEL", ""),
		Effort:        getEnv("LLM_EFFORT", "low"),
		IssueLabels:   splitList(getEnv("GITHUB_ISSUE_LABELS", "from-discord")),
		BugLabel:      getEnv("GITHUB_BUG_LABEL", "bug"),
		FeatureLabel:  getEnv("GITHUB_FEATURE_LABEL", "enhancement"),
		HealthAddr:    getEnv("HEALTH_ADDR", ":8080"),
		StatsDBURL:      getEnv("STATS_DB_URL", ""),
		LoadoutDBURL:    getEnv("LOADOUT_DB_URL", ""),
		MetricsAddr:     getEnv("METRICS_ADDR", ":9090"),
		ModelPricingURL: getEnv("MODEL_PRICING_URL", defaultModelPricingURL),
		Servers:         map[string]GameServer{},
	}

	if c.DiscordToken == "" {
		errs = append(errs, errors.New("DISCORD_TOKEN is required"))
	}
	if len(c.ChannelIDs) == 0 {
		errs = append(errs, errors.New("DISCORD_CHANNEL_ID is required"))
	}
	for _, id := range c.ChannelIDs {
		if _, err := strconv.ParseUint(id, 10, 64); err != nil {
			errs = append(errs, fmt.Errorf("DISCORD_CHANNEL_ID: %q is not a Discord channel ID (want IDs separated by commas)", id))
		}
	}

	switch c.Effort {
	case "low", "medium", "high", "xhigh", "max":
	default:
		errs = append(errs, fmt.Errorf("LLM_EFFORT must be one of low, medium, high, xhigh, max; got %q", c.Effort))
	}

	maxTokens, err := getEnvInt("LLM_MAX_TOKENS", 8000)
	errs = append(errs, err)
	c.MaxTokens = int64(maxTokens)
	c.MaxToolRounds, err = getEnvInt("LLM_MAX_TOOL_ROUNDS", 8)
	errs = append(errs, err)
	c.TokensPerQuestion, err = getEnvInt("LLM_TOKENS_PER_QUESTION", 150000)
	errs = append(errs, err)
	c.MaxContextTokens, err = getEnvInt("LLM_MAX_CONTEXT_TOKENS", 80000)
	errs = append(errs, err)
	c.MaxToolCallsPerRound, err = getEnvInt("LLM_MAX_TOOL_CALLS_PER_ROUND", 4)
	errs = append(errs, err)
	c.HistoryMessages, err = getEnvInt("HISTORY_MESSAGES", 40)
	errs = append(errs, err)
	c.ThreadTitles, err = getEnvBool("THREAD_TITLES", true)
	errs = append(errs, err)
	c.ThreadArchiveMinutes, err = getEnvInt("THREAD_AUTO_ARCHIVE_MINUTES", 60)
	errs = append(errs, err)
	if err == nil {
		switch c.ThreadArchiveMinutes {
		case 60, 1440, 4320, 10080:
		default:
			errs = append(errs, fmt.Errorf("THREAD_AUTO_ARCHIVE_MINUTES must be 60, 1440, 4320 or 10080, got %d", c.ThreadArchiveMinutes))
		}
	}
	c.QuestionsPerHour, err = getEnvInt("RATE_LIMIT_QUESTIONS_PER_HOUR", 20)
	errs = append(errs, err)
	c.IssuesPerDay, err = getEnvInt("RATE_LIMIT_ISSUES_PER_DAY", 5)
	errs = append(errs, err)
	c.MaxConcurrent, err = getEnvInt("MAX_CONCURRENT_QUESTIONS", 4)
	errs = append(errs, err)
	if c.MaxConcurrent == 0 {
		c.MaxConcurrent = 1
	}
	timeoutMS, err := getEnvInt("A2S_TIMEOUT_MS", 3000)
	errs = append(errs, err)
	c.A2STimeout = time.Duration(timeoutMS) * time.Millisecond

	if strings.EqualFold(c.ModelPricingURL, "none") || strings.EqualFold(c.ModelPricingURL, "off") {
		c.ModelPricingURL = ""
	}
	if c.ModelPricingURL != "" {
		u, err := url.Parse(c.ModelPricingURL)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			errs = append(errs, fmt.Errorf("MODEL_PRICING_URL must be an http or https URL with a host, got %q", c.ModelPricingURL))
		}
	}
	c.ModelPricingRefresh = defaultModelPricingRefresh
	if rawRefresh := getEnv("MODEL_PRICING_REFRESH", ""); rawRefresh != "" {
		d, err := time.ParseDuration(rawRefresh)
		if err != nil || d < minModelPricingRefresh {
			errs = append(errs, fmt.Errorf("MODEL_PRICING_REFRESH must be a duration of at least %s, got %q", minModelPricingRefresh, rawRefresh))
		} else {
			c.ModelPricingRefresh = d
		}
	}

	errs = append(errs, c.parseLLMAuth())
	errs = append(errs, c.parseGitHub())
	errs = append(errs, c.parseUserLimits())
	errs = append(errs, c.parseChannelDescriptions())

	// SERVERS is a JSON array of GameServer objects.
	raw := getEnv("SERVERS", "")
	if raw == "" {
		errs = append(errs, errors.New("SERVERS is required (JSON array of {name, description, stats_api_url, query_address})"))
	} else {
		var servers []GameServer
		if err := json.Unmarshal([]byte(raw), &servers); err != nil {
			errs = append(errs, fmt.Errorf("SERVERS is not valid JSON: %w", err))
		}
		for _, s := range servers {
			s.Name = strings.ToLower(strings.TrimSpace(s.Name))
			s.StatsAPIURL = strings.TrimRight(s.StatsAPIURL, "/")
			s.PublicStatsAPIURL = strings.TrimRight(strings.TrimSpace(s.PublicStatsAPIURL), "/")
			s.StatsDBSchema = strings.TrimSpace(s.StatsDBSchema)
			s.LoadoutDBSchema = strings.TrimSpace(s.LoadoutDBSchema)
			switch {
			case s.Name == "":
				errs = append(errs, errors.New("SERVERS: every server needs a name"))
			case c.Servers[s.Name].Name != "":
				errs = append(errs, fmt.Errorf("SERVERS: duplicate server name %q", s.Name))
			case s.PublicStatsAPIURL != "" && !isHTTPURL(s.PublicStatsAPIURL):
				errs = append(errs, fmt.Errorf("SERVERS: server %q public_stats_api_url must be an http(s) URL, got %q", s.Name, s.PublicStatsAPIURL))
			case s.StatsAPIURL == "" && s.QueryAddress == "":
				errs = append(errs, fmt.Errorf("SERVERS: server %q has neither stats_api_url nor query_address", s.Name))
			default:
				c.Servers[s.Name] = s
				c.ServerOrder = append(c.ServerOrder, s.Name)
			}
		}
		if len(servers) > 0 && len(c.ServerOrder) == 0 {
			errs = append(errs, errors.New("SERVERS: no usable servers"))
		}
	}

	if endpoint := getEnv("TRACE_S3_ENDPOINT", ""); endpoint != "" {
		b := &traceBucket{Endpoint: endpoint, Bucket: getEnv("TRACE_S3_BUCKET", "tug2-traces"), Region: getEnv("TRACE_S3_REGION", "us-east-1"),
			AccessKey: getEnv("AWS_ACCESS_KEY_ID", ""), SecretKey: getEnv("AWS_SECRET_ACCESS_KEY", ""),
			Client: &http.Client{Timeout: traceLoadDeadline}}
		if u, err := url.Parse(endpoint); err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			errs = append(errs, fmt.Errorf("TRACE_S3_ENDPOINT: %q is not scheme://host[:port]", endpoint))
		}
		if b.AccessKey == "" || b.SecretKey == "" {
			errs = append(errs, errors.New("TRACE_S3_ENDPOINT needs AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY (the trace bucket's credentials)"))
		}
		c.TraceBucket = b
	}

	if err := errors.Join(errs...); err != nil {
		return nil, err
	}
	return c, nil
}

// LLM API authentication modes.
const (
	authAPIKey           = "api_key"
	authWorkloadIdentity = "workload_identity"
)

// Environment variables the Anthropic SDK reads for workload identity federation.
var wifRequired = []string{"ANTHROPIC_FEDERATION_RULE_ID", "ANTHROPIC_ORGANIZATION_ID"}

// parseLLMAuth resolves LLM_PROVIDER (auto-detecting when unset), sets the
// provider's default LLM_MODEL if none was given, and validates credentials.
func (c *Config) parseLLMAuth() error {
	isSet := func(key string) bool { return strings.TrimSpace(os.Getenv(key)) != "" }

	hasAnthropicCreds := isSet("ANTHROPIC_API_KEY")
	for _, key := range append(wifRequired, "ANTHROPIC_IDENTITY_TOKEN_FILE", "ANTHROPIC_IDENTITY_TOKEN",
		"ANTHROPIC_SERVICE_ACCOUNT_ID", "ANTHROPIC_WORKSPACE_ID") {
		if isSet(key) {
			hasAnthropicCreds = true
			break
		}
	}
	hasGeminiCreds := isSet("GEMINI_API_KEY") || isSet("GOOGLE_API_KEY")

	if c.LLMProvider == "" {
		modelLower := strings.ToLower(c.Model)
		looksGeminiModel := strings.HasPrefix(modelLower, "gemini-") || strings.HasPrefix(modelLower, "models/gemini-")
		switch {
		case looksGeminiModel:
			c.LLMProvider = providerGemini
		case hasGeminiCreds && hasAnthropicCreds:
			return errors.New("both Anthropic and Gemini credentials are set; set LLM_PROVIDER to \"anthropic\" or \"gemini\" to choose one")
		case hasGeminiCreds:
			c.LLMProvider = providerGemini
		default:
			c.LLMProvider = providerAnthropic
		}
	}

	switch c.LLMProvider {
	case providerAnthropic:
		if c.Model == "" {
			c.Model = defaultAnthropicModel
		}
		return c.parseAnthropicAuth()
	case providerGemini:
		if c.Model == "" {
			c.Model = defaultGeminiModel
		}
		return c.parseGeminiAuth()
	default:
		return fmt.Errorf("LLM_PROVIDER must be one of %s, %s; got %q", providerAnthropic, providerGemini, c.LLMProvider)
	}
}

// parseGeminiAuth validates the Gemini Developer API key (from Google AI Studio).
func (c *Config) parseGeminiAuth() error {
	geminiKey := getEnv("GEMINI_API_KEY", "")
	googleKey := getEnv("GOOGLE_API_KEY", "")
	switch {
	case geminiKey != "" && googleKey != "" && geminiKey != googleKey:
		return errors.New("both GEMINI_API_KEY and GOOGLE_API_KEY are set with different values; set only GEMINI_API_KEY")
	case geminiKey != "":
		c.GeminiAPIKey = geminiKey
	case googleKey != "":
		c.GeminiAPIKey = googleKey
	default:
		return errors.New("credentials for the Gemini API are required: set GEMINI_API_KEY (or GOOGLE_API_KEY)")
	}
	c.LLMAuth = authAPIKey
	return nil
}

// parseAnthropicAuth picks the Claude API credential: an API key, or workload
// identity federation (WIF), where the SDK exchanges a workload's OIDC token
// (e.g. a Kubernetes service account token) for short-lived API access.
//
// The SDK walks its own credential chain and the first source set wins: an
// API key or auth token silently beats WIF, and a named profile beats it too.
// So exactly one method must be configured, and WIF must be complete;
// anything ambiguous or partial is a startup error rather than a surprise.
func (c *Config) parseAnthropicAuth() error {
	isSet := func(key string) bool { return strings.TrimSpace(os.Getenv(key)) != "" }

	var wifSet, wifMissing []string
	for _, key := range append(wifRequired, "ANTHROPIC_IDENTITY_TOKEN_FILE", "ANTHROPIC_IDENTITY_TOKEN",
		"ANTHROPIC_SERVICE_ACCOUNT_ID", "ANTHROPIC_WORKSPACE_ID") {
		if isSet(key) {
			wifSet = append(wifSet, key)
		}
	}
	for _, key := range wifRequired {
		if !isSet(key) {
			wifMissing = append(wifMissing, key)
		}
	}
	tokenFile, tokenInline := os.Getenv("ANTHROPIC_IDENTITY_TOKEN_FILE"), os.Getenv("ANTHROPIC_IDENTITY_TOKEN")
	if tokenFile == "" && tokenInline == "" {
		wifMissing = append(wifMissing, "ANTHROPIC_IDENTITY_TOKEN_FILE (or ANTHROPIC_IDENTITY_TOKEN)")
	}

	apiKey := isSet("ANTHROPIC_API_KEY")
	switch {
	case len(wifSet) == 0 && !apiKey:
		return errors.New("credentials for the Claude API are required: set ANTHROPIC_API_KEY, or configure workload identity federation " +
			"(ANTHROPIC_FEDERATION_RULE_ID, ANTHROPIC_ORGANIZATION_ID and ANTHROPIC_IDENTITY_TOKEN_FILE)")
	case len(wifSet) > 0 && apiKey:
		return fmt.Errorf("both ANTHROPIC_API_KEY and workload identity settings (%s) are set; the API key would silently win, so set only one",
			strings.Join(wifSet, ", "))
	case apiKey:
		c.LLMAuth = authAPIKey
		return nil
	}

	var errs []error
	if len(wifMissing) > 0 {
		errs = append(errs, fmt.Errorf("workload identity federation is partly configured; missing %s", strings.Join(wifMissing, ", ")))
	}
	for _, key := range []string{"ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_PROFILE"} {
		if isSet(key) {
			errs = append(errs, fmt.Errorf("%s is set and would take precedence over workload identity federation; unset it", key))
		}
	}
	if tokenFile != "" && tokenInline != "" {
		errs = append(errs, errors.New("set only one of ANTHROPIC_IDENTITY_TOKEN_FILE and ANTHROPIC_IDENTITY_TOKEN"))
	}
	// The SDK reads the file on every token exchange (so a rotated
	// Kubernetes token is picked up); check it is there at startup.
	if tokenFile != "" {
		if data, err := os.ReadFile(tokenFile); err != nil {
			errs = append(errs, fmt.Errorf("reading ANTHROPIC_IDENTITY_TOKEN_FILE: %w", err))
		} else if strings.TrimSpace(string(data)) == "" {
			errs = append(errs, errors.New("ANTHROPIC_IDENTITY_TOKEN_FILE is empty"))
		}
	}
	if len(errs) > 0 {
		return errors.Join(errs...)
	}
	c.LLMAuth = authWorkloadIdentity
	return nil
}

// parseGitHub reads the repository and GitHub App settings. Issue tools are
// offered only when the repo and the app are both configured, so the bot
// still runs for stats alone.
func (c *Config) parseGitHub() error {
	var errs []error
	if repo := getEnv("GITHUB_REPO", ""); repo != "" {
		owner, name, ok := strings.Cut(repo, "/")
		if !ok || owner == "" || name == "" || strings.Contains(name, "/") {
			errs = append(errs, fmt.Errorf("GITHUB_REPO must be owner/name, got %q", repo))
		}
		c.GitHubOwner, c.GitHubRepo = owner, name
	}

	if raw := getEnv("GITHUB_APP_ID", ""); raw != "" {
		id, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || id <= 0 {
			errs = append(errs, fmt.Errorf("GITHUB_APP_ID must be a positive integer, got %q", raw))
		}
		c.GitHubAppID = id
	}
	if raw := getEnv("GITHUB_APP_INSTALLATION_ID", ""); raw != "" {
		id, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || id <= 0 {
			errs = append(errs, fmt.Errorf("GITHUB_APP_INSTALLATION_ID must be a positive integer, got %q", raw))
		}
		c.GitHubInstallationID = id
	}

	// The key is a PEM file, normally a mounted secret; the inline variable is
	// for environments that can only pass strings.
	keyFile, keyInline := getEnv("GITHUB_APP_PRIVATE_KEY_FILE", ""), os.Getenv("GITHUB_APP_PRIVATE_KEY")
	switch {
	case keyFile != "" && keyInline != "":
		errs = append(errs, errors.New("set only one of GITHUB_APP_PRIVATE_KEY_FILE and GITHUB_APP_PRIVATE_KEY"))
	case keyFile != "":
		key, err := os.ReadFile(keyFile)
		if err != nil {
			errs = append(errs, fmt.Errorf("reading GITHUB_APP_PRIVATE_KEY_FILE: %w", err))
		}
		c.GitHubAppPrivateKey = key
	case keyInline != "":
		c.GitHubAppPrivateKey = []byte(keyInline)
	}

	appSet := c.GitHubAppID != 0 || len(c.GitHubAppPrivateKey) > 0
	switch {
	case appSet && (c.GitHubAppID == 0 || len(c.GitHubAppPrivateKey) == 0):
		errs = append(errs, errors.New("GITHUB_APP_ID and a GitHub App private key must be set together"))
	case appSet && c.GitHubRepo == "":
		errs = append(errs, errors.New("GITHUB_REPO is required when a GitHub App is configured"))
	}
	c.IssuesEnabled = appSet && c.GitHubRepo != "" && len(errs) == 0
	return errors.Join(errs...)
}

// isHTTPURL reports whether s is an absolute http or https URL with a host and
// no query or fragment, so base URL + path builds a valid link.
func isHTTPURL(s string) bool {
	u, err := url.Parse(s)
	return err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Host != "" && u.RawQuery == "" && u.Fragment == ""
}

// hasPublicStatsAPI reports whether any server shares its stats API publicly.
func (c *Config) hasPublicStatsAPI() bool {
	for _, s := range c.Servers {
		if s.PublicStatsAPIURL != "" {
			return true
		}
	}
	return false
}

// isSnowflake reports whether s looks like a Discord ID.
func isSnowflake(s string) bool {
	_, err := strconv.ParseUint(s, 10, 64)
	return err == nil && len(s) >= 15
}

// readJSONSetting reads a JSON setting given either inline (key) or as a file
// (key_FILE, e.g. a mounted ConfigMap). It returns nil when neither is set.
func readJSONSetting(key string) ([]byte, error) {
	inline, file := getEnv(key, ""), getEnv(key+"_FILE", "")
	switch {
	case inline != "" && file != "":
		return nil, fmt.Errorf("set only one of %s and %s_FILE", key, key)
	case file != "":
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, fmt.Errorf("reading %s_FILE: %w", key, err)
		}
		return data, nil
	case inline != "":
		return []byte(inline), nil
	}
	return nil, nil
}

// parseUserLimits reads USER_LIMITS: a JSON object mapping Discord user IDs to
// UserLimit overrides.
func (c *Config) parseUserLimits() error {
	c.UserLimits = map[string]UserLimit{}
	raw, err := readJSONSetting("USER_LIMITS")
	if err != nil || raw == nil {
		return err
	}
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c.UserLimits); err != nil {
		return fmt.Errorf("USER_LIMITS is not valid: %w", err)
	}
	var errs []error
	for id, limit := range c.UserLimits {
		if !isSnowflake(id) {
			errs = append(errs, fmt.Errorf("USER_LIMITS: %q is not a Discord user ID", id))
		}
		for _, v := range []*int{limit.QuestionsPerHour, limit.IssuesPerDay} {
			if v != nil && *v < 0 {
				errs = append(errs, fmt.Errorf("USER_LIMITS: limits for %s must be 0 (no limit) or more", id))
			}
		}
	}
	return errors.Join(errs...)
}

// parseChannelDescriptions reads CHANNEL_DESCRIPTIONS: a JSON object mapping
// Discord channel IDs to descriptions for the model.
func (c *Config) parseChannelDescriptions() error {
	c.ChannelDescriptions = map[string]string{}
	raw, err := readJSONSetting("CHANNEL_DESCRIPTIONS")
	if err != nil || raw == nil {
		return err
	}
	if err := json.Unmarshal(raw, &c.ChannelDescriptions); err != nil {
		return fmt.Errorf("CHANNEL_DESCRIPTIONS is not valid (want {\"<channel id>\": \"description\"}): %w", err)
	}
	var errs []error
	for id, desc := range c.ChannelDescriptions {
		if !isSnowflake(id) {
			errs = append(errs, fmt.Errorf("CHANNEL_DESCRIPTIONS: %q is not a Discord channel ID", id))
		}
		c.ChannelDescriptions[id] = strings.TrimSpace(desc)
	}
	return errors.Join(errs...)
}

// statsServers / queryServers list the servers with each capability, in
// configured order, for tool enums.
func (c *Config) statsServers() []string {
	var out []string
	for _, name := range c.ServerOrder {
		if c.Servers[name].StatsAPIURL != "" {
			out = append(out, name)
		}
	}
	return out
}

// statsDBServers are the servers query_stats can read: those with a stats
// schema, when the database is configured at all.
func (c *Config) statsDBServers() []string {
	var out []string
	if c.StatsDBURL == "" {
		return nil
	}
	for _, name := range c.ServerOrder {
		if c.Servers[name].StatsDBSchema != "" {
			out = append(out, name)
		}
	}
	return out
}

// loadoutDBServers are the servers get_saved_loadouts can read: those with a
// loadout schema, when the database is configured at all.
func (c *Config) loadoutDBServers() []string {
	var out []string
	if c.LoadoutDBURL == "" {
		return nil
	}
	for _, name := range c.ServerOrder {
		if c.Servers[name].LoadoutDBSchema != "" {
			out = append(out, name)
		}
	}
	return out
}

func (c *Config) queryServers() []string {
	var out []string
	for _, name := range c.ServerOrder {
		if c.Servers[name].QueryAddress != "" {
			out = append(out, name)
		}
	}
	return out
}
