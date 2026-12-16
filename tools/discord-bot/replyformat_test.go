package main

import (
	"fmt"
	"strings"
	"testing"
)

func TestPolishReply(t *testing.T) {
	names := map[string]string{
		"pl0x":                  "[**pl0x**](<https://steamcommunity.com/profiles/76561198000000001>)",
		"=Asƒ=[ÐST]Charly[A®G]": "[**=Asƒ=[ÐST]Charly[A®G]**](<https://steamcommunity.com/profiles/76561198000000002>)",
		"TestPlayerAlpha":       "[**TestPlayerAlpha**](<https://steamcommunity.com/profiles/76561198000000003>)",
	}
	for _, c := range []struct{ name, in, want string }{
		{"a link the model made itself goes; the name is linked",
			"The closest is pl0x ([profile](<https://steamcommunity.com/profiles/76561198000000001>)), who matched.",
			"The closest is [**pl0x**](<https://steamcommunity.com/profiles/76561198000000001>), who matched."},
		{"a model link labelled with the name becomes name_md",
			"[TestPlayerAlpha](https://steamcommunity.com/profiles/76561198000000003) leads",
			"[**TestPlayerAlpha**](<https://steamcommunity.com/profiles/76561198000000003>) leads"},
		{"bold but unlinked names are linked",
			"1. **=Asƒ=[ÐST]Charly[A®G]**: 958 kills",
			"1. [**=Asƒ=[ÐST]Charly[A®G]**](<https://steamcommunity.com/profiles/76561198000000002>): 958 kills"},
		{"UTC times become timestamps",
			"Last seen 2026-11-21 05:43 UTC, and 2026-11-21T05:43:10 UTC.",
			"Last seen <t:1795239780:f>, and <t:1795239790:f>."},
		{"a UTC date alone stays",
			"On 2026-11-28 UTC you had 675 kills.",
			"On 2026-11-28 UTC you had 675 kills."},
		{"code is left alone",
			"`2026-11-21 05:43 UTC` and ```\n| a | b |\n|---|---|\n| 1 | 2 |\n```",
			"`2026-11-21 05:43 UTC` and ```\n| a | b |\n|---|---|\n| 1 | 2 |\n```"},
		{"tables become lists",
			"Compared:\n\n| | main (lifetime) | test (lifetime) |\n|---|---|---|\n| Kills | 17,360 | 12,891 |\n| K/D | 20.8 | 22.5 |\n\nMain has more.",
			"Compared:\n\n- Kills: main (lifetime) 17,360, test (lifetime) 12,891\n- K/D: main (lifetime) 20.8, test (lifetime) 22.5\n\nMain has more."},
		{"bot notes go",
			"Kills: 5\n[Bot note, not shown to users: for this reply you called query_stats.]",
			"Kills: 5"},
	} {
		if got := polishReply(c.in, names); got != c.want {
			t.Errorf("%s:\n got %q\nwant %q", c.name, got, c.want)
		}
	}
}

