package main

import "testing"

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
