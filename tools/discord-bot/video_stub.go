//go:build !astiav

package main

import (
	"errors"
	"image"
)

// videoAvailable says this build can encode video. Without -tags astiav (and
// FFmpeg to link against: see the Dockerfile) it can't, and map_playback is
// not offered.
const videoAvailable = false

var errNoVideo = errors.New("this build of the bot can't encode video")

func encodeMP4(w, h, fps, crf int, frames func(yield func(*image.RGBA) error) error) ([]byte, error) {
	return nil, errNoVideo
}
