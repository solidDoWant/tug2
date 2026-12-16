package main

import (
	"fmt"
	"regexp"
	"strings"
	"time"
)

// The model doesn't reliably follow the reply formatting rules (it leaves
// player names unlinked, builds its own profile links, writes markdown tables
// Discord can't render and plain UTC times), so the bot puts each reply into
// shape before posting it. Code spans and blocks are never touched.

// polishReply is the model's reply as posted: see the functions it calls.
// names maps the players in this question's tool results to their name_md.
func polishReply(text string, names map[string]string) string {
	text = stripBotNotes(text)
	text = outsideCode(text, func(s string) string {
		s = dropModelProfileLinks(s, names)
		s = tablesToLists(s)
		return utcTimesToTimestamps(s)
	})
	text = linkPlayerNames(text, names)
	return outsideCode(text, func(s string) string { return unboldNames(s, names) })
}

// outsideCode applies f to the parts of text outside code spans and blocks.
// Splitting on every backtick works for both: a ``` fence is three in a row,
// so the parts between fences keep an odd index.
func outsideCode(text string, f func(string) string) string {
	parts := strings.Split(text, "`")
	for i := 0; i < len(parts); i += 2 {
		parts[i] = f(parts[i])
	}
	return strings.Join(parts, "`")
}

// steamLinkTail matches the end of a markdown link to a Steam profile, from
// the "]" closing its label: "](<https://steamcommunity.com/profiles/...>)".
// The label is found by walking back to the matching "[", since player names
// can contain square brackets (issue #117).
var steamLinkTail = regexp.MustCompile(`\]\(<?https://steamcommunity\.com/profiles/[0-9]+/?>?\)`)

// dropModelProfileLinks fixes the Steam profile links the model made itself.
// name_md is the only source of truth for a player's link, since the model
// gets URLs wrong (it has linked one player's name to another's profile):
//   - a link labelled with a player's name, plain or bold, becomes their
//     name_md, whatever URL the model gave it;
//   - a link wrapped around a name_md (or any other link) is unwrapped;
//   - a link labelled with a bold name the tools never returned is kept;
//   - any other link (such as "profile") goes, with the parentheses and space
//     around it, since the name beside it is linked anyway.
func dropModelProfileLinks(s string, names map[string]string) string {
	byLabel, isMD := nameLookups(names)
	from := 0
	for range 1000 { // each pass changes or passes one link; bounded for safety
		loc := steamLinkTail.FindStringIndex(s[from:])
		if loc == nil {
			break
		}
		closeAt, end := from+loc[0], from+loc[1]
		open := linkLabelStart(s, closeAt, byLabel, isMD)
		if open < 0 {
			from = end
			continue
		}
		label := s[open+1 : closeAt]
		var repl string
		switch md, named := byLabel[boldInner(label)]; {
		case named:
			repl = md
		case isMD[label] || steamLinkTail.MatchString(label):
			repl = label
		case strings.HasPrefix(label, "**"):
			from = end // a bold name the tools never returned: keep
			continue
		default:
			// Not a name: drop it, with any bold markers, parentheses and
			// space around it.
			if open >= 2 && s[open-2:open] == "**" && strings.HasPrefix(s[end:], "**") {
				open -= 2
				end += 2
			}
			if open > 0 && s[open-1] == '(' && end < len(s) && s[end] == ')' {
				open--
				end++
			}
			if open > 0 && s[open-1] == ' ' {
				open--
			}
		}
		if s[open:end] == repl {
			from = end
			continue
		}
		// Look again from here: an unwrapped label's own link is checked next,
		// and a replacement may be the label of an outer link.
		s = s[:open] + repl + s[end:]
		from = open
	}
	return s
}

// nameLookups maps each player name, as written and escaped, to its name_md,
// and records which strings are a name_md.
func nameLookups(names map[string]string) (byLabel map[string]string, isMD map[string]bool) {
	byLabel = make(map[string]string, 2*len(names))
	isMD = make(map[string]bool, len(names))
	for name, md := range names {
		byLabel[name] = md
		byLabel[escapeMarkdown(name)] = md
		isMD[md] = true
	}
	return byLabel, isMD
}

// linkLabelStart returns the index of the "[" opening the label of the link
// whose "]" is at closeAt, or -1. The label starts at the nearest "[" that
// makes it a known name or name_md, else at the bracket matching the "]": a
// name with an unpaired bracket can't be matched by counting.
func linkLabelStart(s string, closeAt int, byLabel map[string]string, isMD map[string]bool) int {
	for i := closeAt - 1; i >= 0 && s[i] != '\n'; i-- {
		if s[i] == '[' && (byLabel[boldInner(s[i+1:closeAt])] != "" || isMD[s[i+1:closeAt]]) {
			return i
		}
	}
	return matchingOpenBracket(s, closeAt)
}

