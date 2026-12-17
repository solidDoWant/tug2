//go:build astiav

package main

import (
	"errors"
	"fmt"
	"image"
	"io"
	"strconv"

	"github.com/asticode/go-astiav"
)

// videoAvailable says this build can encode video (built with -tags astiav,
// against FFmpeg 9.0 and libx264: see the Dockerfile).
const videoAvailable = true

// memFile is a seekable file in memory for the MP4 muxer, which goes back to
// fill in box sizes.
type memFile struct {
	b   []byte
	pos int64
}

func (m *memFile) Write(p []byte) (int, error) {
	if end := m.pos + int64(len(p)); end > int64(len(m.b)) {
		m.b = append(m.b, make([]byte, end-int64(len(m.b)))...)
	}
	copy(m.b[m.pos:], p)
	m.pos += int64(len(p))
	return len(p), nil
}

func (m *memFile) Seek(offset int64, whence int) (int64, error) {
	if whence&0x10000 != 0 { // AVSEEK_SIZE: the size, without moving
		return int64(len(m.b)), nil
	}
	switch whence &^ 0x20000 { // without AVSEEK_FORCE
	case io.SeekStart:
	case io.SeekCurrent:
		offset += m.pos
	case io.SeekEnd:
		offset += int64(len(m.b))
	default:
		return 0, fmt.Errorf("unsupported seek whence %d", whence)
	}
	if offset < 0 {
		return 0, errors.New("seek before the start")
	}
	m.pos = offset
	return offset, nil
}

