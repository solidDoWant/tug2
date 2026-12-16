package main

import (
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"

	"github.com/bwmarrin/discordgo"
)

// commentIssues is a fake GitHub with one issue of each kind draft_comment
// must tell apart, and records the comments posted.
func commentIssues(t *testing.T) (*IssueTracker, func() []string) {
	t.Helper()
	var mu sync.Mutex
	var posted []string
	bot := map[string]any{"login": "example-bot[bot]", "type": "Bot"}
	issues := map[string][]byte{
		"5":  issueJSON(5, map[string]any{"user": bot, "state": "open", "html_url": "https://github.com/example/repo/issues/5"}),
		"6":  issueJSON(6, map[string]any{"user": map[string]any{"login": "someone"}}),
		"7":  issueJSON(7, map[string]any{"user": bot, "pull_request": map[string]any{"url": "x"}}),
		"8":  issueJSON(8, map[string]any{"user": bot, "locked": true}),
		"9":  issueJSON(9, map[string]any{"user": bot, "repository_url": "https://api.github.com/repos/example/other"}),
		"10": issueJSON(10, map[string]any{"user": map[string]any{"login": "other-bot[bot]", "type": "Bot"}}),
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /repos/example/repo/issues/{n}", func(w http.ResponseWriter, r *http.Request) {
		b, ok := issues[r.PathValue("n")]
		if !ok {
			http.Error(w, `{"message":"Not Found"}`, http.StatusNotFound)
			return
		}
		w.Write(b)
	})
	mux.HandleFunc("POST /repos/example/repo/issues/{n}/comments", func(w http.ResponseWriter, r *http.Request) {
		var c struct{ Body string }
		json.NewDecoder(r.Body).Decode(&c)
		mu.Lock()
		posted = append(posted, r.PathValue("n")+": "+c.Body)
		mu.Unlock()
		w.WriteHeader(http.StatusCreated)
		w.Write([]byte(`{"id": 99, "html_url": "https://github.com/example/repo/issues/` + r.PathValue("n") + `#issuecomment-99"}`))
	})
	return fakeIssueTracker(t, mux), func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string{}, posted...)
	}
}

func TestCommentTarget(t *testing.T) {
	tracker, posted := commentIssues(t)
	ctx := context.Background()

	if issue, err := tracker.CommentTarget(ctx, 5); err != nil || issue.GetNumber() != 5 {
		t.Fatalf("the bot's own issue: %v, %v", issue, err)
	}
	for n, want := range map[int]string{
		6:  "wasn't filed from Discord",
		10: "wasn't filed from Discord", // another app's bot user
		7:  "pull request",
		8:  "locked",
		9:  "moved out of",
		11: "no issue #11",
		0:  "positive",
	} {
		if _, err := tracker.CommentTarget(ctx, n); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("#%d: err = %v, want %q", n, err, want)
		}
	}

	url, err := tracker.Comment(ctx, IssueDraft{Kind: IssueCommentKind, Number: 5, Body: "  Also wrong on Ministry.  "}, "https://discord.com/channels/1/2")
	if err != nil {
		t.Fatal(err)
	}
	if url != "https://github.com/example/repo/issues/5#issuecomment-99" {
		t.Errorf("url = %s", url)
	}
	// Posting checks the issue again, so one that changed since the draft is refused.
	if _, err := tracker.Comment(ctx, IssueDraft{Kind: IssueCommentKind, Number: 8, Body: "x"}, ""); err == nil {
		t.Error("a comment on a locked issue was posted")
	}
	if _, err := tracker.Comment(ctx, IssueDraft{Kind: IssueBug, Number: 5, Body: "x"}, ""); err == nil {
		t.Error("an issue draft was posted as a comment")
	}
	got := posted()
	if len(got) != 1 || !strings.HasPrefix(got[0], "5: Also wrong on Ministry.\n\n---\n") ||
		!strings.Contains(got[0], "[Discord thread](https://discord.com/channels/1/2)") {
		t.Errorf("posted %q", got)
	}
}

func TestDraftCommentTool(t *testing.T) {
	tracker, posted := commentIssues(t)
	cfg := &Config{Servers: map[string]GameServer{}}
	ts := NewToolset(cfg, NewStatsClient(cfg.Servers), tracker, nil, nil)
	ctx := context.Background()

	tc := &toolContext{}
	out, err := ts.Run(ctx, tc, "draft_comment", []byte(`{"number":5,"body":" The vote also skipped a map. "}`))
	if err != nil {
		t.Fatal(err)
	}
	if encoded, _ := json.Marshal(out); !strings.Contains(string(encoded), "NOT posted yet") {
		t.Errorf("result = %s", encoded)
	}
	want := IssueDraft{Kind: IssueCommentKind, Number: 5, URL: "https://github.com/example/repo/issues/5", Title: "Medic heal formula", Body: "The vote also skipped a map."}
	if tc.draft == nil || tc.draft.Kind != want.Kind || tc.draft.Number != want.Number || tc.draft.URL != want.URL ||
		tc.draft.Title != want.Title || tc.draft.Body != want.Body {
		t.Errorf("draft = %+v, want %+v", tc.draft, want)
	}
	if _, err := ts.Run(ctx, tc, "draft_comment", []byte(`{"number":5,"body":"again"}`)); err == nil {
		t.Error("a second draft in one reply was accepted")
	}
	for _, bad := range []string{`{"number":6,"body":"x"}`, `{"number":5,"body":"  "}`, `{"number":5,"body":"` + strings.Repeat("x", maxIssueBody+1) + `"}`} {
		tc := &toolContext{}
		if _, err := ts.Run(ctx, tc, "draft_comment", []byte(bad)); err == nil || tc.draft != nil {
			t.Errorf("%.40s: err %v, draft %+v", bad, err, tc.draft)
		}
	}
	if len(posted()) != 0 {
		t.Error("drafting posted a comment")
	}
	if prompt := buildSystemPrompt(cfg, true); !strings.Contains(prompt, "draft_comment") {
		t.Error("the system prompt doesn't mention draft_comment")
	}
}

