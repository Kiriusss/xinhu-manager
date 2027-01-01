package desk

import (
	"math"
	"testing"
	"time"
)

func TestAllEdgesAndBack(t *testing.T) {
	b := Bounds{-1920, -1080, 0, 0}
	for _, test := range []struct {
		s          Side
		seam, back Point
	}{
		{Left, Point{-1920, -400}, Point{-1896, -400}},
		{Right, Point{-1, -400}, Point{-25, -400}},
		{Top, Point{-900, -1080}, Point{-900, -1056}},
		{Bottom, Point{-900, -1}, Point{-900, -25}},
	} {
		n, ok := test.s.Seam(b, nil, test.seam)
		if !ok || test.s.Restore(b, n) != test.back {
			t.Fatalf("%s: bad roundtrip %v", test.s, n)
		}
		for _, p := range []Point{{-1920, -1080}, {-1, -1}, b.Center(), test.back, {0, 0}} {
			if _, ok := test.s.Seam(b, nil, p); ok {
				t.Fatal("accidental crossing", p)
			}
		}
		for _, n := range []float64{-1, 2, math.NaN(), math.Inf(1)} {
			if test.s.Restore(b, n) != b.Center() {
				t.Fatal("invalid peer coordinate")
			}
		}
	}
}
func TestNoCrossingPhysicalWindowsDisplay(t *testing.T) {
	b := Bounds{0, 0, 2560, 1440}
	all := []Bounds{b, {2560, 0, 4480, 1080}, {0, -1200, 1920, 0}}
	if _, ok := Right.Seam(b, all, Point{2559, 900}); ok {
		t.Fatal("blocked existing seam")
	}
	if _, ok := Right.Seam(b, all, Point{2559, 1200}); !ok {
		t.Fatal("missed exposed seam")
	}
	if _, ok := Top.Seam(b, all, Point{900, 0}); ok {
		t.Fatal("blocked upper display")
	}
}
func TestEdgeDwellAndReturn(t *testing.T) {
	var g Gate
	now := time.Now()
	step := func(ms int, edge, safe bool) bool {
		return g.Cross(now.Add(time.Duration(ms)*time.Millisecond), edge, safe)
	}
	for i := 0; i < 1000; i++ {
		now = now.Add(5 * time.Second)
		if step(0, false, true) || step(20, true, true) || step(160, true, false) || step(220, true, true) || step(260, true, true) || !step(430, true, true) || step(1500, true, true) || step(2200, true, true) {
			t.Fatal("unsafe transition", i)
		}
	}
}
func TestInputLease(t *testing.T) {
	var l Lease
	now := time.Now()
	for range 1000 {
		id := l.Open(now)
		if l.Active(now) || !l.Live(now) || l.Confirm(id-1, now, true) || l.Confirm(id, now, false) || !l.Confirm(id, now, true) || l.Confirm(id, now, true) {
			t.Fatal("accepted stale link or repeated entry")
		}
		if !l.Active(now) || l.Hold(now) || !l.Hold(now.Add(120*time.Millisecond)) {
			t.Fatal("heartbeat")
		}
		now = now.Add(240 * time.Millisecond)
		if !l.Confirm(id, now, false) {
			t.Fatal("missing valid heartbeat")
		}
		now = now.Add(LeaseTimeout)
		if l.Live(now) || l.Active(now) || l.Confirm(id, now, false) {
			t.Fatal("expired lease resurrected")
		}
		l.Close()
		if l.Live(now) {
			t.Fatal("lease retained")
		}
	}
}
func TestModifierSides(t *testing.T) {
	for _, test := range []struct {
		vk, info uintptr
		key      int
	}{
		{0x11, 0, 0xa2}, {0x11, 1 << 24, 0xa3}, {0x10, 0x36 << 16, 0xa1}, {0x10, 0x2a << 16, 0xa0},
		{0x12, 0, 0xa4}, {0x12, 1 << 24, 0xa5}, {'C', 0, 'C'}, {0x1b, 0, 0x1b}, {0x73, 1 << 29, 0x73}, {0x5b, 0, 0x5b}, {0x5c, 0, 0x5c}, {0xff, 0, 0},
	} {
		if VirtualKey(test.vk, test.info) != test.key {
			t.Fatalf("bad VK %x", test.vk)
		}
	}
}

