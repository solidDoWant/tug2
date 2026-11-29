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
	return linkPlayerNames(text, names)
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

// steamLink matches a markdown link to a Steam profile, with any parentheses
// around it and the space before them: what the model writes when it links a
// name itself, e.g. "pl0x ([profile](<https://steamcommunity.com/profiles/...>))".
var steamLink = regexp.MustCompile(` ?\(?\[([^\]\n]*)\]\(<?https://steamcommunity\.com/profiles/[0-9]+/?>?\)\)?`)

// dropModelProfileLinks removes the profile links the model made itself: a
// link labelled with a player's name becomes their name_md, any other (such
// as "profile") goes, since the name beside it is linked anyway.
// name_md's own links, whose label is the bold name, are kept.
func dropModelProfileLinks(s string, names map[string]string) string {
	return steamLink.ReplaceAllStringFunc(s, func(m string) string {
		label := steamLink.FindStringSubmatch(m)[1]
		if strings.HasPrefix(label, "**") {
			return m
		}
		if md, ok := names[label]; ok {
			lead := ""
			if strings.HasPrefix(m, " ") {
				lead = " "
			}
			return lead + md
		}
		return ""
	})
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
