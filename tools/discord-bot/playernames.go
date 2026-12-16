package main

import (
	"slices"
	"strconv"
	"strings"
	"unicode"
)

// Player names in replies are written one way everywhere, so readers can pick
// them out: bold, and linked to the Steam profile when the SteamID is known.
// The model is unreliable at escaping names and building links itself, so the
// tools hand it a ready-made name_md next to each name to copy as is.

// markdownSpecials are the characters Discord markdown may treat as syntax in
// or around a name: emphasis, code, spoilers, quotes, headings, lists, masked
// links, mentions and timestamps (<...>), and :emoji:. In plain text Discord
// shows a backslash-escaped punctuation character literally, so escaping one
// that would have been plain text anyway is harmless; inside a masked link's
// text it shows the backslash, so linked names aren't escaped (see
// playerNameMarkdown).
const markdownSpecials = "\\*_~`|<>[]()#-:@"

// escapeMarkdown makes s display literally in Discord markdown. Line breaks
// become spaces, since a name never spans lines.
func escapeMarkdown(s string) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case r == '\n' || r == '\r' || r == '\t':
			b.WriteByte(' ')
		case strings.ContainsRune(markdownSpecials, r):
			b.WriteByte('\\')
			b.WriteRune(r)
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

// steamProfileURL is a player's public Steam profile page.
func steamProfileURL(steamID string) string {
	return "https://steamcommunity.com/profiles/" + steamID
}

// playerNameMarkdown formats a player name for a reply: bold, and with a
// SteamID a masked link to the profile. The <url> form stops Discord from
// adding a preview embed for every linked name. It returns "" for a blank name.
//
// Discord doesn't process backslash escapes inside a masked link's text (it
// shows "\[TAG\]" there), so a linked name is written as it is. Only a name
// that is safe there (see linkSafeName) is linked; any other is bold and
// escaped, which Discord does honour in plain text, without a link.
func playerNameMarkdown(name, steamID string) string {
	name = strings.TrimSpace(strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == '\t' {
			return ' ' // a name never spans lines
		}
		return r
	}, name))
	if name == "" {
		return ""
	}
	if isSteamID64(steamID) && linkSafeName(name) {
		return "[**" + name + "**](<" + steamProfileURL(steamID) + ">)"
	}
	return "**" + escapeMarkdown(name) + "**"
}

// linkSafeName reports whether name, unescaped inside "[**...**](...)", is
// shown as it is: no bold or italic markers (*, or _ other than between two
// letters or digits), no strikethrough, spoiler or code pairs (~~, ||, two
// backticks), no <...> mentions or timestamps, no backslash, and square
// brackets that pair up (an unpaired one ends or breaks the link text).
func linkSafeName(name string) bool {
	if strings.ContainsAny(name, "*<\\") || strings.Contains(name, "~~") || strings.Contains(name, "||") ||
		strings.Count(name, "`") > 1 {
		return false
	}
	runes := []rune(name)
	depth := 0
	for i, r := range runes {
		switch r {
		case '[':
			depth++
		case ']':
			if depth--; depth < 0 {
				return false
			}
		case '_':
			if i == 0 || i == len(runes)-1 || !isWordRune(runes[i-1]) || !isWordRune(runes[i+1]) {
				return false
			}
		}
	}
	return depth == 0
}

func isWordRune(r rune) bool { return unicode.IsLetter(r) || unicode.IsDigit(r) }

func isSteamID64(s string) bool {
	if len(s) != 17 {
		return false
	}
	for _, r := range s {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// addNameMarkdown walks a decoded stats-api response and adds name_md next to
// every player name. The API names players only in objects that also carry
// their steam_id ({"steam_id": ..., "name": ...}).
func addNameMarkdown(v any) {
	switch v := v.(type) {
	case map[string]any:
		if name, ok := v["name"].(string); ok {
			if id, ok := v["steam_id"].(string); ok {
				if md := playerNameMarkdown(name, id); md != "" {
					v["name_md"] = md
				}
			}
		}
		for _, e := range v {
			addNameMarkdown(e)
		}
	case []any:
		for _, e := range v {
			addNameMarkdown(e)
		}
	}
}

// addNameMarkdownColumn adds a <name column>_md column for each player a
// query_stats result names. A name column is paired with the steam_id column
// that shares its prefix: name and steam_id, victim_name and victim_steam_id,
// or victim and victim_steam_id (a query naming both a killer and a victim has
// to alias one of them). A name column with no steam_id beside it can't be
// linked; a plain "name" column still gets name_md, bold, so the reply writes
// it the way it writes every other name (issue #114).
func addNameMarkdownColumn(res *QueryResult) {
	if res == nil {
		return
	}
	type pair struct{ name, id int }
	var pairs []pair
	used := map[int]bool{}
	for id, col := range res.Columns {
		prefix, ok := strings.CutSuffix(col, "steam_id")
		if !ok {
			continue
		}
		for _, n := range []string{prefix + "name", strings.TrimSuffix(prefix, "_")} {
			if i := slices.Index(res.Columns, n); n != "" && i >= 0 && !used[i] {
				used[i] = true
				pairs = append(pairs, pair{i, id})
				break
			}
		}
	}
	if i := slices.Index(res.Columns, "name"); i >= 0 && !used[i] {
		pairs = append(pairs, pair{i, -1})
	}
	for _, p := range pairs {
		md := res.Columns[p.name] + "_md"
		if slices.Contains(res.Columns, md) {
			continue
		}
		res.Columns = append(res.Columns, md)
		for i, row := range res.Rows {
			name, _ := row[p.name].(string)
			var id string
			if p.id >= 0 {
				switch v := row[p.id].(type) {
				case string:
					id = v
				case int64: // some tables store the SteamID64 as a bigint
					id = strconv.FormatInt(v, 10)
				}
			}
			var cell any
			if s := playerNameMarkdown(name, id); s != "" {
				cell = s
			}
			res.Rows[i] = append(row, cell)
		}
	}
}
