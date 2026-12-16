package main

import (
	"encoding/json"
	"github.com/bwmarrin/discordgo"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestParseHostname(t *testing.T) {
	tests := []struct {
		hostname  string
		round     int
		maxRounds int
		objective string
		mapEnded  bool
	}{
		{"TUG GG 2 MAIN (2/5) [Cap 5/8]", 2, 5, "Cap 5/8", false},
		{"TUG GG 2 MAIN (1/5) [Caps 1/3, Caches 0/5]", 1, 5, "Caps 1/3, Caches 0/5", false},
		{"TUG GG 2 TEST (Map end)", 0, 0, "", true},
		{"Server (3)", 3, 0, "", false},
		{"Server (3/?) [Level 6]", 3, 0, "Level 6", false},
		{"Plain Server", 0, 0, "", false},
		// A "(n)" inside the base name is not round progress.
		{"Squad (2) Fun Server", 0, 0, "", false},
	}
	for _, tt := range tests {
		t.Run(tt.hostname, func(t *testing.T) {
			var s ServerStatus
			parseHostname(&s, tt.hostname)
			if s.Round != tt.round || s.MaxRounds != tt.maxRounds || s.Objective != tt.objective || s.MapEnded != tt.mapEnded {
				t.Errorf("got round=%d max=%d objective=%q ended=%v", s.Round, s.MaxRounds, s.Objective, s.MapEnded)
			}
		})
	}
}

func TestSplitMessage(t *testing.T) {
	if got := splitMessage("short", 100); len(got) != 1 || got[0] != "short" {
		t.Fatalf("short message split: %q", got)
	}

	long := strings.Repeat("line of text\n", 400)
	chunks := splitMessage(long, 500)
	for i, c := range chunks {
		if n := len([]rune(c)); n > 500 {
			t.Errorf("chunk %d has %d runes", i, n)
		}
	}
	if joined := strings.Join(chunks, "\n"); strings.Count(joined, "line of text") != 400 {
		t.Errorf("lost text when splitting")
	}

	// A code block split across chunks is closed and reopened.
	table := "```\n" + strings.Repeat("row | 123 | 456\n", 100) + "```"
	for i, c := range splitMessage(table, 400) {
		if strings.Count(c, "```")%2 != 0 {
			t.Errorf("chunk %d has an unbalanced code fence", i)
		}
	}
}

func TestBuildMessages(t *testing.T) {
	at := func(min int) time.Time { return time.Date(2026, 11, 10, 12, min, 0, 0, time.UTC) }
	history := []Turn{
		{FromBot: true, Text: "stray leading bot message"},
		{Author: "TestUserOne", Text: "what's my kd?", Posted: at(0)},
		{Author: "TestUserTwo", Text: "mine too", Posted: at(1)},
		{FromBot: true, Text: "Which in-game names?"},
		{Author: "TestUserOne", Text: "TestPlayerAlpha", Posted: at(2)},
		{FromBot: true, Text: "trailing bot message"},
	}

	type wireMsg struct {
		Role    string `json:"role"`
		Content []struct {
			Text string `json:"text"`
		} `json:"content"`
	}
	render := func(h []Turn) ([]wireMsg, []byte) {
		raw, err := json.Marshal(buildMessages(h))
		if err != nil {
			t.Fatal(err)
		}
		var wire []wireMsg
		if err := json.Unmarshal(raw, &wire); err != nil {
			t.Fatal(err)
		}
		return wire, raw
	}

	wire, raw := render(history)
	if len(wire) != 3 || wire[0].Role != "user" || wire[1].Role != "assistant" || wire[2].Role != "user" {
		t.Fatalf("want user/assistant/user, got %s", raw)
	}
	first := wire[0].Content[0].Text
	for _, want := range []string{"[2026-11-10 12:00 UTC] [TestUserOne]: what's my kd?", "[2026-11-10 12:01 UTC] [TestUserTwo]: mine too"} {
		if !strings.Contains(first, want) {
			t.Errorf("first message %q missing %q", first, want)
		}
	}

	// A follow-up must leave every earlier message byte-identical, so the
	// previous turn's cached prefix still matches.
	_, before := render(history[:5])
	_, after := render(append(append([]Turn{}, history...), Turn{Author: "TestUserOne", Text: "and on test?", Posted: at(9)}))
	prefix := strings.TrimSuffix(string(before), "]")
	if !strings.HasPrefix(string(after), prefix) {
		t.Errorf("history prefix changed on a follow-up:\nbefore %s\nafter  %s", before, after)
	}
}

func TestRateLimiter(t *testing.T) {
	now := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	r := NewRateLimiter(2, 1, nil)
	r.now = func() time.Time { return now }

	for i := range 2 {
		if ok, _ := r.AllowQuestion("u"); !ok {
			t.Fatalf("question %d rejected", i)
		}
	}
	if ok, wait := r.AllowQuestion("u"); ok || wait != time.Hour {
		t.Fatalf("third question: ok=%v wait=%v", ok, wait)
	}
	if ok, _ := r.AllowQuestion("other"); !ok {
		t.Fatalf("limits must be per user")
	}
	now = now.Add(time.Hour)
	if ok, _ := r.AllowQuestion("u"); !ok {
		t.Fatalf("window did not slide")
	}

	if ok, _ := r.AllowIssue("u"); !ok {
		t.Fatal("first issue rejected")
	}
	r.RefundIssue("u")
	if ok, _ := r.AllowIssue("u"); !ok {
		t.Fatal("refunded slot not returned")
	}
	if ok, _ := r.AllowIssue("u"); ok {
		t.Fatal("issue limit not enforced")
	}
}

func TestRateLimiterOverrides(t *testing.T) {
	zero, five := 0, 5
	r := NewRateLimiter(1, 1, map[string]UserLimit{
		"owner":  {QuestionsPerHour: &zero, IssuesPerDay: &zero}, // no limits
		"raised": {QuestionsPerHour: &five},                      // issues keep the default
	})

	for i := range 100 {
		if ok, _ := r.AllowQuestion("owner"); !ok {
			t.Fatalf("owner limited after %d questions", i)
		}
		if ok, _ := r.AllowIssue("owner"); !ok {
			t.Fatalf("owner limited after %d issues", i)
		}
	}
	for i := range 5 {
		if ok, _ := r.AllowQuestion("raised"); !ok {
			t.Fatalf("raised user limited after %d questions", i)
		}
	}
	if ok, _ := r.AllowQuestion("raised"); ok {
		t.Fatal("raised user's limit not enforced")
	}
	if ok, _ := r.AllowIssue("raised"); !ok {
		t.Fatal("raised user's first issue rejected")
	}
	if ok, _ := r.AllowIssue("raised"); ok {
		t.Fatal("raised user should keep the default issue limit")
	}
	if ok, _ := r.AllowQuestion("someone"); !ok {
		t.Fatal("default user's first question rejected")
	}
	if ok, _ := r.AllowQuestion("someone"); ok {
		t.Fatal("default limit not enforced")
	}
}

func TestParseConfigExtras(t *testing.T) {
	t.Setenv("DISCORD_TOKEN", "x")
	t.Setenv("ANTHROPIC_API_KEY", "test")
	t.Setenv("DISCORD_CHANNEL_ID", "1")
	t.Setenv("SERVERS", `[{"name":"main","query_address":"h:27000"}]`)
	t.Setenv("USER_LIMITS", `{"100000000000000001": {"questions_per_hour": 0, "issues_per_day": 0, "note": "owner"},
		"100000000000000002": {"questions_per_hour": 60}}`)
	t.Setenv("CHANNEL_DESCRIPTIONS", `{"100000000000000003": " server update notes "}`)

	cfg, err := ParseConfig()
	if err != nil {
		t.Fatal(err)
	}
	owner := cfg.UserLimits["100000000000000001"]
	if owner.QuestionsPerHour == nil || *owner.QuestionsPerHour != 0 || owner.IssuesPerDay == nil {
		t.Errorf("owner limits = %+v", owner)
	}
	if cfg.UserLimits["100000000000000002"].IssuesPerDay != nil {
		t.Errorf("omitted limit should stay nil (use the default)")
	}
	if cfg.ChannelDescriptions["100000000000000003"] != "server update notes" {
		t.Errorf("channel descriptions = %+v", cfg.ChannelDescriptions)
	}

	bad := map[string]string{
		"USER_LIMITS":          `{"not-an-id": {"questions_per_hour": 1}}`,
		"CHANNEL_DESCRIPTIONS": `{"changelog": "not an ID"}`,
	}
	for key, value := range bad {
		t.Run(key, func(t *testing.T) {
			t.Setenv(key, value)
			if _, err := ParseConfig(); err == nil || !strings.Contains(err.Error(), key) {
				t.Errorf("want an error naming %s, got %v", key, err)
			}
		})
	}
	t.Run("negative limit", func(t *testing.T) {
		t.Setenv("USER_LIMITS", `{"100000000000000001": {"issues_per_day": -1}}`)
		if _, err := ParseConfig(); err == nil {
			t.Error("negative limit accepted")
		}
	})
	t.Run("unknown field", func(t *testing.T) {
		t.Setenv("USER_LIMITS", `{"100000000000000001": {"questions_per_day": 5}}`)
		if _, err := ParseConfig(); err == nil {
			t.Error("typo'd field accepted")
		}
	})
}

func TestParseConfigGitHubApp(t *testing.T) {
	t.Setenv("DISCORD_TOKEN", "x")
	t.Setenv("ANTHROPIC_API_KEY", "test")
	t.Setenv("DISCORD_CHANNEL_ID", "1")
	t.Setenv("SERVERS", `[{"name":"main","query_address":"h:27000"}]`)

	keyFile := t.TempDir() + "/key.pem"
	if err := os.WriteFile(keyFile, []byte("not checked here"), 0o600); err != nil {
		t.Fatal(err)
	}

	t.Setenv("GITHUB_REPO", "example/repo")
	t.Setenv("GITHUB_APP_ID", "12345")
	t.Setenv("GITHUB_APP_PRIVATE_KEY_FILE", keyFile)
	cfg, err := ParseConfig()
	if err != nil {
		t.Fatal(err)
	}
	if !cfg.IssuesEnabled || cfg.GitHubAppID != 12345 || string(cfg.GitHubAppPrivateKey) != "not checked here" {
		t.Errorf("app config = enabled %v id %d", cfg.IssuesEnabled, cfg.GitHubAppID)
	}

	t.Run("id without key", func(t *testing.T) {
		t.Setenv("GITHUB_APP_PRIVATE_KEY_FILE", "")
		if _, err := ParseConfig(); err == nil {
			t.Error("app id without a key accepted")
		}
	})
	t.Run("both key sources", func(t *testing.T) {
		t.Setenv("GITHUB_APP_PRIVATE_KEY", "inline")
		if _, err := ParseConfig(); err == nil {
			t.Error("two key sources accepted")
		}
	})
	t.Run("no app means issues off", func(t *testing.T) {
		t.Setenv("GITHUB_APP_ID", "")
		t.Setenv("GITHUB_APP_PRIVATE_KEY_FILE", "")
		cfg, err := ParseConfig()
		if err != nil || cfg.IssuesEnabled {
			t.Errorf("err=%v enabled=%v", err, cfg != nil && cfg.IssuesEnabled)
		}
	})
}

func TestParseConfig(t *testing.T) {
	t.Setenv("DISCORD_TOKEN", "x")
	t.Setenv("ANTHROPIC_API_KEY", "test")
	t.Setenv("DISCORD_CHANNEL_ID", "1")
	t.Setenv("SERVERS", `[{"name":"Main","stats_api_url":"http://stats/","query_address":"h:27000"},{"name":"test","query_address":"h:27001"}]`)
	cfg, err := ParseConfig()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Model != "claude-haiku-5-5" || cfg.Effort != "low" {
		t.Errorf("model defaults = %q/%q", cfg.Model, cfg.Effort)
	}
	if got := cfg.statsServers(); len(got) != 1 || got[0] != "main" {
		t.Errorf("statsServers = %v", got)
	}
	if cfg.Servers["main"].StatsAPIURL != "http://stats" {
		t.Errorf("trailing slash not trimmed: %q", cfg.Servers["main"].StatsAPIURL)
	}
	if cfg.IssuesEnabled {
		t.Errorf("issues enabled without a token")
	}

	t.Setenv("LLM_EFFORT", "extreme")
	t.Setenv("GITHUB_APP_ID", "1")
	t.Setenv("GITHUB_REPO", "nope")
	if _, err := ParseConfig(); err == nil || !strings.Contains(err.Error(), "LLM_EFFORT") || !strings.Contains(err.Error(), "GITHUB_REPO must be") {
		t.Errorf("expected both errors reported, got %v", err)
	}
}

func TestParseConfigChannelIDs(t *testing.T) {
	t.Setenv("DISCORD_TOKEN", "x")
	t.Setenv("ANTHROPIC_API_KEY", "test")
	t.Setenv("SERVERS", `[{"name":"main","query_address":"h:27000"}]`)
	for _, tt := range []struct {
		raw  string
		want []string
		err  string
	}{
		{"100000000000000001", []string{"100000000000000001"}, ""},
		{" 100000000000000001 ,100000000000000002,  ", []string{"100000000000000001", "100000000000000002"}, ""},
		{" , ", nil, "DISCORD_CHANNEL_ID is required"},
		{"100000000000000001, #bot-questions", nil, `"#bot-questions" is not a Discord channel ID`},
	} {
		t.Setenv("DISCORD_CHANNEL_ID", tt.raw)
		cfg, err := ParseConfig()
		if tt.err != "" {
			if err == nil || !strings.Contains(err.Error(), tt.err) {
				t.Errorf("%q: err = %v, want %q", tt.raw, err, tt.err)
			}
			continue
		}
		if err != nil {
			t.Fatalf("%q: %v", tt.raw, err)
		}
		if !slices.Equal(cfg.ChannelIDs, tt.want) {
			t.Errorf("%q: ChannelIDs = %q, want %q", tt.raw, cfg.ChannelIDs, tt.want)
		}
	}
}

func TestRouteMultipleChannels(t *testing.T) {
	const bot, user = "900", "901"
	botChans := []string{"100", "101"}
	thread := func(id, parent, owner string) *discordgo.Channel {
		return &discordgo.Channel{ID: id, ParentID: parent, OwnerID: owner, Type: discordgo.ChannelTypeGuildPublicThread}
	}
	notPosted := func(string) bool { return false } // the bot hasn't joined any user thread
	for _, c := range botChans {
		if id, ok := route(botChans, bot, c, nil, true, notPosted); !ok || id != "" {
			t.Errorf("mention in bot channel %s: (%q, %v)", c, id, ok)
		}
	}
	if id, ok := route(botChans, bot, "300", thread("300", "101", bot), false, notPosted); !ok || id != "300" {
		t.Errorf("follow-up in a bot thread of the second channel: (%q, %v)", id, ok)
	}
	if _, ok := route(botChans, bot, "301", thread("301", "101", user), false, notPosted); ok {
		t.Error("unaddressed message in a user thread of the second channel was answered")
	}
	posted := func(string) bool { return true }
	if id, ok := route(botChans, bot, "301", thread("301", "101", user), false, posted); !ok || id != "301" {
		t.Errorf("follow-up in a user thread of the second channel the bot has joined: (%q, %v)", id, ok)
	}
	if _, ok := route(botChans, bot, "555", &discordgo.Channel{ID: "555", Type: discordgo.ChannelTypeGuildText}, true, notPosted); ok {
		t.Error("mention in an unlisted channel was answered")
	}
}

func TestAskElsewhereMessage(t *testing.T) {
	for _, tt := range []struct {
		ids  []string
		want string
	}{
		{[]string{"1"}, "Ask me in <#1>."},
		{[]string{"1", "2"}, "Ask me in <#1> or <#2>."},
		{[]string{"1", "2", "3"}, "Ask me in <#1>, <#2> or <#3>."},
	} {
		if got := askElsewhereMessage(tt.ids); got != tt.want {
			t.Errorf("askElsewhereMessage(%v) = %q, want %q", tt.ids, got, tt.want)
		}
	}
	if got := askElsewhereMessage(nil); strings.Contains(got, "<#") {
		t.Errorf("no channels in this server, but got %q", got)
	}
}

func TestBotChannelsIn(t *testing.T) {
	s := &discordgo.Session{State: discordgo.NewState()}
	for _, g := range []*discordgo.Guild{
		{ID: "10", Channels: []*discordgo.Channel{{ID: "100", GuildID: "10"}, {ID: "101", GuildID: "10"}, {ID: "102", GuildID: "10"}}},
		{ID: "20", Channels: []*discordgo.Channel{{ID: "200", GuildID: "20"}}},
	} {
		if err := s.State.GuildAdd(g); err != nil {
			t.Fatal(err)
		}
	}
	ids := []string{"100", "200", "102", "999"}
	if got := botChannelsIn(s, ids, "10"); !slices.Equal(got, []string{"100", "102"}) {
		t.Errorf("guild 10: %v", got)
	}
	if got := botChannelsIn(s, ids, "20"); !slices.Equal(got, []string{"200"}) {
		t.Errorf("guild 20: %v", got)
	}
	if got := botChannelsIn(s, ids, "30"); len(got) != 0 {
		t.Errorf("guild without bot channels: %v", got)
	}
}

func TestRoute(t *testing.T) {
	const botChan, bot, user = "100", "900", "901"
	thread := func(id, parent, owner string) *discordgo.Channel {
		return &discordgo.Channel{ID: id, ParentID: parent, OwnerID: owner, Type: discordgo.ChannelTypeGuildPublicThread}
	}
	tests := []struct {
		name      string
		channelID string
		ch        *discordgo.Channel
		mentioned bool
		posted    bool // the bot has posted in the thread
		thread    string
		ok        bool
	}{
		{"bot channel mention starts a thread", botChan, nil, true, false, "", true},
		{"bot channel without mention", botChan, nil, false, false, "", false},
		{"bot thread follow-up", "200", thread("200", botChan, bot), false, false, "200", true},
		{"user thread mention", "201", thread("201", botChan, user), true, false, "201", true},
		{"user thread without mention", "201", thread("201", botChan, user), false, false, "201", false},
		{"user thread follow-up after the bot joined", "201", thread("201", botChan, user), false, true, "201", true},
		{"private user thread mention", "202", &discordgo.Channel{ID: "202", ParentID: botChan, OwnerID: user, Type: discordgo.ChannelTypeGuildPrivateThread}, true, false, "202", true},
		{"thread in another channel", "203", thread("203", "555", user), true, true, "", false},
		{"other channel", "555", &discordgo.Channel{ID: "555", Type: discordgo.ChannelTypeGuildText}, true, true, "", false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			postedIn := func(id string) bool {
				if id != tt.ch.ID {
					t.Errorf("postedIn(%q), want the message's thread %q", id, tt.ch.ID)
				}
				return tt.posted
			}
			got, ok := route([]string{botChan}, bot, tt.channelID, tt.ch, tt.mentioned, postedIn)
			if got != tt.thread || ok != tt.ok {
				t.Errorf("route = (%q, %v), want (%q, %v)", got, ok, tt.thread, tt.ok)
			}
		})
	}
}

