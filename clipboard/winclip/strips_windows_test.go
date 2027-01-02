package winclip

import (
	"bytes"
	"image"
	"testing"
	"unsafe"
)

// Exercise the real movable HGLOBAL used for the fallback, without opening
// or changing the desktop clipboard. The width leaves padding in every row.
func TestNativeDIBStrips(t *testing.T) {
	im := image.NewRGBA(image.Rect(0, 0, 1025, 155))
	for y := 0; y < im.Bounds().Dy(); y++ {
		i := y * im.Stride
		im.Pix[i], im.Pix[i+1], im.Pix[i+2], im.Pix[i+3] = byte(y), 99, 53, 255
	}
	h := allocateDIB(im)
	if h == 0 {
		t.Fatal("DIB allocation")
	}
	defer globalFree.Call(h)
	p, _, _ := globalLock.Call(h)
	if p == 0 {
		t.Fatal("DIB lock")
	}
	defer globalUnlock.Call(h)
	buf := make([]byte, dibSize(im))
	moveMemory.Call(uintptr(unsafe.Pointer(&buf[0])), p, uintptr(len(buf)))
	for y := 0; y < 155; y++ {
		row := buf[40+(154-y)*3076:][:3076]
		if !bytes.Equal(row[:3], []byte{53, 99, byte(y)}) || row[3075] != 0 {
			t.Fatalf("misplaced DIB row %d", y)
		}
	}
}

func BenchmarkClipboardDIB4K(b *testing.B) {
	im := image.NewRGBA(image.Rect(0, 0, 3840, 2160))
	b.ReportAllocs()
	b.ResetTimer()
	for n := 0; n < b.N; n++ {
		h := allocateDIB(im)
		if h == 0 {
			b.Fatal("DIB allocation")
		}
		globalFree.Call(h)
	}
}
