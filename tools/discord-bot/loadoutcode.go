package main

import (
	"encoding/base64"
	"strings"
)

// Loadout codes: a suggestion as a short string a player types in game,
// !loadcode <code>, to buy it for their current class (LoadoutSaverSlots'
// sm_loadcode, which documents the format). The bot applies nothing itself.
//
// Format v1, base64url without padding: a version byte (1), then a 2-byte
// record per item - tag (1 gear, 2 weapon, 3 upgrade on the weapon before it)
// and the item's engine id in the current theater - then a big-endian
// CRC-16/CCITT-FALSE of the records' theater names, lower case, joined by
// "\n". The checksum makes a code from another theater version fail cleanly
// instead of buying the wrong items.
//
// Melee weapons are left out: a loadout load sells everything but the knife,
// so a knife in a code would be bought twice.

const (
	loadoutCodeVersion = 1
	// maxLoadoutCodeLen keeps "!loadcode <code>" inside a chat line.
	maxLoadoutCodeLen = 115
)

func crc16CCITT(data []byte) uint16 {
	crc := uint16(0xFFFF)
	for _, b := range data {
		crc ^= uint16(b) << 8
		for range 8 {
			if crc&0x8000 != 0 {
				crc = crc<<1 ^ 0x1021
			} else {
				crc <<= 1
			}
		}
	}
	return crc
}

// loadoutCode encodes l, or "" if it can't be (an item without an engine id
// that fits a byte, or a code too long to type).
func loadoutCode(m *loadoutMode, l Loadout) string {
	buf := []byte{loadoutCodeVersion}
	var names []string
	add := func(tag byte, id int, name string) bool {
		if id <= 0 || id > 255 {
			return false
		}
		buf = append(buf, tag, byte(id))
		names = append(names, strings.ToLower(name))
		return true
	}
	for _, g := range l.Gear {
		if def := m.items.Gear[g.ID]; def == nil || !add(1, def.EngineID, g.ID) {
			return ""
		}
	}
	for _, w := range l.Weapons {
		def := m.items.Weapons[w.ID]
		if def == nil {
			return ""
		}
		if def.Slot == "melee" {
			continue
		}
		if !add(2, def.EngineID, w.ID) {
			return ""
		}
		for _, a := range w.Attachments {
			if u := m.items.Upgrades[a.ID]; u == nil || !add(3, u.EngineID, a.ID) {
				return ""
			}
		}
	}
	crc := crc16CCITT([]byte(strings.Join(names, "\n")))
	buf = append(buf, byte(crc>>8), byte(crc))
	code := base64.RawURLEncoding.EncodeToString(buf)
	if len(code) > maxLoadoutCodeLen {
		return ""
	}
	return code
}
