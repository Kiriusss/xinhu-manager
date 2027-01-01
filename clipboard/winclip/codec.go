// Package winclip translates a single clipboard change to text, a static PNG or local file paths.
// The codecs stay independent of Win32 to test without accessing a real clipboard.
package winclip

import (
	"bytes"
	"encoding/binary"
	"errors"
	"image"
	"image/draw"
	"image/png"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

const (
	maxText   = 1 << 20
	maxPNG    = 48 << 20
	maxPixels = 16_777_216
	maxSide   = 16_384
	// One LF byte may expand to UTF-16 CRLF. Allow allocation alignment.
	maxUTF16 = 4*maxText + 64
	maxDIB   = 4*maxPixels + 4096
)

var (
	le         = binary.LittleEndian
	errInvalid = errors.New("unsupported or invalid clipboard data")
)

func windowsText(data []byte) ([]byte, error) {
	if len(data) == 0 || len(data) > maxText || !utf8.Valid(data) || bytes.IndexByte(data, 0) >= 0 {
		return nil, errInvalid
	}
	s := strings.ReplaceAll(string(data), "\r\n", "\n")
	s = strings.ReplaceAll(s, "\n", "\r\n")
	units := utf16.Encode([]rune(s))
	buf := make([]byte, (len(units)+1)*2)
	for i, u := range units {
		le.PutUint16(buf[i*2:], u)
	}
	return buf, nil
}

func wireText(buf []byte) []byte {
	if len(buf) > maxUTF16 {
		return nil
	}
	var s strings.Builder
	for len(buf) >= 2 {
		r := rune(le.Uint16(buf))
		buf = buf[2:]
		switch {
		case r == 0:
			return []byte(s.String())
		case r == '\r' && len(buf) >= 2 && le.Uint16(buf) == '\n':
			r = '\n'
			buf = buf[2:]
		case utf16.IsSurrogate(r):
			if len(buf) < 2 {
				return nil
			}
			r = utf16.DecodeRune(r, rune(le.Uint16(buf)))
			if r == utf8.RuneError {
				return nil
			}
			buf = buf[2:]
		}
		s.WriteRune(r)
		if s.Len() > maxText {
			return nil
		}
	}
	return nil // CF_UNICODETEXT requires a terminating NUL.
}

func validSize(w, h int) bool {
	return w > 0 && h > 0 && w <= maxSide && h <= maxSide && w*h <= maxPixels
}

func decodePNG(data []byte) image.Image {
	if len(data) > maxPNG {
		return nil
	}
	cfg, err := png.DecodeConfig(bytes.NewReader(data))
	if err != nil || !validSize(cfg.Width, cfg.Height) {
		return nil
	}
	im, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		return nil
	}
	return im
}

type pngBuffer struct{ data []byte }

func (out *pngBuffer) Write(b []byte) (int, error) {
	if len(b) > maxPNG-len(out.data) {
		return 0, errInvalid
	}
	// Limit spare capacity, too. A bytes.Buffer can double from 40 to
	// 80 MiB on the final rows of a 5K screenshot, then sit in a queue.
	n := len(out.data) + len(b)
	if n > cap(out.data) {
		next := make([]byte, len(out.data), min(maxPNG, max(n, 2*cap(out.data))))
		copy(next, out.data)
		out.data = next
	}
	out.data = append(out.data, b...)
	return len(b), nil
}

// Re-encoding also discards source metadata and GlobalAlloc padding.
func wirePNG(im image.Image) []byte {
	if im == nil || !validSize(im.Bounds().Dx(), im.Bounds().Dy()) {
		return nil
	}
	var b pngBuffer
	if png.Encode(&b, im) != nil {
		return nil
	}
	return b.data
}

