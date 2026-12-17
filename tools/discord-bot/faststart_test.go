package main

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func mp4Box(typ string, body ...[]byte) []byte {
	b := bytes.Join(body, nil)
	out := make([]byte, 8, 8+len(b))
	binary.BigEndian.PutUint32(out, uint32(8+len(b)))
	copy(out[4:], typ)
	return append(out, b...)
}

func TestFaststart(t *testing.T) {
	ftyp := mp4Box("ftyp", []byte("isom\x00\x00\x02\x00"))
	free := mp4Box("free")
	media := []byte("chunk-one|chunk-two")
	mdat := mp4Box("mdat", media)
	mdatData := len(ftyp) + len(free) + 8 // where the media starts in the original file
	stco := make([]byte, 16)
	binary.BigEndian.PutUint32(stco[4:], 2)
	binary.BigEndian.PutUint32(stco[8:], uint32(mdatData))
	binary.BigEndian.PutUint32(stco[12:], uint32(mdatData+10))
	co64 := make([]byte, 16)
	binary.BigEndian.PutUint32(co64[4:], 1)
	binary.BigEndian.PutUint64(co64[8:], uint64(mdatData+10))
	moov := mp4Box("moov", mp4Box("mvhd", make([]byte, 4)),
		mp4Box("trak", mp4Box("mdia", mp4Box("minf", mp4Box("stbl", mp4Box("stco", stco))))),
		mp4Box("trak", mp4Box("mdia", mp4Box("minf", mp4Box("stbl", mp4Box("co64", co64))))))
	in := bytes.Join([][]byte{ftyp, free, mdat, moov}, nil)

	out, err := faststart(in)
	if err != nil {
		t.Fatal(err)
	}
	if len(out) != len(in) {
		t.Fatalf("length %d, want %d", len(out), len(in))
	}
	// ftyp, free, then moov, then mdat.
	if at := len(ftyp) + len(free); string(out[at+4:at+8]) != "moov" || string(out[at+len(moov)+4:at+len(moov)+8]) != "mdat" {
		t.Fatalf("order: %q", out)
	}
	// Every offset still points at its chunk.
	chunkAt := func(off int) string { return string(out[off : off+9]) }
	i := bytes.Index(out, []byte("stco")) + 4
	if got := chunkAt(int(binary.BigEndian.Uint32(out[i+8:]))); got != "chunk-one" {
		t.Errorf("stco[0] points at %q", got)
	}
	if got := chunkAt(int(binary.BigEndian.Uint32(out[i+12:]))); got != "chunk-two" {
		t.Errorf("stco[1] points at %q", got)
	}
	j := bytes.Index(out, []byte("co64")) + 4
	if got := chunkAt(int(binary.BigEndian.Uint64(out[j+8:]))); got != "chunk-two" {
		t.Errorf("co64[0] points at %q", got)
	}
	// Already fast-started: unchanged. Broken: an error.
	if again, err := faststart(out); err != nil || !bytes.Equal(again, out) {
		t.Errorf("second pass changed it: %v", err)
	}
	if _, err := faststart(in[:len(in)-5]); err == nil {
		t.Error("a truncated file was accepted")
	}
	if _, err := faststart(bytes.Join([][]byte{ftyp, mdat}, nil)); err == nil {
		t.Error("a file without moov was accepted")
	}
}
