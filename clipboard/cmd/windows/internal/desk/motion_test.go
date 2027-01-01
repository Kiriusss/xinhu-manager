package desk

import "testing"

func TestRawMotionNoDesktopWarp(t *testing.T) {
	var m Motion
	var total Point
	// Even with the local pointer parked over one pixel, input counts
	// accumulate in both directions. DPI conversion retains fractions.
	for i := range 4800 {
		m.Add(0, 1, -1, Bounds{}, Bounds{})
		if i%17 == 0 || i == 4799 {
			p := m.Take(144)
			total.X += p.X
			total.Y += p.Y
		}
	}
	if total != (Point{3200, -3200}) || m.Take(144) != (Point{}) {
		t.Fatalf("relative displacement %v", total)
	}
	m.Add(0, 2147483647, -2147483648, Bounds{}, Bounds{})
	if p := m.Take(96); p != (Point{2048, -2048}) {
		t.Fatalf("unbounded report %v", p)
	}
}

func TestAbsoluteMotionRebase(t *testing.T) {
	var m Motion
	primary, desktop := Bounds{0, 0, 1001, 801}, Bounds{-1000, 0, 1001, 801}
	for _, tc := range []struct {
		flags uint16
		x, y  int32
		want  Point
	}{
		{1, 0, 65535, Point{}},
		{1, 65535, 0, Point{1000, -800}},
		{3, 65535, 65535, Point{}},
		{3, 0, 0, Point{-2000, -800}},
		{3, -1, 1, Point{}},
		{3, 300, 400, Point{}},
		{0, 5, -2, Point{5, -2}},
		{1, 65535, 0, Point{}},
	} {
		m.Add(tc.flags, tc.x, tc.y, primary, desktop)
		if got := m.Take(96); got != tc.want {
			t.Fatalf("report %+v got %v", tc, got)
		}
	}
}
