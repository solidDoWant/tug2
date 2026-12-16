package main

import (
	"bytes"
	"log/slog"
	"strings"

	"github.com/bwmarrin/discordgo"
)

// A heatmap is posted as its own message after the answer, with buttons that
// switch layers and menus that pick what the heat shows and the objective
// phase. The asker's clicks change the message for everyone; anyone else gets
// a copy only they can see, with its own buttons.
//
// Each component's custom ID carries the image's whole state, so the message
// never needs a lookup to know what it shows:
//
//	hm:<request>:<s|e>:<state>:<action>
//
// s is the shared message, e someone's private copy. The request's data stays
// in memory (heatStore); a click once it is gone gets "ask again".

const heatPrefix = "hm"

var (
	showCodes = map[heatShow]byte{showBotsKilled: 'b', showPlayerDeaths: 'p', showPlayersFiring: 'f', showBotsFiring: 'g', showDamageTaken: 'd', showExplosions: 'x', showBotsDiedOther: 'o'}
	viewCodes = map[heatView]byte{viewHeat: 'h', viewCompare: 'c', viewDifference: 'v'}
)

func onOff(b bool) byte {
	if b {
		return '1'
	}
	return '0'
}

// encodeState packs a state into a few characters: show, view, compare-with
// ('-' for none), five layer flags, then the phase.
func encodeState(st heatState) string {
	cmp := byte('-')
	if c, ok := showCodes[st.Compare]; ok {
		cmp = c
	}
	return string([]byte{showCodes[st.Show], viewCodes[st.View], cmp, onOff(st.Obj), onOff(st.Spawn), onOff(st.Rings), onOff(st.Lines), onOff(st.Contours)}) + st.Phase
}

func decodeState(code string) (heatState, bool) {
	if len(code) < 8 || len(code) > 9 {
		return heatState{}, false
	}
	var st heatState
	found := 0
	for s, c := range showCodes {
		if code[0] == c {
			st.Show = s
			found++
		}
		if code[2] == c {
			st.Compare = s
		}
	}
	for v, c := range viewCodes {
		if code[1] == c {
			st.View = v
			found++
		}
	}
	if found != 2 {
		return heatState{}, false
	}
	st.Obj, st.Spawn, st.Rings, st.Lines, st.Contours = code[3] == '1', code[4] == '1', code[5] == '1', code[6] == '1', code[7] == '1'
	st.Phase = code[8:]
	if st.Phase != "" && st.Phase != "!" && (st.Phase[0] < 'A' || st.Phase[0] > 'Z') {
		return heatState{}, false
	}
	return st, true
}

func heatCustomID(id string, private bool, st heatState, action string) string {
	scope := "s"
	if private {
		scope = "e"
	}
	return strings.Join([]string{heatPrefix, id, scope, encodeState(st), action}, ":")
}

// parseHeatCustomID splits a heatmap component's ID.
func parseHeatCustomID(cid string) (id string, private bool, st heatState, action string, ok bool) {
	parts := strings.Split(cid, ":")
	if len(parts) != 5 || parts[0] != heatPrefix || (parts[2] != "s" && parts[2] != "e") {
		return "", false, heatState{}, "", false
	}
	st, ok = decodeState(parts[3])
	return parts[1], parts[2] == "e", st, parts[4], ok
}

// applyHeatAction is the state after a click: a button toggles its layer; a
// menu sets what the heat shows or the phase.
func applyHeatAction(st heatState, action string, values []string) heatState {
	value := ""
	if len(values) > 0 {
		value = values[0]
	}
	switch action {
	case "o":
		st.Obj = !st.Obj
	case "s":
		st.Spawn = !st.Spawn
	case "r":
		st.Rings = !st.Rings
	case "l":
		st.Lines = !st.Lines
	case "c":
		st.Contours = !st.Contours
	case "H":
		if s, err := parseShow(value, st.Show); err == nil {
			st.Show = s
		}
	case "P":
		if p, err := parsePhase(value); err == nil {
			st.Phase = p
		}
	}
	return st
}

