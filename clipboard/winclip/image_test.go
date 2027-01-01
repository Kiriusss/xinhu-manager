package winclip

import (
	"bytes"
	"image"
	"image/color"
	"math/rand"
	"testing"
)

func TestImageFallback(t *testing.T) {
	// The preferred PNG is transparent. The native 24-bit DIB is opaque.
	im := image.NewNRGBA(image.Rect(0, 0, 1, 1))
	im.SetNRGBA(0, 0, color.NRGBA{22, 45, 87, 130})
	png := wirePNG(im)
	dib := windowsDIB(im)
	dibPNG := wirePNG(decodeDIB(dib))
	v5 := make([]byte, 124)
	copy(v5, dib[:40])
	le.PutUint32(v5, 124)
	le.PutUint32(v5[112:], 128) // V5 with unsupported profile
	v5 = append(v5, dib[40:]...)

	type candidate struct {
		dib bool
		b   []byte
		err error
	}
	preferred := candidate{b: append(bytes.Clone(png), 0, 0)}
	fallback := candidate{dib: true, b: dib}
	invalid := candidate{b: []byte("bad PNG")}
	busy := candidate{err: ErrBusy}
	for _, tc := range []struct {
		name   string
		inputs []candidate
		want   []byte
		err    error
		reads  int
	}{
		{"prefer padded PNG", []candidate{preferred, fallback}, png, nil, 1},
		{"bad PNG then MIME PNG", []candidate{invalid, preferred, fallback}, png, nil, 2},
		{"bad PNG and DIBV5 then DIB", []candidate{invalid, {dib: true, b: v5}, fallback}, dibPNG, nil, 3},
		{"oversized handle then DIB", []candidate{{err: errInvalid}, fallback}, dibPNG, nil, 2},
		{"unavailable PNG then DIB", []candidate{busy, fallback}, dibPNG, nil, 2},
		{"malformed only", []candidate{invalid, {dib: true, b: v5}}, nil, ErrImage, 2},
		{"oversized only", []candidate{{err: errInvalid}}, nil, ErrImage, 1},
		{"delayed owner", []candidate{busy, invalid}, nil, ErrBusy, 2},
		{"stale item", []candidate{{err: ErrChanged}, fallback}, nil, ErrChanged, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var formats []imageFormat
			for i, c := range tc.inputs {
				formats = append(formats, imageFormat{id: uintptr(i), dib: c.dib})
			}
			reads := 0
			got, err := readImage(formats, func(f imageFormat) ([]byte, error) {
				reads++
				c := tc.inputs[f.id]
				return c.b, c.err
			}, func() bool { return true })
			if err != tc.err || reads != tc.reads || !bytes.Equal(got, tc.want) {
				t.Fatalf("got %d bytes after %d reads, %v", len(got), reads, err)
			}
		})
	}
}

func TestImageChangedDuringRead(t *testing.T) {
	unchanged := true
	reads := 0
	got, err := readImage([]imageFormat{{id: 1}, {id: 2, dib: true}}, func(f imageFormat) ([]byte, error) {
		reads++
		unchanged = false
		return []byte("bad PNG"), nil
	}, func() bool { return unchanged })
	if err != ErrChanged || got != nil || reads != 1 {
		t.Fatalf("stale snapshot used or another format requested: %d reads, %v", reads, err)
	}
}

func TestPNGOverLegacyLimit(t *testing.T) {
	if maxPNG != 48<<20 {
		t.Fatal("wrong wire size limit")
	}
	if testing.Short() {
		t.Skip("large PNG roundtrip")
	}
	// A 5K image with incompressible pixels can exceed 40 MiB.
	im := image.NewNRGBA(image.Rect(0, 0, 5120, 2880))
	rng := rand.New(rand.NewSource(42))
	for i := 0; i < len(im.Pix); i += 4 {
		le.PutUint32(im.Pix[i:], rng.Uint32()|0xff000000)
	}
	b := wirePNG(im)
	if len(b) <= 40<<20 || cap(b) > maxPNG {
		t.Fatalf("unexpected encoded length/capacity: %d/%d", len(b), cap(b))
	}
	dib := windowsDIB(decodePNG(b))
	if len(dib) != 40+3*5120*2880 {
		t.Fatal("could not convert large PNG to a 24-bit DIB")
	}
	for _, p := range []image.Point{{0, 0}, {5119, 2879}, {123, 456}} {
		got := dib[40+3*((2879-p.Y)*5120+p.X):]
		want := im.NRGBAAt(p.X, p.Y)
		if !bytes.Equal(got[:3], []byte{want.B, want.G, want.R}) {
			t.Fatalf("incorrect 5K DIB pixel at %v", p)
		}
	}
	t.Logf("encoded %d-byte PNG and %d-byte DIB", len(b), len(dib))
}

func TestDIBAlphaRows(t *testing.T) {
	// Non-zero origins and different alphas exercise the row scratch buffer.
	im := image.NewNRGBA(image.Rect(7, 9, 8, 12))
	im.SetNRGBA(7, 9, color.NRGBA{200, 180, 160, 0})
	im.SetNRGBA(7, 10, color.NRGBA{255, 0, 0, 128})
	im.SetNRGBA(7, 11, color.NRGBA{12, 34, 56, 255})
	if dib := windowsDIB(im); !bytes.Equal(dib[40:],
		[]byte{56, 34, 12, 0, 127, 127, 255, 0, 255, 255, 255, 0}) {
		t.Fatal("incorrect alpha fallback or row order")
	}
}
