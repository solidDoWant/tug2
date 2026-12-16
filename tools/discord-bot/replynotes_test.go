package main

import (
	"fmt"
	"strings"
	"testing"
)

func TestToolNote(t *testing.T) {
	for _, c := range []struct {
		tools []string
		want  string
	}{
		{nil, "without calling any tools"},
		{[]string{"find_players", "query_stats", "query_stats (failed)", "query_stats"},
			"you called find_players, query_stats ×2, query_stats (failed)."},
	} {
		if got := toolNote(c.tools); !strings.Contains(got, c.want) || !strings.HasPrefix(got, "[Bot note") {
			t.Errorf("toolNote(%v) = %q, want it to contain %q", c.tools, got, c.want)
		}
	}
}

func TestReplyNotesKeepsTheNewest(t *testing.T) {
	n := newReplyNotes()
	for i := 0; i < maxReplyNotes+5; i++ {
		n.put(fmt.Sprint(i), fmt.Sprint("note ", i))
	}
	if n.get("0") != "" || n.get("4") != "" {
		t.Error("the oldest notes should be dropped")
	}
	if got := n.get(fmt.Sprint(maxReplyNotes + 4)); got != fmt.Sprint("note ", maxReplyNotes+4) {
		t.Errorf("newest note = %q", got)
	}
	n.put("", "x")
	n.put("y", "")
	if n.get("") != "" || n.get("y") != "" {
		t.Error("an empty ID or note should not be kept")
	}
}

func TestCollectNameMarkdown(t *testing.T) {
	names := map[string]string{}
	collectNameMarkdown(`{"players":[{"steam_id":"1","name":"Jane Doe","name_md":"[**Jane Doe**](<u1>)"}],
		"result":{"columns":["steam_id","name","kills","name_md"],"rows":[["2","TestPlayerBeta",3,"[**TestPlayerBeta**](<u2>)"],["3",null,1,null]]},
		"tks":{"columns":["victim","victim_steam_id","n","victim_md"],"rows":[["TestPlayerGamma","4",2,"[**TestPlayerGamma**](<u4>)"]]}}`, names)
	want := map[string]string{"Jane Doe": "[**Jane Doe**](<u1>)", "TestPlayerBeta": "[**TestPlayerBeta**](<u2>)",
		"TestPlayerGamma": "[**TestPlayerGamma**](<u4>)"}
	if fmt.Sprint(names) != fmt.Sprint(want) {
		t.Errorf("names = %v, want %v", names, want)
	}
}

func TestLinkPlayerNames(t *testing.T) {
	names := map[string]string{
		"AT&T sucks Cox": "[**AT&T sucks Cox**](<u1>)",
		"Jane":           "[**Jane**](<u2>)",
		"Jane Doe":       "[**Jane Doe**](<u3>)",
		"[TAG] Beta":     "[**[TAG] Beta**](<u4>)",
		"Al":             "[**Al**](<u5>)",
	}
	for _, c := range []struct{ in, want string }{
		{"Over the last day, AT&T sucks Cox (matched on your name) hit 49.",
			"Over the last day, [**AT&T sucks Cox**](<u1>) (matched on your name) hit 49."},
		// Already formatted, bold on purpose, or part of a longer word: unchanged.
		{"[**Jane Doe**](<u3>) and [**Jane**](<u2>)", "[**Jane Doe**](<u3>) and [**Jane**](<u2>)"},
		// Left bold but not linked: linked (see TestLinkPlayerNamesLongList for when not).
		{"**Jane** leads", "[**Jane**](<u2>) leads"},
		{"Janet and Jane_x", "Janet and Jane_x"},
		// The longer name wins, and the shorter one isn't found inside it.
		{"Jane Doe beat Jane.", "[**Jane Doe**](<u3>) beat [**Jane**](<u2>)."},
		{"[TAG] Beta was MVP", "[**[TAG] Beta**](<u4>) was MVP"},
		// Code is left alone, and so are names too short to tell from words.
		{"`Jane` and Al", "`Jane` and Al"},
	} {
		if got := linkPlayerNames(c.in, names); got != c.want {
			t.Errorf("linkPlayerNames(%q)\n got %q\nwant %q", c.in, got, c.want)
		}
	}
}

func TestLinkPlayerNamesLongList(t *testing.T) {
	names := map[string]string{}
	var lines []string
	for i := 1; i <= maxLinkedNames+1; i++ {
		n := fmt.Sprintf("TestPlayer%02d", i)
		names[n] = "[**" + n + "**](<u>)"
		lines = append(lines, fmt.Sprintf("%d. **%s**", i, n))
	}
	in := strings.Join(lines, "\n")
	if got := linkPlayerNames(in, names); got != in {
		t.Errorf("a list of %d bold names was changed:\n%s", maxLinkedNames+1, got)
	}

	// Issue #114: a long list the model left plain (grouped "1 each" names
	// included) comes out bold, without links.
	plain := "Team kills by victim:\n9: TestPlayer01\n6: TestPlayer02\n1 each: TestPlayer03, TestPlayer04, TestPlayer05, " +
		"TestPlayer06, TestPlayer07, TestPlayer08, TestPlayer09, TestPlayer10, TestPlayer11"
	want := "Team kills by victim:\n9: **TestPlayer01**\n6: **TestPlayer02**\n1 each: **TestPlayer03**, **TestPlayer04**, **TestPlayer05**, " +
		"**TestPlayer06**, **TestPlayer07**, **TestPlayer08**, **TestPlayer09**, **TestPlayer10**, **TestPlayer11**"
	if got := linkPlayerNames(plain, names); got != want {
		t.Errorf("long plain list:\n got %q\nwant %q", got, want)
	}
}

func TestStripBotNotes(t *testing.T) {
	in := "Kills: 5\n[Bot note, not shown to users: for this reply you called query_stats.]"
	if got := stripBotNotes(in); got != "Kills: 5" {
		t.Errorf("stripBotNotes = %q", got)
	}
}