func TestHasPostFrom(t *testing.T) {
	const bot = "900"
	user := &discordgo.User{ID: "901"}
	msgs := []*discordgo.Message{{Author: user}, {}, {Author: user}}
	if hasPostFrom(msgs, bot) {
		t.Error("thread with only user messages counted as joined")
	}
	msgs = append(msgs, &discordgo.Message{Author: &discordgo.User{ID: bot, Bot: true}})
	if !hasPostFrom(msgs, bot) {
		t.Error("thread with a bot reply not counted as joined")
	}
}

func TestRateLimiterReset(t *testing.T) {
	now := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	r := NewRateLimiter(1, 1, nil)
	r.now = func() time.Time { return now }
	r.AllowQuestion("u")
	r.AllowIssue("u")
	r.AllowQuestion("other")
	if ok, _ := r.AllowQuestion("u"); ok {
		t.Fatal("limit not enforced before the reset")
	}
	if q, i := r.Reset("u"); q != 1 || i != 1 {
		t.Errorf("Reset cleared %d questions and %d issues, want 1 and 1", q, i)
	}
	if ok, _ := r.AllowQuestion("u"); !ok {
		t.Error("question still limited after the reset")
	}
	if ok, _ := r.AllowIssue("u"); !ok {
		t.Error("issue still limited after the reset")
	}
	if ok, _ := r.AllowQuestion("other"); ok {
		t.Error("resetting one user reset another")
	}
	// Expired events aren't counted as cleared.
	now = now.Add(2 * time.Hour)
	if q, i := r.Reset("u"); q != 0 || i != 1 {
		t.Errorf("after the hour: cleared %d questions and %d issues, want 0 and 1", q, i)
	}
}

