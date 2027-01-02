package desk

var MotionRates = [...]int{125, 250, 500, 1000}

const DefaultMotionRate = 1000

func MotionRate(preferred int, fast bool) int {
	if !fast {
		return 125
	}
	for _, hz := range MotionRates {
		if preferred == hz {
			return preferred
		}
	}
	return DefaultMotionRate
}

// Motion combines foreground mouse reports between wire updates. Unlike
// desktop positions, deltas still cover both directions at a screen edge.
type Motion struct {
	pending           Point
	last              Point
	absolute, virtual bool
}

// Add handles relative mice and normalized absolute devices. An absolute
// device's first report sets its baseline, never a jump across the seam.
func (m *Motion) Add(flags uint16, x, y int32, primary, desktop Bounds) {
	absolute, virtual := flags&1 != 0, flags&2 != 0
	dx, dy := int(x), int(y)
	if absolute {
		b := primary
		if virtual {
			b = desktop
		}
		if dx < 0 || dx > 65535 || dy < 0 || dy > 65535 || b.Right <= b.Left || b.Bottom <= b.Top {
			m.absolute = false
			return
		}
		p := Point{dx * (b.Right - b.Left - 1) / 65535, dy * (b.Bottom - b.Top - 1) / 65535}
		ready := m.absolute && virtual == m.virtual
		dx, dy = p.X-m.last.X, p.Y-m.last.Y
		m.last, m.absolute, m.virtual = p, true, virtual
		if !ready {
			return
		}
	} else {
		m.absolute = false
	}
	// Never let a malformed raw report queue seconds of stale motion.
	// The receiver's safe range is ±65535. Retain the whole displacement
	// within that range across as many smaller packets as needed.
	const limit = 65535 * 96
	m.pending.X = max(-limit, min(limit, m.pending.X+dx*96))
	m.pending.Y = max(-limit, min(limit, m.pending.Y+dy*96))
}

func (m *Motion) Ready(dpi int) bool {
	if dpi < 1 {
		dpi = 96
	}
	return m.pending.X >= dpi || m.pending.X <= -dpi || m.pending.Y >= dpi || m.pending.Y <= -dpi
}

func (m *Motion) Take(dpi int) Point {
	if dpi < 1 {
		dpi = 96
	}
	x := max(-2048, min(2048, m.pending.X/dpi))
	y := max(-2048, min(2048, m.pending.Y/dpi))
	m.pending.X -= x * dpi
	m.pending.Y -= y * dpi
	return Point{x, y}
}
