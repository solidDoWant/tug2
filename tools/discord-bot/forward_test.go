package main

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/bwmarrin/discordgo"
)

func forwardOf(id string, ts time.Time, content string) *discordgo.Message {
	return &discordgo.Message{
		ID: id, Timestamp: ts, GuildID: "42", Author: &discordgo.User{ID: "u1", Username: "TestUserOne"},
		MessageReference: &discordgo.MessageReference{Type: discordgo.MessageReferenceTypeForward, GuildID: "42", ChannelID: "777", MessageID: "555"},
		MessageSnapshots: []discordgo.MessageSnapshot{{Message: &discordgo.Message{
			Content:     content,
			Timestamp:   ts.Add(-time.Hour),
			Embeds:      []*discordgo.MessageEmbed{{Title: "Round over"}},
			Attachments: []*discordgo.MessageAttachment{{Filename: "shot.png"}},
		}}},
	}
}

func TestForwardedText(t *testing.T) {
	ts := time.Date(2026, 11, 11, 2, 0, 0, 0, time.UTC)
	raw := "[[MEDIC] [TAG]TestPlayerAlpha](<https://steamcommunity.com/profiles/1>): revived [TestPlayerBravo](<https://steamcommunity.com/profiles/2>)"
	got := forwardedText(forwardOf("9", ts, raw), nil)
	for _, want := range []string{
		"[Forwarded message from channel ID 777, originally posted 2026-11-11 01:00 UTC, original: https://discord.com/channels/42/777/555]",
		raw, // raw markup, so rendering problems stay visible
		"[Embed: Round over]",
		"[Attachment: shot.png]",
		"[End of forwarded message]",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q in:\n%s", want, got)
		}
	}

	plain := &discordgo.Message{Content: "hi", MessageReference: &discordgo.MessageReference{MessageID: "1"}}
	if forwardedText(plain, nil) != "" || withForwarded("hi", plain, nil) != "hi" {
		t.Error("a reply was treated as a forward")
	}
	if w := withForwarded("look at this", forwardOf("9", ts, "x"), nil); !strings.HasPrefix(w, "look at this\n[Forwarded") {
		t.Errorf("withForwarded = %q", w)
	}

	names := func(id string) string { return map[string]string{"777": "main-ingame"}[id] }
	if got := forwardedText(forwardOf("9", ts, "x"), names); !strings.HasPrefix(got, "[Forwarded message from #main-ingame (channel ID 777), ") {
		t.Errorf("named forward = %q", got)
	}
}

