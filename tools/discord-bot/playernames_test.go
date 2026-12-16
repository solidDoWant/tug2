package main

import (
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

func TestPlayerNameMarkdown(t *testing.T) {
	const id = "76561198000000001"
	for _, c := range []struct{ name, steamID, want string }{
		{"TestPlayerAlpha", id, "[**TestPlayerAlpha**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"TestPlayerAlpha", "", "**TestPlayerAlpha**"},
		{"TestPlayerAlpha", "12345", "**TestPlayerAlpha**"}, // not a SteamID64
		// Markdown in names is shown literally rather than breaking the bold or the link.
		{"*x*", "", `**\*x\***`},
		{"__under__", "", `**\_\_under\_\_**`},
		{"~~gone~~ ||spoiler||", "", `**\~\~gone\~\~ \|\|spoiler\|\|**`},
		{"`code`", "", "**\\`code\\`**"},
		{"> quote", "", `**\> quote**`},
		// Discord shows escapes inside a masked link's text, so linked names are written as they are;
		// in a name that can't be (markdown, unpaired brackets), only the characters that would break
		// the link are swapped for look-alikes (issue #120).
		{"[TAG]Beta(1)", id, `[**[TAG]Beta(1)**](<https://steamcommunity.com/profiles/76561198000000001>)`},
		{"[TAG] jane_doe #1: -x- @home ~a|b", id, "[**[TAG] jane_doe #1: -x- @home ~a|b**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"*(Beta)*", id, "[**∗(Beta)∗**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"[TAG]] x", id, "[**[TAG]］ x**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"]x[", id, "[**］x［**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"[[x]", id, "[**［[x]**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"*x*", id, "[**∗x∗**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"_Beta_ a_b", id, "[**＿Beta＿ a_b**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"a__b", id, "[**a＿＿b**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"~~x~~ ~y", id, "[**∼∼x∼∼ ~y**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"a||b|c", id, "[**aǀǀb|c**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"`a`", id, "[**ˋaˋ**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{"<t:1>", id, "[**‹t:1>**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		{`a\b`, id, "[**a∖b**](<https://steamcommunity.com/profiles/76561198000000001>)"},
		// Without a SteamID, names are still bold and escaped.
		{"*x*", "", `**\*x\***`},
		{`back\slash`, "", `**back\\slash**`},
		{"<@123> :smile:", "", `**\<\@123\> \:smile\:**`},
		{"two\nlines", "", "**two lines**"},
		{"  padded  ", "", "**padded**"},
		{"Ünïcødé 名前", "", "**Ünïcødé 名前**"},
		{"   ", id, ""},
	} {
		if got := playerNameMarkdown(c.name, c.steamID); got != c.want {
			t.Errorf("playerNameMarkdown(%q, %q) = %q, want %q", c.name, c.steamID, got, c.want)
		}
	}
}

func TestAddNameMarkdown(t *testing.T) {
	var v any
	if err := json.Unmarshal([]byte(`{
		"items": [
			{"steam_id": "76561198000000001", "name": "Test*Alpha", "kills": 3},
			{"steam_id": "76561198000000002", "name": null},
			{"weapon_name": "m4a1", "name": "not a player"}
		],
		"player": {"steam_id": "76561198000000003", "name": "TestPlayerBeta"}
	}`), &v); err != nil {
		t.Fatal(err)
	}
	addNameMarkdown(v)
	obj := v.(map[string]any)
	items := obj["items"].([]any)
	if got := items[0].(map[string]any)["name_md"]; got != "[**Test∗Alpha**](<https://steamcommunity.com/profiles/76561198000000001>)" {
		t.Errorf("first item name_md = %v", got)
	}
	for i := 1; i < 3; i++ {
		if _, ok := items[i].(map[string]any)["name_md"]; ok {
			t.Errorf("item %d got a name_md: %v", i, items[i])
		}
	}
	if got := obj["player"].(map[string]any)["name_md"]; got != "[**TestPlayerBeta**](<https://steamcommunity.com/profiles/76561198000000003>)" {
		t.Errorf("nested player name_md = %v", got)
	}
}

func TestAddNameMarkdownColumn(t *testing.T) {
	res := &QueryResult{
		Columns: []string{"steam_id", "name", "kills"},
		Rows: [][]any{
			{"76561198000000001", "TestPlayerAlpha", int64(5)},
			{int64(76561198000000002), "_Beta_", int64(4)}, // bigint SteamID column
			{"76561198000000003", nil, int64(1)},
		},
	}
	addNameMarkdownColumn(res)
	want := &QueryResult{
		Columns: []string{"steam_id", "name", "kills", "name_md"},
		Rows: [][]any{
			{"76561198000000001", "TestPlayerAlpha", int64(5), "[**TestPlayerAlpha**](<https://steamcommunity.com/profiles/76561198000000001>)"},
			{int64(76561198000000002), "_Beta_", int64(4), "[**＿Beta＿**](<https://steamcommunity.com/profiles/76561198000000002>)"},
			{"76561198000000003", nil, int64(1), nil},
		},
	}
	if !reflect.DeepEqual(res, want) {
		t.Errorf("got %#v\nwant %#v", res, want)
	}

	// Without a steam_id column there is nothing to link, but the name is still
	// written bold like every other.
	plain := &QueryResult{Columns: []string{"name", "kills"}, Rows: [][]any{{"TestPlayerAlpha", int64(1)}}}
	addNameMarkdownColumn(plain)
	if !reflect.DeepEqual(plain, &QueryResult{Columns: []string{"name", "kills", "name_md"},
		Rows: [][]any{{"TestPlayerAlpha", int64(1), "**TestPlayerAlpha**"}}}) {
		t.Errorf("name-only result: %#v", plain)
	}
	addNameMarkdownColumn(nil)
}

// A row naming two players (issue #114: who someone team killed most) pairs
// each name with the steam_id sharing its prefix.
func TestAddNameMarkdownColumnPrefixes(t *testing.T) {
	res := &QueryResult{
		Columns: []string{"attacker_name", "attacker_steam_id", "victim", "victim_steam_id", "team_kills", "map_name"},
		Rows:    [][]any{{"TestPlayerAlpha", int64(76561198000000001), "[TAG] Beta*", "76561198000000002", int64(9), "ministry"}},
	}
	addNameMarkdownColumn(res)
	want := &QueryResult{
		Columns: []string{"attacker_name", "attacker_steam_id", "victim", "victim_steam_id", "team_kills", "map_name", "attacker_name_md", "victim_md"},
		Rows: [][]any{{"TestPlayerAlpha", int64(76561198000000001), "[TAG] Beta*", "76561198000000002", int64(9), "ministry",
			"[**TestPlayerAlpha**](<https://steamcommunity.com/profiles/76561198000000001>)", "[**[TAG] Beta∗**](<https://steamcommunity.com/profiles/76561198000000002>)"}},
	}
	if !reflect.DeepEqual(res, want) {
		t.Errorf("got %#v\nwant %#v", res, want)
	}

	// A result that already has the column keeps it.
	again := &QueryResult{Columns: []string{"name", "steam_id", "name_md"}, Rows: [][]any{{"A", "1", "x"}}}
	addNameMarkdownColumn(again)
	if len(again.Columns) != 3 {
		t.Errorf("name_md added twice: %v", again.Columns)
	}
}

func TestFindPlayersHasNameMarkdown(t *testing.T) {
	var searched []string
	stats := fakeStats(t, map[string]string{"76561198000000001": "Test Player Beta"}, &searched)
	cfg := &Config{Servers: map[string]GameServer{"main": {Name: "main", StatsAPIURL: "unused"}}, ServerOrder: []string{"main"}}
	ts := NewToolset(cfg, stats, nil, nil, nil)
	out, err := ts.Run(context.Background(), &toolContext{}, "find_players", json.RawMessage(`{"name":"beta"}`))
	if err != nil {
		t.Fatal(err)
	}
	// The model gets the link as written, not with <> escaped as \u003c\u003e.
	encoded, err := encodeToolResult(out)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(encoded, `"name_md":"[**Test Player Beta**](<https://steamcommunity.com/profiles/76561198000000001>)"`) {
		t.Errorf("find_players result has no name_md: %s", encoded)
	}
}

func TestSystemPromptPlayerNames(t *testing.T) {
	prompt := buildSystemPrompt(&Config{}, true)
	for _, want := range []string{"name_md", "never name_md"} {
		if !strings.Contains(prompt, want) {
			t.Errorf("system prompt does not mention %q", want)
		}
	}
}
