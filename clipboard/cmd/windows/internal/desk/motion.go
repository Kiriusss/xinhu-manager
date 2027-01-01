package desk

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
	m.pending.X += dx * 96
	m.pending.Y += dy * 96
}

func (m *Motion) Take(dpi int) Point {
	if dpi < 1 {
		dpi = 96
	}
	x, y := m.pending.X/dpi, m.pending.Y/dpi
	m.pending = Point{m.pending.X % dpi, m.pending.Y % dpi}
	return Point{max(-2048, min(2048, x)), max(-2048, min(2048, y))}
}