func TestCommentDraftRendering(t *testing.T) {
	d := IssueDraft{Kind: IssueCommentKind, Number: 116, URL: "https://github.com/example/repo/issues/116", Title: "Map vote skips maps", Body: "Seen again."}
	e := draftEmbed(d, pendingDraftState)
	if e.URL != d.URL || e.Author.Name != "Comment on issue #116" || e.Footer.Text != commentDraftFooterPrefix+pendingDraftState {
		t.Errorf("draft embed = %+v", e)
	}
	// The issue number survives the round trip through the message.
	if n := issueNumberFromURL(e.URL); n != 116 {
		t.Errorf("number from %q = %d", e.URL, n)
	}
	for _, bad := range []string{"", "https://github.com/example/repo/pull/5", "https://github.com/example/repo/issues/x", "https://github.com/example/repo/issues/-1"} {
		if n := issueNumberFromURL(bad); n != 0 {
			t.Errorf("number from %q = %d", bad, n)
		}
	}
	if b := draftButtons(IssueCommentKind, "100", false); !strings.Contains(b[0].(discordgo.ActionsRow).Components[0].(discordgo.Button).Label, "post") {
		t.Errorf("confirm button = %+v", b)
	}
	if text := botMessageText(&discordgo.Message{Embeds: []*discordgo.MessageEmbed{e}}); !strings.Contains(text, `[Comment draft on issue #116 "Map vote skips maps": awaiting confirmation]`) {
		t.Errorf("pending botMessageText = %q", text)
	}

	const commentURL = "https://github.com/example/repo/issues/116#issuecomment-99"
	posted := filedEmbed(d, commentURL)
	if posted.URL != commentURL || posted.Footer.Text != "Commented on GitHub · #116" {
		t.Errorf("posted embed url %q footer %q", posted.URL, posted.Footer.Text)
	}
	if got := commentedMessage(116, commentURL); got != "Commented on issue #116: "+commentURL {
		t.Errorf("commentedMessage = %q", got)
	}
	if text := botMessageText(&discordgo.Message{Embeds: []*discordgo.MessageEmbed{posted}}); !strings.Contains(text, `[Comment on issue #116 "Map vote skips maps": posted as `+commentURL+"]") {
		t.Errorf("posted botMessageText = %q", text)
	}
}

// Issue and comment drafts share one latest draft per thread: a new comment
// draft supersedes a pending issue draft and the other way round, and a
// superseded comment draft keeps its own footer.
func TestSupersedeCommentDrafts(t *testing.T) {
	comment := func(id string, state string) *discordgo.Message {
		d := IssueDraft{Kind: IssueCommentKind, Number: 5, URL: "https://github.com/o/r/issues/5", Title: "Issue five", Body: "c " + id}
		return &discordgo.Message{ID: id, Author: &discordgo.User{ID: testBotID, Bot: true},
			Embeds: []*discordgo.MessageEmbed{draftEmbed(d, state)}, Components: draftButtons(IssueCommentKind, "100", false)}
	}
	posted := comment("13", "")
	posted.Embeds[0] = filedEmbed(IssueDraft{Kind: IssueCommentKind, Number: 5, Title: "Issue five"}, "https://github.com/o/r/issues/5#issuecomment-1")
	thread := &fakeThread{msgs: []*discordgo.Message{
		draftMsg("11", pendingDraftState, true),
		comment("12", pendingDraftState),
		posted,
		comment("14", pendingDraftState), // the new draft
	}}
	supersedeDrafts(slog.Default(), thread, "t", testBotID, "14")
	footers := map[string]string{}
	for _, e := range thread.edits {
		footers[e.ID] = (*e.Embeds)[0].Footer.Text
		if e.ID == "12" && (*e.Embeds)[0].URL == "" {
			t.Error("a superseded comment draft lost its issue link")
		}
	}
	if len(footers) != 2 || footers["11"] != draftFooterPrefix+supersededDraftState || footers["12"] != commentDraftFooterPrefix+supersededDraftState {
		t.Errorf("superseded %v", footers)
	}
	if newer, err := newerDraft(thread, "t", testBotID, "11"); err != nil || !newer {
		t.Errorf("a comment draft after an issue draft isn't newer: %v %v", newer, err)
	}
}