// encodeMP4 encodes the frames frames yields (all w by h) as an H.264 MP4 at
// fps, with x264's constant quality crf (lower is better and larger), with
// its index at the front.
func encodeMP4(w, h, fps, crf int, frames func(yield func(*image.RGBA) error) error) ([]byte, error) {
	// x264's per-encode statistics are info-level; keep warnings and errors.
	astiav.SetLogLevel(astiav.LogLevelWarning)
	codec := astiav.FindEncoderByName("libx264")
	if codec == nil {
		return nil, errors.New("libx264 is not built in")
	}
	// Freed in reverse: the muxer before its output, the encoder last.
	var cleanup []func()
	defer func() {
		for i := len(cleanup) - 1; i >= 0; i-- {
			cleanup[i]()
		}
	}()
	cc := astiav.AllocCodecContext(codec)
	if cc == nil {
		return nil, errors.New("allocating the encoder failed")
	}
	cleanup = append(cleanup, cc.Free)
	cc.SetWidth(w)
	cc.SetHeight(h)
	cc.SetPixelFormat(astiav.PixelFormatYuv420P)
	cc.SetTimeBase(astiav.NewRational(1, fps))
	cc.SetFramerate(astiav.NewRational(fps, 1))
	cc.SetGopSize(fps * 2) // a keyframe every 2 s, for seeking
	// swscale converts RGB with BT.601 coefficients into limited range; say
	// so, or players guess (BT.709 for HD) and shift the colours.
	cc.SetColorRange(astiav.ColorRangeMpeg)
	cc.SetColorSpace(astiav.ColorSpaceSmpte170M)
	cc.SetColorPrimaries(astiav.ColorPrimariesSmpte170M)
	cc.SetColorTransferCharacteristic(astiav.ColorTransferCharacteristicSmpte170M)
	// A few threads: the bot shares its node, and a round takes seconds anyway.
	cc.SetThreadCount(playbackThreads)

	out := &memFile{}
	ioc, err := astiav.AllocIOContext(1<<16, true, nil, out.Seek, out.Write)
	if err != nil {
		return nil, fmt.Errorf("allocating the output: %w", err)
	}
	cleanup = append(cleanup, ioc.Free)
	fc, err := astiav.AllocOutputFormatContext(nil, "mp4", "")
	if err != nil {
		return nil, fmt.Errorf("allocating the muxer: %w", err)
	}
	cleanup = append(cleanup, fc.Free)
	if fc.OutputFormat().Flags().Has(astiav.IOFormatFlagGlobalheader) {
		cc.SetFlags(cc.Flags().Add(astiav.CodecContextFlagGlobalHeader))
	}
	opts := astiav.NewDictionary()
	defer opts.Free()
	_ = opts.Set("preset", "veryfast", 0)
	_ = opts.Set("tune", "animation", 0)
	_ = opts.Set("crf", strconv.Itoa(crf), 0)
	if err := cc.Open(codec, opts); err != nil {
		return nil, fmt.Errorf("opening libx264: %w", err)
	}
	st := fc.NewStream(nil)
	if st == nil {
		return nil, errors.New("adding the video stream failed")
	}
	if err := st.CodecParameters().FromCodecContext(cc); err != nil {
		return nil, err
	}
	st.SetTimeBase(cc.TimeBase())

	fc.SetPb(ioc)
	if err := fc.WriteHeader(nil); err != nil {
		return nil, fmt.Errorf("writing the header: %w", err)
	}

	src, dst := astiav.AllocFrame(), astiav.AllocFrame()
	defer src.Free()
	defer dst.Free()
	for f, pf := range map[*astiav.Frame]astiav.PixelFormat{src: astiav.PixelFormatRgba, dst: astiav.PixelFormatYuv420P} {
		f.SetWidth(w)
		f.SetHeight(h)
		f.SetPixelFormat(pf)
		if err := f.AllocBuffer(0); err != nil {
			return nil, fmt.Errorf("allocating a frame: %w", err)
		}
	}
	sws, err := astiav.CreateSoftwareScaleContext(w, h, astiav.PixelFormatRgba, w, h, astiav.PixelFormatYuv420P,
		astiav.NewSoftwareScaleContextFlags(astiav.SoftwareScaleContextFlagBilinear))
	if err != nil {
		return nil, fmt.Errorf("allocating the colour conversion: %w", err)
	}
	defer sws.Free()
	pkt := astiav.AllocPacket()
	defer pkt.Free()

	drain := func() error {
		for {
			if err := cc.ReceivePacket(pkt); err != nil {
				if errors.Is(err, astiav.ErrEagain) || errors.Is(err, astiav.ErrEof) {
					return nil
				}
				return fmt.Errorf("encoding: %w", err)
			}
			pkt.RescaleTs(cc.TimeBase(), st.TimeBase())
			pkt.SetStreamIndex(st.Index())
			err := fc.WriteInterleavedFrame(pkt)
			pkt.Unref()
			if err != nil {
				return fmt.Errorf("muxing: %w", err)
			}
		}
	}
	var pts int64
	if err := frames(func(img *image.RGBA) error {
		if img.Rect.Dx() != w || img.Rect.Dy() != h {
			return fmt.Errorf("frame is %v, want %dx%d", img.Rect.Size(), w, h)
		}
		if err := src.MakeWritable(); err != nil {
			return err
		}
		if err := src.Data().FromImage(img); err != nil {
			return fmt.Errorf("copying a frame: %w", err)
		}
		if err := dst.MakeWritable(); err != nil {
			return err
		}
		if err := sws.ScaleFrame(src, dst); err != nil {
			return fmt.Errorf("converting a frame: %w", err)
		}
		dst.SetPts(pts)
		pts++
		if err := cc.SendFrame(dst); err != nil {
			return fmt.Errorf("encoding: %w", err)
		}
		return drain()
	}); err != nil {
		return nil, err
	}
	if err := cc.SendFrame(nil); err != nil {
		return nil, fmt.Errorf("flushing the encoder: %w", err)
	}
	if err := drain(); err != nil {
		return nil, err
	}
	if err := fc.WriteTrailer(); err != nil {
		return nil, fmt.Errorf("writing the trailer: %w", err)
	}
	ioc.Flush()
	return faststart(out.b)
}