// The model sometimes links a name itself, with another player's profile URL
// (issue #117: row 9 of a leaderboard linked to row 1's player). name_md
// decides every player's link, whatever the model wrote, and a link the model
// wrapped around a name_md is unwrapped instead of nesting.
func TestPolishReplyModelLinks(t *testing.T) {
	const u1, u9 = "https://steamcommunity.com/profiles/76561198000000001", "https://steamcommunity.com/profiles/76561198000000009"
	names := map[string]string{
		"PlayerOne":       playerNameMarkdown("PlayerOne", "76561198000000001"),
		"[TAG]PlayerNine": playerNameMarkdown("[TAG]PlayerNine", "76561198000000009"),
		"PlayerNine]":     playerNameMarkdown("PlayerNine]", "76561198000000009"), // unpaired: linked with a look-alike ]
		"[TAG PlayerTen":  playerNameMarkdown("[TAG PlayerTen", "76561198000000010"),
	}
	md9 := names["[TAG]PlayerNine"]
	for _, c := range []struct{ name, in, want string }{
		{"issue #117: a bold name linked to another player's profile",
			"9. [**[TAG]PlayerNine**](<" + u1 + ">) - 92 kills", "9. " + md9 + " - 92 kills"},
		{"a link wrapped around name_md",
			"9. [" + md9 + "](<" + u1 + ">) - 92 kills", "9. " + md9 + " - 92 kills"},
		{"a plain name with brackets linked without <>",
			"9. [[TAG]PlayerNine](" + u1 + ") - 92 kills", "9. " + md9 + " - 92 kills"},
		{"an escaped bold name",
			`9. [**\[TAG\]PlayerNine**](<` + u1 + ">) - 92 kills", "9. " + md9 + " - 92 kills"},
		{"a name with an unpaired ]",
			"9. [**PlayerNine]**](<" + u9 + ">) - 92 kills", "9. " + names["PlayerNine]"] + " - 92 kills"},
		{"a name with an unpaired [",
			"10. [**[TAG PlayerTen**](<" + u1 + ">)", "10. " + names["[TAG PlayerTen"]},
		{"the right name_md is left alone",
			"1. " + names["PlayerOne"] + ", 9. " + md9, "1. " + names["PlayerOne"] + ", 9. " + md9},
		{"a bold name the tools never returned keeps its link",
			"[**Stranger**](<" + u1 + ">) too", "[**Stranger**](<" + u1 + ">) too"},
		{"a profile link beside a bracketed name goes",
			"[TAG]PlayerNine ([profile](<" + u9 + ">)) leads", md9 + " leads"},
	} {
		if got := polishReply(c.in, names); got != c.want {
			t.Errorf("%s:\n got %q\nwant %q", c.name, got, c.want)
		}
	}
}