// CF_DIB and CF_DIBV5 are packed DIBs, with no BITMAPFILEHEADER.
// Accept standard BGR/BGRA layouts only. No indexed color tables,
// compression, linked profiles, or external image references.
func decodeDIB(data []byte) image.Image {
	if len(data) < 40 || len(data) > maxDIB {
		return nil
	}
	header := int(le.Uint32(data))
	switch header {
	case 40, 52, 56, 108, 124:
	default:
		return nil
	}
	if header > len(data) || le.Uint16(data[12:]) != 1 || le.Uint32(data[32:]) != 0 {
		return nil
	}
	if header == 124 && (le.Uint32(data[112:]) != 0 || le.Uint32(data[116:]) != 0) {
		return nil
	}
	w, h := int(int32(le.Uint32(data[4:]))), int(int32(le.Uint32(data[8:])))
	topDown := h < 0
	if topDown {
		h = -h
	}
	if !validSize(w, h) {
		return nil
	}
	depth := le.Uint16(data[14:])
	if depth != 24 && depth != 32 {
		return nil
	}
	offset := header
	alpha := false
	switch le.Uint32(data[16:]) {
	case 0: // BI_RGB, high byte is reserved for 32 bpp.
	case 3: // BI_BITFIELDS; BITMAPINFOHEADER stores three masks after header.
		if depth != 32 || len(data) < 52 || le.Uint32(data[40:]) != 0x00ff0000 ||
			le.Uint32(data[44:]) != 0x0000ff00 || le.Uint32(data[48:]) != 0x000000ff {
			return nil
		}
		if header == 40 {
			offset += 12
		}
		if header >= 56 && le.Uint32(data[52:]) != 0 {
			if le.Uint32(data[52:]) != 0xff000000 {
				return nil
			}
			alpha = true
		}
	default:
		return nil
	}
	step := int(depth) / 8
	stride := (step*w + 3) &^ 3
	if len(data)-offset < stride*h {
		return nil
	}
	im := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		row := y
		if !topDown {
			row = h - 1 - y
		}
		bgr := data[offset+row*stride:][:stride]
		pix := im.Pix[y*im.Stride:][:im.Stride]
		for i, j := 0, 0; i < w*step; i, j = i+step, j+4 {
			pix[j], pix[j+1], pix[j+2], pix[j+3] = bgr[i+2], bgr[i+1], bgr[i], 255
			if alpha {
				pix[j+3] = bgr[i+3]
			}
		}
	}
	return im
}

// Keep original transparency in the registered PNG. Supply a 24-bit DIB
// on white as a fallback for Windows programs without PNG support.
func windowsDIB(im image.Image) []byte {
	if im == nil {
		return nil
	}
	w, h := im.Bounds().Dx(), im.Bounds().Dy()
	if !validSize(w, h) {
		return nil
	}
	// Direct RGB data is already premultiplied. Convert all other PNG
	// layouts one row at a time instead of allocating another full bitmap.
	rgba, ok := im.(*image.RGBA)
	if !ok {
		rgba = image.NewRGBA(image.Rect(0, 0, w, 1))
	}
	stride := (w*3 + 3) &^ 3
	buf := make([]byte, 40+stride*h)
	le.PutUint32(buf, 40)
	le.PutUint32(buf[4:], uint32(w))
	le.PutUint32(buf[8:], uint32(h))
	le.PutUint16(buf[12:], 1)
	le.PutUint16(buf[14:], 24)
	le.PutUint32(buf[20:], uint32(stride*h))
	for y := 0; y < h; y++ {
		row := y
		if !ok {
			draw.Draw(rgba, rgba.Bounds(), im, im.Bounds().Min.Add(image.Pt(0, y)), draw.Src)
			row = 0
		}
		pix := rgba.Pix[row*rgba.Stride:][:4*w]
		bgr := buf[40+(h-1-y)*stride:][:stride]
		for i, j := 0, 0; i < w*4; i, j = i+4, j+3 {
			white := 255 - pix[i+3]
			bgr[j], bgr[j+1], bgr[j+2] = pix[i+2]+white, pix[i+1]+white, pix[i]+white
		}
	}
	return buf
}
