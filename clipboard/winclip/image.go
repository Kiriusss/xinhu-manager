package winclip

import (
	"bytes"
	"errors"
)

var (
	ErrChanged = errors.New("clipboard changed during conversion")
	ErrBusy    = errors.New("clipboard is busy")
	ErrImage   = errors.New("unsupported, damaged or oversized clipboard image")
)

type imageFormat struct {
	id  uintptr
	dib bool
}

func (f imageFormat) limit() int {
	if f.dib {
		return maxDIB
	}
	return maxPNG + 64 // Allow for GlobalAlloc padding.
}

// Many owners advertise a registered PNG alongside native and synthesized
// bitmaps. Read one at a time, outside the clipboard lock during conversion.
// A broken representation must not suppress other images or leak alt text.
func readImage(formats []imageFormat, load func(imageFormat) ([]byte, error), unchanged func() bool) ([]byte, error) {
	var busy bool
	for _, f := range formats {
		if !unchanged() {
			return nil, ErrChanged
		}
		b, err := load(f)
		if !unchanged() || err == ErrChanged {
			return nil, ErrChanged
		}
		if err != nil {
			busy = busy || err == ErrBusy
			continue
		}
		var png []byte
		if f.dib {
			png = wirePNG(decodeDIB(b))
		} else {
			png = wirePNG(decodePNG(bytes.TrimRight(b, "\x00")))
		}
		if !unchanged() {
			return nil, ErrChanged
		}
		if len(png) > 0 {
			return png, nil
		}
	}
	if busy {
		return nil, ErrBusy
	}
	return nil, ErrImage
}