// Every row of a leaderboard ends up linked to its own player, and only once,
// whatever brackets row 9's name has and however the model wrote it.
func TestPolishReplyLinksEachRowToItsOwnPlayer(t *testing.T) {
	const wrongURL = "https://steamcommunity.com/profiles/76561198000000001"
	bases := []string{"PlayerA", "PlayerB", "PlayerC", "PlayerD", "PlayerE", "PlayerF", "PlayerG", "PlayerH", "PlayerI", "PlayerJ"}
	forms := map[string]func(name, md string) string{
		"name_md":         func(n, md string) string { return md },
		"plain":           func(n, md string) string { return n },
		"bold":            func(n, md string) string { return "**" + n + "**" },
		"escaped bold":    func(n, md string) string { return "**" + escapeMarkdown(n) + "**" },
		"wrong link":      func(n, md string) string { return "[**" + n + "**](<" + wrongURL + ">)" },
		"wrong plain":     func(n, md string) string { return "[" + n + "](" + wrongURL + ")" },
		"wrapped":         func(n, md string) string { return "[" + md + "](<" + wrongURL + ">)" },
		"profile beside":  func(n, md string) string { return n + " ([profile](<" + wrongURL + ">))" },
		"double bold":     func(n, md string) string { return "**" + md + "**" },
		"bold wrong link": func(n, md string) string { return "**[**" + n + "**](<" + wrongURL + ">)**" },
	}
	for _, first := range []string{"PlayerA", "TAG", "[TAG]PlayerA"} {
		for _, row9 := range []string{"[TAG]%s", "%s[TAG]", "[TAG] %s", "%s [x]", "[%s]", "[[%s]]", "%s]", "[%s", "[TAG]%s[2]", "(%s)", "%s|[TAG]",
			"*(%s)*", "_%s_", "%s||x", "~~%s~~", "<%s>", `%s\`} {
			for formName, form := range forms {
				names := map[string]string{}
				var in, want []string
				for i, n := range bases {
					switch i {
					case 0:
						n = first
					case 8:
						n = fmt.Sprintf(row9, n)
					}
					md := playerNameMarkdown(n, fmt.Sprintf("765611980000000%02d", i+1))
					names[n] = md
					in = append(in, fmt.Sprintf("%d. %s - %d kills", i+1, form(n, md), 100-i))
					want = append(want, fmt.Sprintf("%d. %s - %d kills", i+1, md, 100-i))
				}
				got := strings.Split(polishReply(strings.Join(in, "\n"), names), "\n")
				for i := range want {
					if i >= len(got) || got[i] != want[i] {
						t.Errorf("row 1 %q, row 9 %q, written as %s: line %d = %q, want %q", first, fmt.Sprintf(row9, "PlayerI"), formName, i+1, got[i], want[i])
					}
				}
			}
		}
	}
}

// The model sometimes wraps a name that is bold already in another pair of
// ** (issue #119): "**[**name**](<profile>)**" shows stray asterisks.
func TestPolishReplyDoubleBold(t *testing.T) {
	const u3, u4 = "https://steamcommunity.com/profiles/76561198000000003", "https://steamcommunity.com/profiles/76561198000000004"
	names := map[string]string{
		"TestPlayerAlpha": playerNameMarkdown("TestPlayerAlpha", "76561198000000003"),
		"[TAG]PlayerBeta": playerNameMarkdown("[TAG]PlayerBeta", "76561198000000004"),
		"Gamma*":          playerNameMarkdown("Gamma*", ""), // no SteamID: bold only
	}
	alpha, beta, gamma := names["TestPlayerAlpha"], names["[TAG]PlayerBeta"], names["Gamma*"]
	for _, c := range []struct{ name, in, want string }{
		{"issue #119: bold around name_md, on every mention",
			"**" + alpha + "** has 958 kills. Top weapon for **" + alpha + "**: M4A1.",
			alpha + " has 958 kills. Top weapon for " + alpha + ": M4A1."},
		{"a bracketed name", "- **" + beta + "**: 12 kills", "- " + beta + ": 12 kills"},
		{"two on one line", "**" + alpha + "** and **" + beta + "**", alpha + " and " + beta},
		{"the model's own link to the wrong profile, in bold",
			"**[**TestPlayerAlpha**](<" + u4 + ">)**", alpha},
		{"an unlinked name_md", "**" + gamma + "** joined", gamma + " joined"},
		{"a bold-labelled link to someone the tools never returned",
			"**[**Stranger**](<" + u3 + ">)**", "[**Stranger**](<" + u3 + ">)"},
		{"bold text beside a name stays", "**Top:** " + alpha + " **958**", "**Top:** " + alpha + " **958**"},
		{"a bold link that isn't a name goes with its bold markers", "TestPlayerAlpha (**[profile page](<" + u3 + ">)**) leads", alpha + " leads"},
		{"code is left alone", "`**" + alpha + "**`", "`**" + alpha + "**`"},
	} {
		if got := polishReply(c.in, names); got != c.want {
			t.Errorf("%s:\n got %q\nwant %q", c.name, got, c.want)
		}
	}
}

// Issue #120: a name with markdown characters, here "*(Name)*", is linked like
// any other, with look-alikes for the characters that would break the link,
// however the model wrote it.
func TestPolishReplySpecialCharacterNames(t *testing.T) {
	names := map[string]string{"*(PlayerTwo)*": playerNameMarkdown("*(PlayerTwo)*", "76561198000000002")}
	md := names["*(PlayerTwo)*"]
	if md != "[**∗(PlayerTwo)∗**](<https://steamcommunity.com/profiles/76561198000000002>)" {
		t.Fatalf("name_md = %q", md)
	}
	for _, in := range []string{
		"2. " + md + " - HK417, 41.2%",
		"2. *(PlayerTwo)* - HK417, 41.2%",
		`2. **\*\(PlayerTwo\)\*** - HK417, 41.2%`,
		"2. **" + md + "** - HK417, 41.2%",
	} {
		if got, want := polishReply(in, names), "2. "+md+" - HK417, 41.2%"; got != want {
			t.Errorf("%q:\n got %q\nwant %q", in, got, want)
		}
	}
}