func TestLimitMessages(t *testing.T) {
	for d, want := range map[time.Duration]string{
		20 * time.Second:               "less than a minute",
		time.Minute + 10*time.Second:   "about 1 minute",
		47*time.Minute + 2*time.Second: "about 47 minutes",
		89 * time.Minute:               "about 89 minutes",
		23*time.Hour + 20*time.Minute:  "about 23 hours",
	} {
		if got := aboutDuration(d); got != want {
			t.Errorf("aboutDuration(%v) = %q, want %q", d, got, want)
		}
	}
	got := questionLimitMessage(20, 47*time.Minute)
	if want := "You've asked 20 questions in the last hour, which is your limit. The limit is per person, so others can still ask. You can ask again in about 47 minutes."; got != want {
		t.Errorf("question message = %q", got)
	}
	if got := issueLimitMessage(1, 3*time.Hour); !strings.Contains(got, "posted 1 time to GitHub in the last 24 hours") || !strings.Contains(got, "about 3 hours") {
		t.Errorf("issue message = %q", got)
	}
	if got := resetLimitsReply("42", 3, 0); got != "Reset <@42>'s limits: cleared 3 questions from the last hour and 0 issues from the last 24 hours. Standing limits (USER_LIMITS) are unchanged." {
		t.Errorf("reset reply = %q", got)
	}
}

