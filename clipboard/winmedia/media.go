// Package winmedia contains opt-in Windows services for one connected desktop.
// No listeners, sampling, capture or subprocesses start on import. The caller
// owns local approval and must cancel the context on lock, pause or disconnect.
package winmedia

import (
	"bytes"
	"context"
	"errors"
	"image"
	"image/png"
)

var (
	errScreen   = errors.New("无法截取 Windows 主屏，请确认桌面未锁定")
	errTooLarge = errors.New("Windows 主屏截图超出图片传输限制")
	errSound    = errors.New("无法读取默认声音输出，请检查设备后重新开启")
	errFormat   = errors.New("默认声音输出格式不受支持")
)

const maxImageBytes = 48 << 20

func validDimensions(w, h int) bool {
	return w > 0 && h > 0 && w <= 16384 && h <= 16384 && w*h <= 16777216
}

type imageWriter struct {
	ctx context.Context
	buf bytes.Buffer
}

func (b *imageWriter) Write(p []byte) (int, error) {
	if err := b.ctx.Err(); err != nil {
		return 0, err
	}
	if len(p) > maxImageBytes-b.buf.Len() {
		return 0, errTooLarge
	}
	return b.buf.Write(p)
}

// GDI returns a top-down BGRX bitmap. The X byte is undefined; don't turn it
// into transparency or send its original contents.
func encodeScreen(ctx context.Context, w, h int, pix []byte) ([]byte, error) {
	if !validDimensions(w, h) || len(pix) != 4*w*h {
		return nil, errScreen
	}
	for y := 0; y < h; y++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		row := pix[4*w*y : 4*w*(y+1)]
		for x := 0; x < len(row); x += 4 {
			row[x], row[x+2], row[x+3] = row[x+2], row[x], 255
		}
	}
	im := &image.RGBA{Pix: pix, Stride: 4 * w, Rect: image.Rect(0, 0, w, h)}
	b := &imageWriter{ctx: ctx}
	e := png.Encoder{CompressionLevel: png.BestSpeed}
	if err := e.Encode(b, im); err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return b.buf.Bytes(), nil
}
