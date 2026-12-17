//go:build !astiav

package main

import "image"

// videoAvailable says this build can encode video. Without -tags astiav (and
// FFmpeg to link against: see the Dockerfile) it can't, and map_playback is
// not offered.
const videoAvailable = false

func encodeMP4(w, h, fps, crf int, frames func(yield func(*image.RGBA) error) error) ([]byte, error) {
	return nil, errNoVideo
}
