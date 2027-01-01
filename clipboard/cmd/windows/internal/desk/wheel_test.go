package desk

import "testing"

func TestWheelRatesAndPrecision(t *testing.T) {
	for _, tc := range []struct{ percent, want int }{{0, 240}, {-1, 240}, {50, 60}, {100, 120}, {150, 180}, {200, 240}, {300, 360}, {400, 480}, {600, 720}, {601, 240}} {
		var ticks, single WheelScale
		var sum Point
		for range 120 {
			p := ticks.Apply(-1, 0, tc.percent)
			q := ticks.Apply(0, 1, tc.percent)
			if p.Y != 0 || q.X != 0 {
				t.Fatal("axes mixed")
			}
			sum.X += p.X
			sum.Y += q.Y
		}
		if sum != (Point{-tc.want, tc.want}) || single.Apply(-120, 120, tc.percent) != sum {
			t.Fatalf("%d percent: %v", tc.percent, sum)
		}
	}
	var w WheelScale
	if w.Apply(1, -1, 50) != (Point{}) || w.Apply(-1, 1, 50) != (Point{}) || w.Apply(-2, 2, 50) != (Point{-1, 1}) {
		t.Fatal("partial tick reversal")
	}
}

func TestWheelMaxDeltaWithinProtocol(t *testing.T) {
	var w WheelScale
	rest := w.Apply(-32768, 32767, 600)
	var sum Point
	for rest != (Point{}) {
		part, left := WheelChunk(rest)
		if part == (Point{}) || part.X < -65535 || part.Y > 65535 {
			t.Fatal(part)
		}
		sum.X += part.X
		sum.Y += part.Y
		rest = left
	}
	if sum != (Point{-32768 * 6, 32767 * 6}) {
		t.Fatal(sum)
	}
}
