package main

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// faststart moves an MP4's moov box (its index) in front of its mdat box (the
// media), as ffmpeg's movflags=faststart does, so a player can start, and
// show the seek bar, before it has the whole file. ffmpeg's own faststart
// reopens the output by its file name, which a video written to memory has
// not got. Chunk offsets (stco/co64) inside moov are moved with it.
func faststart(b []byte) ([]byte, error) {
	type box struct {
		typ        string
		start, end int
	}
	var boxes []box
	for at := 0; at < len(b); {
		size, hdr, typ, err := boxHeader(b, at)
		if err != nil {
			return nil, err
		}
		end := at + size
		if size == 0 {
			end = len(b)
		}
		if end > len(b) || end < at+hdr {
			return nil, fmt.Errorf("mp4: box %q runs past the end", typ)
		}
		boxes = append(boxes, box{typ, at, end})
		at = end
	}
	moov, mdat := -1, -1
	for i, x := range boxes {
		switch x.typ {
		case "moov":
			moov = i
		case "mdat":
			if mdat < 0 {
				mdat = i
			}
		}
	}
	if moov < 0 || mdat < 0 {
		return nil, errors.New("mp4: no moov or mdat box")
	}
	if moov < mdat {
		return b, nil
	}
	m := append([]byte(nil), b[boxes[moov].start:boxes[moov].end]...)
	if err := shiftChunkOffsets(m, int64(len(m))); err != nil {
		return nil, err
	}
	out := make([]byte, 0, len(b))
	for i, x := range boxes {
		if i == mdat {
			out = append(out, m...)
		}
		if i != moov {
			out = append(out, b[x.start:x.end]...)
		}
	}
	return out, nil
}

// boxHeader reads the box at b[at:]: its size (0 means to the end), the
// header's length, and its type.
func boxHeader(b []byte, at int) (int, int, string, error) {
	if at+8 > len(b) {
		return 0, 0, "", errors.New("mp4: truncated box header")
	}
	size, typ, hdr := int(binary.BigEndian.Uint32(b[at:])), string(b[at+4:at+8]), 8
	if size == 1 {
		if at+16 > len(b) {
			return 0, 0, "", errors.New("mp4: truncated box header")
		}
		large := binary.BigEndian.Uint64(b[at+8:])
		if large > uint64(len(b)) {
			return 0, 0, "", fmt.Errorf("mp4: box %q is larger than the file", typ)
		}
		size, hdr = int(large), 16
	}
	return size, hdr, typ, nil
}

// mp4Containers are the boxes on the way from moov to a track's chunk offsets.
var mp4Containers = map[string]bool{"moov": true, "trak": true, "mdia": true, "minf": true, "stbl": true, "edts": true}

// shiftChunkOffsets adds delta to every chunk offset in the boxes in b (moov
// and what it contains), in place.
func shiftChunkOffsets(b []byte, delta int64) error {
	for at := 0; at < len(b); {
		size, hdr, typ, err := boxHeader(b, at)
		if err != nil {
			return err
		}
		if size == 0 {
			size = len(b) - at
		}
		if at+size > len(b) || size < hdr {
			return fmt.Errorf("mp4: box %q runs past its parent", typ)
		}
		body := b[at+hdr : at+size]
		switch {
		case mp4Containers[typ]:
			if err := shiftChunkOffsets(body, delta); err != nil {
				return err
			}
		case typ == "stco" || typ == "co64":
			if len(body) < 8 {
				return fmt.Errorf("mp4: short %s", typ)
			}
			n, width := int(binary.BigEndian.Uint32(body[4:])), 4
			if typ == "co64" {
				width = 8
			}
			if 8+n*width > len(body) {
				return fmt.Errorf("mp4: %s has fewer entries than it says", typ)
			}
			for i := range n {
				e := body[8+i*width:]
				if width == 4 {
					v := int64(binary.BigEndian.Uint32(e)) + delta
					if v > 0xFFFFFFFF {
						return errors.New("mp4: a chunk offset no longer fits in stco")
					}
					binary.BigEndian.PutUint32(e, uint32(v))
				} else {
					binary.BigEndian.PutUint64(e, binary.BigEndian.Uint64(e)+uint64(delta))
				}
			}
		}
		at += size
	}
	return nil
}