func TestUsageLimitsPrompt(t *testing.T) {
	cfg := &Config{QuestionsPerHour: 20, IssuesPerDay: 5}
	if got := usageLimitsPrompt(cfg, true); !strings.Contains(got, "each person may ask 20 questions per hour and 5 filed issues per 24 hours") ||
		!strings.Contains(got, "per person") {
		t.Errorf("prompt = %q", got)
	}
	if got := usageLimitsPrompt(cfg, false); strings.Contains(got, "issue") && strings.Contains(got, "filed issues per") {
		t.Errorf("issues off but mentioned: %q", got)
	}
	if got := usageLimitsPrompt(&Config{}, true); got != "" {
		t.Errorf("no limits: %q", got)
	}
}

func TestBuildMessagesMarksAddressed(t *testing.T) {
	at := time.Date(2026, 11, 10, 12, 0, 0, 0, time.UTC)
	raw, err := json.Marshal(buildMessages([]Turn{
		{Author: "TestUserOne", Text: "top killer on main?", Posted: at, ToBot: true},
		{FromBot: true, Text: "TestPlayerAlpha."},
		{Author: "TestUserTwo", Text: "wow that's a lot", Posted: at},
	}))
	if err != nil {
		t.Fatal(err)
	}
	got := string(raw)
	for _, want := range []string{"[TestUserOne] [to you]: top killer", "[TestUserTwo]: wow"} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q in %s", want, got)
		}
	}
	prompt := buildSystemPrompt(&Config{}, false)
	if !strings.Contains(prompt, "reply with exactly "+noReplyMarker) || !strings.Contains(prompt, "[to you]") {
		t.Error("the system prompt doesn't explain how to stay silent")
	}
}

func TestRefundQuestion(t *testing.T) {
	r := NewRateLimiter(1, 1, nil)
	r.AllowQuestion("u")
	r.RefundQuestion("u")
	if ok, _ := r.AllowQuestion("u"); !ok {
		t.Error("refunded question slot not returned")
	}
}