// unboldNames removes bold markers the model put around a name that is bold
// already (issue #119): "**[**name**](<profile>)**" shows stray asterisks in
// Discord instead of a bold link, and "****name****" for an unlinked name_md
// isn't bold at all. Any bold-labelled profile link is unwrapped, not only a
// known player's.
func unboldNames(s string, names map[string]string) string {
	for _, md := range names {
		if !strings.HasPrefix(md, "[") {
			s = strings.ReplaceAll(s, "**"+md+"**", md)
		}
	}
	byLabel, isMD := nameLookups(names)
	from := 0
	for range 1000 { // each pass changes or passes one link; bounded for safety
		loc := steamLinkTail.FindStringIndex(s[from:])
		if loc == nil {
			break
		}
		closeAt, end := from+loc[0], from+loc[1]
		from = end
		open := linkLabelStart(s, closeAt, byLabel, isMD)
		if open < 2 || s[open-2:open] != "**" || !strings.HasPrefix(s[end:], "**") ||
			!strings.HasPrefix(s[open+1:closeAt], "**") {
			continue
		}
		s = s[:open-2] + s[open:end] + s[end+2:]
		from = end - 2
	}
	return s
}

// boldInner is label without the ** around it, if it has them.
func boldInner(label string) string {
	if b, ok := strings.CutPrefix(label, "**"); ok {
		if b, ok := strings.CutSuffix(b, "**"); ok {
			return b
		}
	}
	return label
}

// matchingOpenBracket returns the index of the "[" that the "]" at closeAt
// closes, on the same line, counting brackets in between; -1 if none.
func matchingOpenBracket(s string, closeAt int) int {
	depth := 0
	for i := closeAt - 1; i >= 0; i-- {
		switch s[i] {
		case '\n':
			return -1
		case ']':
			if i == 0 || s[i-1] != '\\' {
				depth++
			}
		case '[':
			if i > 0 && s[i-1] == '\\' {
				continue
			}
			if depth == 0 {
				return i
			}
			depth--
		}
	}
	return -1
}

var tableSeparator = regexp.MustCompile(`^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?$`)

// tablesToLists turns markdown tables, which Discord shows as raw pipes, into
// bullet lists: one line per row, its first cell then each other cell after
// its column's heading ("- Kills: main 17,360, test 12,891").
func tablesToLists(s string) string {
	lines := strings.Split(s, "\n")
	var out []string
	for i := 0; i < len(lines); i++ {
		if i+1 < len(lines) && isTableRow(lines[i]) && tableSeparator.MatchString(strings.TrimSpace(lines[i+1])) {
			head := tableCells(lines[i])
			i += 2
			for ; i < len(lines) && isTableRow(lines[i]); i++ {
				out = append(out, tableRowAsItem(head, tableCells(lines[i])))
			}
			i--
			continue
		}
		out = append(out, lines[i])
	}
	return strings.Join(out, "\n")
}

func isTableRow(l string) bool {
	l = strings.TrimSpace(l)
	return strings.HasPrefix(l, "|") && strings.Count(l, "|") >= 2
}

func tableCells(l string) []string {
	l = strings.TrimSpace(l)
	l = strings.TrimPrefix(strings.TrimSuffix(l, "|"), "|")
	cells := strings.Split(l, "|")
	for i := range cells {
		cells[i] = strings.TrimSpace(cells[i])
	}
	return cells
}

func tableRowAsItem(head, row []string) string {
	if len(row) == 0 {
		return ""
	}
	var rest []string
	for j := 1; j < len(row); j++ {
		if row[j] == "" {
			continue
		}
		h := ""
		if j < len(head) {
			h = head[j]
		}
		if h == "" {
			rest = append(rest, row[j])
		} else {
			rest = append(rest, h+" "+row[j])
		}
	}
	if len(rest) == 0 {
		return "- " + row[0]
	}
	if row[0] == "" {
		return "- " + strings.Join(rest, ", ")
	}
	return "- " + row[0] + ": " + strings.Join(rest, ", ")
}

// utcTime matches a date and time the model wrote in UTC, e.g.
// "2026-11-21 05:43 UTC" or "2026-11-21T05:43:10 UTC".
var utcTime = regexp.MustCompile(`\b(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}(?::\d{2})?)\s?UTC\b`)

// utcTimesToTimestamps writes each UTC date and time as Discord timestamp
// markup, so every reader sees it in their own timezone. A date alone is left:
// it usually means a UTC day ("on 2026-11-28 UTC"), not an instant.
func utcTimesToTimestamps(s string) string {
	return utcTime.ReplaceAllStringFunc(s, func(m string) string {
		p := utcTime.FindStringSubmatch(m)
		layout := "2006-01-02 15:04"
		if len(p[2]) == 8 {
			layout = "2006-01-02 15:04:05"
		}
		t, err := time.Parse(layout, p[1]+" "+p[2])
		if err != nil {
			return m
		}
		return fmt.Sprintf("<t:%d:f>", t.Unix())
	})
}
