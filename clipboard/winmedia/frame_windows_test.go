package winmedia

import (
	"bytes"
	"context"
	"image/png"
	"runtime"
	"testing"
	"unsafe"
)

// Capture an offscreen surface, never the user's desktop.
func TestCaptureDIBSection(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	dc, _, _ := gdi.NewProc("CreateCompatibleDC").Call(0)
	if dc == 0 {
		t.Fatal("memory DC")
	}
	defer gdi.NewProc("DeleteDC").Call(dc)
	header := [11]uint32{40, 3, ^uint32(1), 1 | 32<<16}
	var bits *byte
	bm, _, _ := gdi.NewProc("CreateDIBSection").Call(dc, uintptr(unsafe.Pointer(&header[0])), 0, uintptr(unsafe.Pointer(&bits)), 0, 0)
	if bm == 0 || bits == nil {
		t.Fatal("source DIB")
	}
	defer gdi.NewProc("DeleteObject").Call(bm)
	old, _, _ := gdi.NewProc("SelectObject").Call(dc, bm)
	defer gdi.NewProc("SelectObject").Call(dc, old)
	raw := unsafe.Slice(bits, 24)
	raw[2], raw[12] = 0xff, 0xff
	frame, err := captureFrame(context.Background(), dc, 3, 2)
	if err != nil {
		t.Fatal(err)
	}
	defer gdi.NewProc("DeleteObject").Call(frame.bitmap)
	data, err := encodeScreen(context.Background(), 3, 2, frame.pixels)
	if err != nil {
		t.Fatal(err)
	}
	im, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		t.Fatal(err)
	}
	r, _, _, a := im.At(0, 0).RGBA()
	_, _, b, _ := im.At(0, 1).RGBA()
	if r != 65535 || b != 65535 || a != 65535 {
		t.Fatal("DIB color, orientation or alpha")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := captureFrame(ctx, dc, 3, 2); err != context.Canceled {
		t.Fatal("cancelled capture")
	}
}
