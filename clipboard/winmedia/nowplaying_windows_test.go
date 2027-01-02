package winmedia

import (
	"bytes"
	"context"
	"image"
	"image/png"
	"testing"
	"time"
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

func TestTimelineElapsed(t *testing.T) {
	now := time.Now()
	for _, test := range []struct {
		rate        float64
		since, want time.Duration
	}{
		{0, 3 * time.Second, 10 * time.Second}, {1, 3 * time.Second, 13 * time.Second}, {1.5, 2 * time.Second, 13 * time.Second},
		{1, 2 * time.Hour, 30 * time.Second}, {1, -time.Second, 10 * time.Second},
	} {
		p := Timeline{Position: 10 * time.Second, Duration: 30 * time.Second, Updated: now.Add(-test.since), Rate: test.rate}
		if got := p.Elapsed(now); got != test.want {
			t.Fatalf("elapsed=%v want %v", got, test.want)
		}
	}
	if got := (Timeline{Rate: 1, Updated: now.Add(-time.Minute)}).Elapsed(now); got != 0 {
		t.Fatal("invented missing progress")
	}
}