func TestCrossingWheelTarget(t *testing.T) {
	for _, b := range []Bounds{{0, 0, 3840, 2160}, {-1920, -1080, 0, 0}, {-64, 0, 0, 64}, {1920, -20, 4481, 1421}} {
		for _, side := range []Side{Left, Right, Top, Bottom} {
			anchor := side.Anchor(b, 0.5)
			for _, size := range []int{8, 12, 16, 24} {
				marker := b.Marker(anchor, size)
				if !marker.Contains(marker.Center()) || !marker.Contains(anchor) ||
					!b.Contains(Point{marker.Left, marker.Top}) || !b.Contains(Point{marker.Right - 1, marker.Bottom - 1}) {
					t.Fatalf("%v %s size %d, cursor off target %v %v", b, side, size, anchor, marker)
				}
				if _, ok := side.Seam(b, nil, anchor); !ok {
					t.Fatal("anchor off seam", anchor)
				}
				for _, p := range []Point{{b.Left, b.Top}, {b.Right - 1, b.Bottom - 1}} {
					if !b.Marker(p, size).Contains(p) {
						t.Fatal("activation point outside marker", p)
					}
				}
			}
		}
	}
}

func TestWheelSignedAndPartialTicks(t *testing.T) {
	for _, delta := range []int{-32768, -240, -120, -1, 1, 8, 120, 240, 32767} {
		wp := uintptr(uint16(delta))<<16 | 0x19
		x, y, ok := Wheel(0x20a, wp)
		if !ok || x != 0 || y != delta {
			t.Fatalf("vertical %d, got %d %d", delta, x, y)
		}
		x, y, ok = Wheel(0x20e, wp)
		if !ok || x != delta || y != 0 {
			t.Fatalf("horizontal %d, got %d %d", delta, x, y)
		}
		if _, _, ok := Wheel(0x20b, wp); ok {
			t.Fatal("X button interpreted as wheel")
		}
	}
}

func TestAltPasteGate(t *testing.T) {
	var pressed [256]bool
	if CommandOnly(&pressed) {
		t.Fatal("no shortcut")
	}
	for _, alt := range []int{0xa4, 0xa5} {
		pressed[alt] = true
		if !CommandOnly(&pressed) {
			t.Fatalf("Alt %#x failed", alt)
		}
		for _, other := range []int{0xa0, 0xa1, 0xa2, 0xa3, 0x5b, 0x5c} {
			pressed[other] = true
			if CommandOnly(&pressed) {
				t.Fatalf("Alt + %#x wrongly delayed", other)
			}
			pressed[other] = false
		}
		pressed[alt] = false
	}
	for _, other := range []int{0xa2, 0xa3, 0x5b, 0x5c} {
		pressed[other] = true
		if CommandOnly(&pressed) {
			t.Fatalf("modifier %#x treated as command", other)
		}
		pressed[other] = false
	}
}

func TestEdgeBandAndFastReentry(t *testing.T) {
	b := Bounds{0, 0, 3840, 2160}
	for _, side := range []Side{Left, Right, Top, Bottom} {
		for i := 0; i < 5; i++ {
			p := side.Anchor(b, .5)
			adj := b
			switch side {
			case Left:
				p.X += i
				adj.Left -= 3840
				adj.Right -= 3840
			case Right:
				p.X -= i
				adj.Left += 3840
				adj.Right += 3840
			case Top:
				p.Y += i
				adj.Top -= 2160
				adj.Bottom -= 2160
			case Bottom:
				p.Y -= i
				adj.Top += 2160
				adj.Bottom += 2160
			}
			if _, ok := side.Seam(b, []Bounds{b}, p); ok != (i < 3) {
				t.Fatalf("edge %s distance %d", side, i)
			}
			if _, ok := side.Seam(b, []Bounds{b, adj}, p); ok {
				t.Fatal("internal seam captured")
			}
		}
	}
	var g Gate
	now := time.Now()
	for i := 0; i < 1000; i++ {
		g.Reset(now)
		g.AfterWarp(now, Right, b, nil, Point{3819, 1100})
		at := func(ms int) bool { return g.Cross(now.Add(time.Duration(ms)*time.Millisecond), true, true) }
		if at(5) || at(175) || at(180) || at(229) || !at(230) || at(5000) {
			t.Fatalf("fast return misfired %d", i)
		}
		now = now.Add(6 * time.Second)
	}
	g = Gate{}
	test := func(ms int, safe bool) bool {
		return g.CrossWithDwell(now.Add(time.Duration(ms)*time.Millisecond), true, safe, 220*time.Millisecond)
	}
	if test(0, true) || test(180, false) || test(190, true) || test(409, true) || !test(410, true) {
		t.Fatal("full-screen activation")
	}
}

func TestNoBounceAfterUnconfirmedWarp(t *testing.T) {
	now := time.Now()
	b := Bounds{0, 0, 3840, 2160}
	for _, p := range []Point{{3840, 200}, {3839, 200}, {3837, 200}, {-1, 500}} {
		var g Gate
		g.Reset(now)
		g.AfterWarp(now, Right, b, nil, p)
		if g.Cross(now.Add(time.Second), true, true) || g.Cross(now.Add(2*time.Second), true, true) {
			t.Fatal("stale edge repeated", p)
		}
		g.Cross(now.Add(3*time.Second), false, true)
		if g.Cross(now.Add(4*time.Second), true, true) || !g.Cross(now.Add(4050*time.Millisecond), true, true) {
			t.Fatal("fresh approach blocked", p)
		}
	}
}

