package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"sync"
	"unicode/utf8"
)

// The model only sees the text of its earlier replies in a thread, not the
// tool calls behind them, so on a follow-up it concluded that an earlier answer
// "wasn't based on the data" and retracted it. The bot remembers which tools
// each reply it posts used and shows the model that beside the reply.

// replyNotes maps the ID of a reply the bot posted to the tools it called for
// it. It lives in memory only (a restart forgets it) and keeps the most
// recent maxReplyNotes replies.
type replyNotes struct {
	mu    sync.Mutex
	notes map[string]string
	order []string
}

const maxReplyNotes = 2000

func newReplyNotes() *replyNotes { return &replyNotes{notes: map[string]string{}} }

func (n *replyNotes) put(messageID, note string) {
	if messageID == "" || note == "" {
		return
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if _, ok := n.notes[messageID]; !ok {
		n.order = append(n.order, messageID)
	}
	n.notes[messageID] = note
	for len(n.order) > maxReplyNotes {
		delete(n.notes, n.order[0])
		n.order = n.order[1:]
	}
}

func (n *replyNotes) get(messageID string) string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.notes[messageID]
}

// toolNote is the note shown to the model after one of its earlier replies:
// the tools it called, in order of first use, with a count when it called one
// more than once. Empty when it called none.
func toolNote(tools []string) string {
	if len(tools) == 0 {
		return "[Bot note, not shown to users: you answered this from your own knowledge and the thread, without calling any tools.]"
	}
	var names []string
	count := map[string]int{}
	for _, t := range tools {
		if count[t] == 0 {
			names = append(names, t)
		}
		count[t]++
	}
	for i, t := range names {
		if count[t] > 1 {
			names[i] = fmt.Sprintf("%s ×%d", t, count[t])
		}
	}
	return "[Bot note, not shown to users: for this reply you called " + strings.Join(names, ", ") + ".]"
}

// collectNameMarkdown records name -> name_md for every player in a tool
// result (its JSON as sent to the model): objects with name and name_md, and
// query_stats results' name columns with their _md columns (name and name_md,
// victim_name and victim_name_md, ...).
func collectNameMarkdown(encoded string, into map[string]string) {
	var v any
	if json.Unmarshal([]byte(encoded), &v) != nil {
		return
	}
	var walk func(any)
	walk = func(v any) {
		switch v := v.(type) {
		case map[string]any:
			name, _ := v["name"].(string)
			md, _ := v["name_md"].(string)
			if name != "" && md != "" {
				into[name] = md
			}
			if cols, ok := v["columns"].([]any); ok {
				// Every column with a <column>_md beside it (see addNameMarkdownColumn).
				rows, _ := v["rows"].([]any)
				for ni, c := range cols {
					col, _ := c.(string)
					mi := slices.Index(cols, any(col+"_md"))
					if col == "" || mi < 0 {
						continue
					}
					for _, r := range rows {
						row, _ := r.([]any)
						if ni < len(row) && mi < len(row) {
							name, _ := row[ni].(string)
							md, _ := row[mi].(string)
							if name != "" && md != "" {
								into[name] = md
							}
						}
					}
				}
			}
			for _, e := range v {
				walk(e)
			}
		case []any:
			for _, e := range v {
				walk(e)
			}
		}
	}
	walk(v)
}

// maxLinkedNames is how many different players a reply can link: a longer
// list drops the links to save space (the system prompt says so), keeping
// the names bold.
const maxLinkedNames = 10

// linkPlayerNames writes each player name the model left plain, or only bold,
// as its name_md (bold, linked to the Steam profile), since the model doesn't
// reliably copy name_md. Only whole-word occurrences outside code change, and
// names shorter than 3 characters are too likely to be words. In a reply that
// names more than maxLinkedNames players, names are bold without links: plain
// ones are made bold and bold ones are left as they are.
func linkPlayerNames(text string, names map[string]string) string {
	if len(names) == 0 {
		return text
	}
	// Longest first, so a name inside a longer one doesn't take its place.
	keys := make([]string, 0, len(names))
	mentioned := 0
	for k, md := range names {
		if utf8.RuneCountInString(k) < 3 {
			continue
		}
		keys = append(keys, k)
		if strings.Contains(text, k) || strings.Contains(text, md) || strings.Contains(text, escapeMarkdown(k)) {
			mentioned++
		}
	}
	slices.SortFunc(keys, func(a, b string) int { return len(b) - len(a) })
	if mentioned > maxLinkedNames {
		bold := make(map[string]string, len(names))
		for k, md := range names {
			bold[k] = playerNameMarkdown(k, "")
			if strings.Contains(text, md) {
				bold[k] = md // the model wrote it linked: leave it
			}
		}
		names = bold
	}
	upgradeBold := mentioned <= maxLinkedNames
	return outsideCode(text, func(s string) string { return linkNamesIn(s, keys, names, upgradeBold) })
}

func linkNamesIn(s string, keys []string, names map[string]string, upgradeBold bool) string {
	// Everything already written as name_md, and each replacement, becomes a
	// placeholder until the end, so no later (shorter) name matches inside it.
	var held []string
	hold := func(md string) string {
		held = append(held, md)
		return fmt.Sprintf("\x00%d\x00", len(held)-1)
	}
	for _, k := range keys {
		if md := names[k]; strings.Contains(s, md) {
			s = strings.ReplaceAll(s, md, hold(md))
		}
	}
	if upgradeBold {
		for _, k := range keys {
			for _, form := range []string{k, escapeMarkdown(k)} {
				if bold := "**" + form + "**"; strings.Contains(s, bold) {
					s = strings.ReplaceAll(s, bold, hold(names[k]))
				}
			}
		}
	}
	for _, k := range keys {
		var b strings.Builder
		rest := s
		for {
			i := strings.Index(rest, k)
			if i < 0 {
				b.WriteString(rest)
				break
			}
			before, after := rest[:i], rest[i+len(k):]
			if plainWordAt(before, after) {
				b.WriteString(before)
				b.WriteString(hold(names[k]))
			} else {
				b.WriteString(rest[:i+len(k)])
			}
			rest = after
		}
		s = b.String()
	}
	for i, md := range held {
		s = strings.ReplaceAll(s, fmt.Sprintf("\x00%d\x00", i), md)
	}
	return s
}

// plainWordAt reports whether a name between before and after stands alone:
// not part of a longer word, and not already bold, italic or linked.
func plainWordAt(before, after string) bool {
	prev, _ := utf8.DecodeLastRuneInString(before)
	next, _ := utf8.DecodeRuneInString(after)
	if before != "" && (isWordRune(prev) || strings.ContainsRune("*_[\\", prev)) {
		return false
	}
	if after != "" && (isWordRune(next) || strings.ContainsRune("*_]", next)) {
		return false
	}
	return true
}

// stripBotNotes removes any line the model wrote in the form of a bot note
// (see toolNote): only the bot adds those, and users must not see them.
func stripBotNotes(text string) string {
	if !strings.Contains(text, "[Bot note") {
		return text
	}
	lines := strings.Split(text, "\n")
	out := lines[:0]
	for _, l := range lines {
		if !strings.HasPrefix(strings.TrimSpace(l), "[Bot note") {
			out = append(out, l)
		}
	}
	return strings.TrimSpace(strings.Join(out, "\n"))
}
