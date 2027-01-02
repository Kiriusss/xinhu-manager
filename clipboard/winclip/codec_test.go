package winclip

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"image"
	"image/color"
	"testing"
)

func windowsDIB(im image.Image) []byte {
	size := dibSize(im)
	if size == 0 {
		return nil
	}
	buf := make([]byte, size)
	writeDIB(im, func(offset int, block []byte) { copy(buf[offset:], block) })
	return buf
}

func TestUnicodeText(t *testing.T) {
	for _, s := range []string{"狐🦊・日本語\nвторая строка\n", "plain", "\r", string(bytes.Repeat([]byte{'\n'}, maxText))} {
		b, err := windowsText([]byte(s))
		if err != nil || len(b) > maxUTF16 || len(b)%2 != 0 || le.Uint16(b[len(b)-2:]) != 0 {
			t.Fatal("bad UTF16")
		}
		if r := wireText(b); string(r) != s {
			t.Fatal("text roundtrip")
		}
	}
	b, _ := windowsText([]byte("a\r\nb\nc"))
	if !bytes.Equal(b, []byte{'a', 0, 13, 0, 10, 0, 'b', 0, 13, 0, 10, 0, 'c', 0, 0, 0}) {
		t.Fatal("CRLF")
	}
	if string(wireText(append(b, 1, 2))) != "a\nb\nc" {
		t.Fatal("memory padding")
	}
	for _, bad := range [][]byte{nil, {1, 0, 2}, {255}, make([]byte, maxText+1)} {
		if _, err := windowsText(bad); err == nil {
			t.Fatal("accepted invalid text")
		}
	}
	long := bytes.Repeat([]byte{65, 0}, maxText+1)
	for _, bad := range [][]byte{{'x', 0}, {'x', 0, 0}, {1, 0xd8, 0, 0}, {1, 0xdc, 1, 0xd8, 0, 0}, append(long, 0, 0), make([]byte, maxUTF16+1)} {
		if wireText(bad) != nil {
			t.Fatal("accepted invalid UTF16")
		}
	}
}

func BenchmarkClipboardMixedText(b *testing.B) {
	line := []byte("Hello 心狐🦊\n")
	src := bytes.Repeat(line, maxText/len(line))
	b.ReportAllocs()
	b.ResetTimer()
	for n := 0; n < b.N; n++ {
		w, err := windowsText(src)
		if err != nil || !bytes.Equal(wireText(w), src) {
			b.Fatal("text round trip")
		}
	}
}

func TestDIBAndPNGCycle(t *testing.T) {
	for w := 1; w <= 5; w++ {
		img := image.NewNRGBA(image.Rect(0, 0, w, 3))
		for y := 0; y < 3; y++ {
			for x := 0; x < w; x++ {
				img.SetNRGBA(x, y, color.NRGBA{uint8(x * 40), uint8(y * 55), 125, 255})
			}
		}
		data := wirePNG(img)
		if len(data) == 0 {
			t.Fatal("encoding")
		}
		dib := windowsDIB(decodePNG(data))
		stride := (3*w + 3) &^ 3
		if len(dib) != 40+3*stride || !bytes.Equal(dib[40:43], []byte{125, 110, 0}) {
			t.Fatal("DIB layout")
		}
		round := decodeDIB(dib).(*image.NRGBA)
		if !bytes.Equal(round.Pix, img.Pix) {
			t.Fatal("DIB roundtrip")
		}
		for i := 0; i < len(dib); i++ {
			if decodeDIB(dib[:i]) != nil {
				t.Fatal("truncated DIB")
			}
		}
	}
}

func TestDIBLayouts(t *testing.T) {
	for _, hdr := range []int{40, 52, 56, 108, 124} {
		for _, bits := range []uint32{0, 3} {
			offset := hdr
			if hdr == 40 && bits == 3 {
				offset += 12
			}
			b := make([]byte, offset+8)
			le.PutUint32(b, uint32(hdr))
			le.PutUint32(b[4:], 1)
			le.PutUint32(b[8:], 0xfffffffe) // height -2, top down
			le.PutUint16(b[12:], 1)
			le.PutUint16(b[14:], 32)
			le.PutUint32(b[16:], bits)
			alpha := uint8(255)
			if bits == 3 {
				le.PutUint32(b[40:], 0xff0000)
				le.PutUint32(b[44:], 0xff00)
				le.PutUint32(b[48:], 0xff)
				if hdr >= 56 {
					le.PutUint32(b[52:], 0xff000000)
					alpha = 100
				}
			}
			copy(b[offset:], []byte{1, 2, 3, 100, 7, 8, 9, 255})
			img := decodeDIB(b)
			if img == nil || img.At(0, 0) != (color.NRGBA{3, 2, 1, alpha}) || img.At(0, 1) != (color.NRGBA{9, 8, 7, 255}) {
				t.Fatal("wrong pixel layout", hdr, bits)
			}
			if bits == 3 {
				b[40] = 255
				if decodeDIB(b) != nil {
					t.Fatal("wrong masks accepted")
				}
			}
		}
	}
	bg := image.NewNRGBA(image.Rect(0, 0, 1, 1))
	bg.SetNRGBA(0, 0, color.NRGBA{170, 50, 120, 0})
	if b := windowsDIB(bg); !bytes.Equal(b[40:43], []byte{255, 255, 255}) {
		t.Fatal("transparency fallback")
	}
}

func TestInvalidImages(t *testing.T) {
	if !validSize(4096, 4096) || !validSize(maxSide, 1) || validSize(0, 1) || validSize(1, 0) ||
		validSize(4097, 4096) || validSize(1, maxSide+1) || validSize(maxSide+1, 1) {
		t.Fatal("image bounds")
	}
	img := image.NewRGBA(image.Rect(0, 0, 2, 2))
	for _, field := range []struct {
		index int
		value uint32
	}{
		{0, 42}, {0, 124}, {4, 0}, {4, 0xffffffff}, {8, 0x80000000}, {8, 0}, {4, 16385}, {12, 0}, {14, 16}, {16, 1}, {16, 3}, {32, 1},
	} {
		b := windowsDIB(img)
		le.PutUint32(b[field.index:], field.value)
		if decodeDIB(b) != nil {
			t.Fatal("accepted invalid DIB", field)
		}
	}
	b := wirePNG(img)
	if decodePNG(b[:len(b)-2]) != nil || decodePNG(append(b, make([]byte, maxPNG)...)) != nil {
		t.Fatal("accepted malformed PNG")
	}
	binary.BigEndian.PutUint32(b[16:], maxSide+1)
	binary.BigEndian.PutUint32(b[29:], crc32.ChecksumIEEE(b[12:29]))
	if decodePNG(b) != nil {
		t.Fatal("accepted invalid PNG dimensions")
	}
	var out pngBuffer
	if _, err := out.Write(make([]byte, maxPNG+1)); err == nil {
		t.Fatal("allowed oversized PNG write")
	}
}