func TestFailedEdgeOfferBoundedRetries(t *testing.T) {
	now := time.Now()
	var g Gate
	var offers []int
	// Stay at the exact same edge for a minute. Each failed Windows
	// activation has spent 1.2 seconds waiting for focus.
	for ms := 0; ms <= 60000; ms++ {
		g.EdgeMotion(Point{3839, 1080})
		if g.Cross(now.Add(time.Duration(ms)*time.Millisecond), true, true) {
			offers = append(offers, ms)
			ms += 1200
			g.Failed(now.Add(time.Duration(ms) * time.Millisecond))
		}
	}
	if len(offers) != 3 || offers[0] != 50 || offers[1] != 1460 || offers[2] != 3060 {
		t.Fatalf("offer times with repeated focus failure: %v", offers)
	}
	// Leaving the band remains a separate way to retry.
	g.Cross(now.Add(61*time.Second), false, true)
	if g.Cross(now.Add(62*time.Second), true, true) || !g.Cross(now.Add(62050*time.Millisecond), true, true) {
		t.Fatal("new approach blocked")
	}
}

func TestFailedEdgeOfferRecovery(t *testing.T) {
	now := time.Now()
	var g Gate
	at := func(ms int) time.Time { return now.Add(time.Duration(ms) * time.Millisecond) }
	step := func(ms int, safe bool) bool { return g.Cross(at(ms), true, safe) }
	if step(0, true) || !step(50, true) {
		t.Fatal("first offer did not start")
	}
	g.Failed(at(1250))
	if step(1409, true) || step(1410, true) || step(1450, false) || step(1451, true) || step(1500, true) || !step(1501, true) {
		t.Fatal("retry needs backoff and a fresh safe dwell")
	}
	// The retry worked. A real return clears the retry budget and
	// preserves the anti-bounce latch until actual reentry.
	g.Reset(at(1540))
	for i := 0; i < 500; i++ {
		g.EdgeMotion(Point{3839, 1080 + i})
		if step(1540+i*16, true) {
			t.Fatal("actual return rearmed by sliding along seam")
		}
	}
}

func TestFailedEdgeOfferMotionRearmsAfterJitter(t *testing.T) {
	now := time.Now()
	for _, direction := range []Point{{0, 1}, {0, -1}, {1, 0}, {-1, 0}} {
		var g Gate
		step := func(ms, offset int) bool {
			g.EdgeMotion(Point{-1000 + direction.X*offset, -800 + direction.Y*offset})
			return g.Cross(now.Add(time.Duration(ms)*time.Millisecond), true, true)
		}
		for _, ms := range []int{0, 1000, 2000} {
			if step(ms, 0) || !step(ms+50, 0) {
				t.Fatalf("missed attempt at %d", ms)
			}
			g.Failed(now.Add(time.Duration(ms+60) * time.Millisecond))
		}
		for i := 0; i < 200; i++ {
			if step(2100+i*16, i%5) {
				t.Fatal("jitter exhausted the latch")
			}
		}
		if step(5400, 5) || step(5449, 5) || !step(5450, 5) {
			t.Fatal("motion along seam failed to rearm", direction)
		}
		g.Failed(now.Add(5500 * time.Millisecond))
		if step(5660, 5) || !step(5710, 5) {
			t.Fatal("new motion did not renew retry budget")
		}
	}
}

func TestOfferAllowsOnlySmallInwardJitter(t *testing.T) {
	b := Bounds{-1920, -1080, 0, 0}
	for _, s := range []Side{Right, Left, Top, Bottom} {
		p := s.Anchor(b, 0.5)
		for d := 0; d <= 9; d++ {
			q := p
			neighbor := b
			switch s {
			case Right:
				q.X -= d
				neighbor.Left = 0
				neighbor.Right = 1920
			case Left:
				q.X += d
				neighbor.Left = -3840
				neighbor.Right = -1920
			case Top:
				q.Y += d
				neighbor.Top = -2160
				neighbor.Bottom = -1080
			case Bottom:
				q.Y -= d
				neighbor.Top = 0
				neighbor.Bottom = 1080
			}
			_, start := s.Seam(b, nil, q)
			_, keep := s.StillAtSeam(b, nil, q)
			_, internal := s.StillAtSeam(b, []Bounds{b, neighbor}, q)
			if start != (d < 3) || keep != (d < 8) || internal {
				t.Fatalf("%s distance %d", s, d)
			}
		}
		if _, ok := s.StillAtSeam(b, nil, Point{b.Left, b.Top}); ok {
			t.Fatal("corner")
		}
	}
}
