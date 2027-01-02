package winmedia

import (
	"bytes"
	"context"
	"image"
	"image/png"
	"testing"
)

func TestMediaArtworkBounds(t *testing.T) {
	if decodeCover([]byte("invalid")) != nil {
		t.Fatal("malformed artwork")
	}
	for _, width := range []int{16, 2049} {
		var b bytes.Buffer
		if err := png.Encode(&b, image.NewRGBA(image.Rect(0, 0, width, 12))); err != nil {
			t.Fatal(err)
		}
		if (decodeCover(b.Bytes()) != nil) != (width == 16) {
			t.Fatal("artwork dimensions")
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if NowPlaying(ctx, true) != (Track{}) {
		t.Fatal("cancelled metadata read")
	}
}