// heatComponents are the buttons and menus under an image.
func heatComponents(d *heatData, id string, private bool, st heatState) []discordgo.MessageComponent {
	button := func(label, action string, on, disabled bool) discordgo.Button {
		style := discordgo.SecondaryButton
		if on && !disabled {
			style = discordgo.PrimaryButton
		}
		return discordgo.Button{Label: label, Style: style, Disabled: disabled, CustomID: heatCustomID(id, private, st, action)}
	}
	hasCache := false
	for _, o := range d.Objectives {
		hasCache = hasCache || o.Cache
	}
	objLabel := "Objectives"
	if hasCache {
		objLabel = "Objectives and caches"
	}
	buttons := []discordgo.MessageComponent{
		button(objLabel, "o", st.Obj, len(d.Objectives) == 0),
		button("Spawn zones", "s", st.Spawn, len(d.Zones) == 0),
	}
	if st.View == viewHeat {
		buttons = append(buttons,
			button("Player deaths", "r", st.Rings, st.Show == showPlayerDeaths || st.Show == showDamageTaken),
			button("Kill lines", "l", st.Lines, !st.Show.hasLines()),
			button("Death outlines", "c", st.Contours, !st.Show.botSide()))
	}
	rows := []discordgo.MessageComponent{discordgo.ActionsRow{Components: buttons}}

	if st.View == viewHeat {
		var opts []discordgo.SelectMenuOption
		for _, s := range heatShows {
			opts = append(opts, discordgo.SelectMenuOption{Label: "Heat: " + s.title(), Value: string(s), Default: s == st.Show})
		}
		rows = append(rows, discordgo.ActionsRow{Components: []discordgo.MessageComponent{discordgo.SelectMenu{
			CustomID: heatCustomID(id, private, st, "H"), Placeholder: "What the heat shows", Options: opts,
		}}})
	}
	if d.Phased && len(d.Objectives) > 0 {
		opts := []discordgo.SelectMenuOption{{Label: "The whole game", Value: "all", Default: st.Phase == ""}}
		for _, o := range d.Objectives {
			if len(opts) >= 24 {
				break
			}
			l := cpLetter(o.CP)
			opts = append(opts, discordgo.SelectMenuOption{Label: "While attacking " + l, Value: l, Default: st.Phase == l})
		}
		opts = append(opts, discordgo.SelectMenuOption{Label: "Counterattacks", Value: "counterattacks", Default: st.Phase == "!"})
		rows = append(rows, discordgo.ActionsRow{Components: []discordgo.MessageComponent{discordgo.SelectMenu{
			CustomID: heatCustomID(id, private, st, "P"), Placeholder: "When", Options: opts,
		}}})
	}
	return rows
}

func heatFile(png []byte) *discordgo.File {
	return &discordgo.File{Name: "heatmap.png", ContentType: "image/png", Reader: bytes.NewReader(png)}
}

// sendHeatmap posts an answer's map image with its components, and remembers
// who asked: their clicks change it for everyone.
func (b *Bot) sendHeatmap(log *slog.Logger, threadID, userID string, h *heatmapReply) {
	store := b.agent.tools.heatmaps
	e := store.get(h.ID)
	if e == nil {
		return
	}
	store.setAsker(h.ID, userID)
	if _, err := b.session.ChannelMessageSendComplex(threadID, &discordgo.MessageSend{
		Files:           []*discordgo.File{heatFile(h.PNG)},
		Components:      heatComponents(e.data, h.ID, false, h.State),
		AllowedMentions: noMentions,
	}); err != nil {
		log.Error("sending heatmap", "err", err)
	}
}

// onHeatmapInteraction redraws an image for a click on one of its
// components.
func (b *Bot) onHeatmapInteraction(s *discordgo.Session, i *discordgo.InteractionCreate) {
	data := i.MessageComponentData()
	id, private, st, action, ok := parseHeatCustomID(data.CustomID)
	if !ok {
		return
	}
	entry := b.agent.tools.heatmaps.get(id)
	if entry == nil {
		b.ephemeral(i, "This map has expired. Ask me for it again.")
		return
	}
	user := i.User
	if i.Member != nil {
		user = i.Member.User
	}
	if user == nil {
		return
	}
	st = applyHeatAction(st, action, data.Values)
	// Someone else's click on the shared message gets their own copy.
	copyFor := !private && user.ID != entry.asker
	respType := discordgo.InteractionResponseDeferredMessageUpdate
	var flags discordgo.MessageFlags
	if copyFor {
		respType, flags = discordgo.InteractionResponseDeferredChannelMessageWithSource, discordgo.MessageFlagsEphemeral
	}
	if err := s.InteractionRespond(i.Interaction, &discordgo.InteractionResponse{
		Type: respType, Data: &discordgo.InteractionResponseData{Flags: flags},
	}); err != nil {
		slog.Error("acknowledging heatmap click", "err", err)
		return
	}
	img, err := renderHeatmap(entry.data, st)
	if err != nil {
		slog.Error("redrawing heatmap", "id", id, "err", err)
		_, _ = s.FollowupMessageCreate(i.Interaction, true, &discordgo.WebhookParams{
			Content: "I couldn't redraw that map; please try again.", Flags: discordgo.MessageFlagsEphemeral,
		})
		return
	}
	components := heatComponents(entry.data, id, private || copyFor, st)
	edit := &discordgo.WebhookEdit{Files: []*discordgo.File{heatFile(img)}, Components: &components}
	if !copyFor {
		// Replace the old image rather than add another.
		edit.Attachments = &[]*discordgo.MessageAttachment{}
	}
	if _, err := s.InteractionResponseEdit(i.Interaction, edit); err != nil {
		slog.Error("editing heatmap", "id", id, "err", err)
	}
}