func TestReadChannelForward(t *testing.T) {
	ts := time.Date(2026, 11, 11, 2, 0, 0, 0, time.UTC)
	reader := &fakeReader{msgs: []*discordgo.Message{forwardOf("9", ts, "forwarded text")}}
	got, err := readChannel(context.Background(), reader, "42", ReadableChannel{Name: "bugs", ID: "100"},
		[]ReadableChannel{{Name: "bugs", ID: "100"}, {Name: "main-ingame", ID: "777"}}, 0, time.Time{}, time.Time{}, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || !strings.Contains(got[0].Content, "forwarded text") || !strings.Contains(got[0].Content, "#main-ingame") {
		t.Errorf("forward dropped or empty: %+v", got)
	}
}

func TestLeadIn(t *testing.T) {
	const bot = "900"
	t0 := time.Date(2026, 11, 11, 2, 0, 0, 0, time.UTC)
	user := &discordgo.User{ID: "u1"}
	other := &discordgo.User{ID: "u2"}
	at := func(id string, u *discordgo.User, ago time.Duration) *discordgo.Message {
		return &discordgo.Message{ID: id, Author: u, Timestamp: t0.Add(-ago)}
	}
	starter := at("10", user, 0)
	addressed := func(m *discordgo.Message) bool { return addressesBot(m, bot) || startsWithName(m.Content, "tug-bot") }

	ids := func(ms []*discordgo.Message) string {
		var s []string
		for _, m := range ms {
			s = append(s, m.ID)
		}
		return strings.Join(s, ",")
	}

	// Newest first: two of the user's messages, then someone else's.
	before := []*discordgo.Message{at("9", user, time.Minute), at("8", user, 3*time.Minute), at("7", other, 4*time.Minute), at("6", user, 5*time.Minute)}
	if got := ids(leadIn(starter, before, addressed)); got != "8,9" {
		t.Errorf("run = %s, want 8,9", got)
	}

	// A gap longer than leadInGap ends the run.
	before = []*discordgo.Message{at("9", user, time.Minute), at("8", user, time.Minute+leadInGap+time.Second)}
	if got := ids(leadIn(starter, before, addressed)); got != "9" {
		t.Errorf("gap run = %s, want 9", got)
	}

	// An earlier @mention is its own question.
	asked := at("9", user, time.Minute)
	asked.Mentions = []*discordgo.User{{ID: bot}}
	if got := ids(leadIn(starter, []*discordgo.Message{asked}, addressed)); got != "" {
		t.Errorf("mention run = %s, want none", got)
	}

	// So is a pasted "@tug-bot ..." question, which isn't a mention.
	pasted := at("9", user, time.Minute)
	pasted.Content = "@tug-bot look up J4ne on main"
	if got := ids(leadIn(starter, []*discordgo.Message{pasted}, addressed)); got != "" {
		t.Errorf("pasted question run = %s, want none", got)
	}
	// And any message that started a thread, even one not recognised as a question.
	threaded := at("9", user, time.Minute)
	threaded.Flags = discordgo.MessageFlagsHasThread
	if got := ids(leadIn(starter, []*discordgo.Message{threaded}, addressed)); got != "" {
		t.Errorf("threaded run = %s, want none", got)
	}

	// A reply brings in what it replies to, first, without duplicating it.
	reply := at("10", user, 0)
	reply.Type = discordgo.MessageTypeReply
	reply.ReferencedMessage = at("5", other, time.Hour)
	if got := ids(leadIn(reply, []*discordgo.Message{at("9", user, time.Minute)}, addressed)); got != "5,9" {
		t.Errorf("reply run = %s, want 5,9", got)
	}
	reply.ReferencedMessage = at("9", user, time.Minute)
	if got := ids(leadIn(reply, []*discordgo.Message{at("9", user, time.Minute)}, addressed)); got != "9" {
		t.Errorf("reply to run member = %s, want 9", got)
	}
}

func TestAddressesBot(t *testing.T) {
	const bot = "900"
	botMsg := &discordgo.Message{ID: "1", Author: &discordgo.User{ID: bot}}
	userMsg := &discordgo.Message{ID: "2", Author: &discordgo.User{ID: "u2"}}
	tests := []struct {
		name string
		m    *discordgo.Message
		want bool
	}{
		{"mention", &discordgo.Message{Mentions: []*discordgo.User{{ID: bot}}}, true},
		{"plain", &discordgo.Message{Content: "hi"}, false},
		{"reply to bot, ping off", &discordgo.Message{Type: discordgo.MessageTypeReply, ReferencedMessage: botMsg}, true},
		{"reply to someone else", &discordgo.Message{Type: discordgo.MessageTypeReply, ReferencedMessage: userMsg}, false},
		{"reply to a deleted message", &discordgo.Message{Type: discordgo.MessageTypeReply}, false},
		{"forward of a bot message", &discordgo.Message{ReferencedMessage: botMsg,
			MessageReference: &discordgo.MessageReference{Type: discordgo.MessageReferenceTypeForward}}, false},
	}
	for _, tt := range tests {
		if got := addressesBot(tt.m, bot); got != tt.want {
			t.Errorf("%s: addressesBot = %v, want %v", tt.name, got, tt.want)
		}
	}
}

func TestOwnRoleMentioned(t *testing.T) {
	managed := func(id string) bool { return id == "own" || id == "other-integration" }
	for _, c := range []struct {
		mentioned, botRoles []string
		want                bool
	}{
		{[]string{"own"}, []string{"own", "staff"}, true},
		// A role the bot holds but people can also be given isn't its own.
		{[]string{"staff"}, []string{"own", "staff"}, false},
		// Another integration's managed role, which the bot doesn't hold.
		{[]string{"other-integration"}, []string{"own"}, false},
		{nil, []string{"own"}, false},
	} {
		if got := ownRoleMentioned(c.mentioned, c.botRoles, managed); got != c.want {
			t.Errorf("ownRoleMentioned(%v, %v) = %v, want %v", c.mentioned, c.botRoles, got, c.want)
		}
	}
}

func TestStartsWithName(t *testing.T) {
	for _, c := range []struct {
		content string
		want    bool
	}{
		{"@tug-bot what's my K/D?", true},
		{"  @Tug-Bot what's my K/D?", true},
		{"@tug-bot", true},
		{"@tug-bot, hi", true},
		{"@tug-botty hi", false},
		{"@tug-bot2 hi", false},
		{"hey @tug-bot", false},
		{"", false},
	} {
		if got := startsWithName(c.content, "tug-bot"); got != c.want {
			t.Errorf("startsWithName(%q) = %v, want %v", c.content, got, c.want)
		}
	}
}

// cleanMessageText removes the mentions that address the bot, and only those:
// "@tug-bot" in a player name stays (issue #131).
func TestCleanMessageText(t *testing.T) {
	// replaceMentions stands in for discordgo turning mentions into names.
	replace := func(s string) string {
		s = strings.ReplaceAll(s, "<@100>", "@SomeUser")
		s = strings.ReplaceAll(s, "<@&700>", "@Admins")
		return strings.ReplaceAll(s, "<@900>", "@tug-bot") // must never be reached
	}
	for _, c := range []struct{ in, want string }{
		{"<@900> stats for [TAG]@tug-bot[X]", "stats for [TAG]@tug-bot[X]"},
		{"<@!900> my stats", "my stats"},
		{"<@&800> stats for @tug-bot", "stats for @tug-bot"}, // the bot's own role
		{"@tug-bot stats for [TAG]@tug-bot[X]", "stats for [TAG]@tug-bot[X]"}, // pasted as text
		{"@TUG-BOT top medics", "top medics"},
		{"how many kills does <@900> think @tug-bot has", "how many kills does  think @tug-bot has"},
		{"<@900> compare me with <@100>, ping <@&700>", "compare me with @SomeUser, ping @Admins"},
		{"@tug-botter stats", "@tug-botter stats"}, // a different name
		{"<@900>", ""},
	} {
		if got := cleanMessageText(c.in, "900", "tug-bot", []string{"800"}, replace); got != c.want {
			t.Errorf("cleanMessageText(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}
