// Package desk contains the local geometry and lease rules for the visible
// Windows control window. No OS access, clipboard bytes or key logs here.
package desk

import (
	"math"
	"time"
)

type Point struct{ X, Y int }
type Bounds struct{ Left, Top, Right, Bottom int } // half-open coordinates

func (b Bounds) Contains(p Point) bool {
	return p.X >= b.Left && p.X < b.Right && p.Y >= b.Top && p.Y < b.Bottom
}
func (b Bounds) Center() Point {
	return Point{(b.Left + b.Right) / 2, (b.Top + b.Bottom) / 2}
}

type Side string

const (
	Left   Side = "left"
	Right  Side = "right"
	Top    Side = "top"
	Bottom Side = "bottom"
)

func (s Side) Valid() bool { return s == Left || s == Right || s == Top || s == Bottom }

// Seam only accepts an exposed edge, leaving all four corners available to
// Windows. Never override the boundary between the user's physical displays.
func (s Side) Seam(b Bounds, all []Bounds, p Point) (float64, bool) {
	return s.seam(b, all, p, 3)
}

// While waiting for foreground activation, tolerate slight inward motion
// within the marker. This wider band can never initiate a new crossing.
func (s Side) StillAtSeam(b Bounds, all []Bounds, p Point) (float64, bool) {
	return s.seam(b, all, p, 8)
}

func (s Side) seam(b Bounds, all []Bounds, p Point, width int) (float64, bool) {
	if !b.Contains(p) {
		return 0, false
	}
	q := p
	offset, span := p.Y-b.Top, b.Bottom-b.Top
	if s == Top || s == Bottom {
		offset, span = p.X-b.Left, b.Right-b.Left
	}
	if offset < 16 || offset >= span-16 {
		return 0, false
	}
	switch s {
	case Left:
		if p.X >= b.Left+width {
			return 0, false
		}
		q.X = b.Left - 1
	case Right:
		if p.X < b.Right-width {
			return 0, false
		}
		q.X = b.Right
	case Top:
		if p.Y >= b.Top+width {
			return 0, false
		}
		q.Y = b.Top - 1
	case Bottom:
		if p.Y < b.Bottom-width {
			return 0, false
		}
		q.Y = b.Bottom
	default:
		return 0, false
	}
	for _, other := range all {
		if other.Contains(q) {
			return 0, false
		}
	}
	return float64(offset) / float64(span-1), true
}

func (s Side) Restore(b Bounds, pos float64) Point {
	if !s.Valid() || math.IsNaN(pos) || pos < 0 || pos > 1 {
		return b.Center()
	}
	x := b.Left + int(math.Round(pos*float64(b.Right-b.Left-1)))
	y := b.Top + int(math.Round(pos*float64(b.Bottom-b.Top-1)))
	switch s {
	case Left:
		x = min(b.Left+24, b.Right-1)
	case Right:
		x = max(b.Left, b.Right-25)
	case Top:
		y = min(b.Top+24, b.Bottom-1)
	case Bottom:
		y = max(b.Top, b.Bottom-25)
	}
	return Point{x, y}
}

// Latch after a crossing. A cursor parked against the seam cannot keep
// stealing focus, even after the return cooldown has elapsed.
type Gate struct {
	touching, cooldown time.Time
	latched            bool
	failures           uint8
	anchor             Point
	anchored           bool
}

func (g *Gate) Cross(now time.Time, atEdge, safe bool) bool {
	return g.CrossWithDwell(now, atEdge, safe, 50*time.Millisecond)
}

// The shell, borderless video players and some maximized apps can all be
// full-screen. Use a deliberate longer dwell with a visible, free cursor.
func (g *Gate) CrossWithDwell(now time.Time, atEdge, safe bool, dwell time.Duration) bool {
	if !atEdge {
		// A new approach gets its own retry budget. A genuine return still
		// needs its cooldown even after a brief trip off the seam.
		if g.failures > 0 {
			*g = Gate{}
		} else {
			*g = Gate{cooldown: g.cooldown}
		}
		return false
	}
	if !safe || now.Before(g.cooldown) || g.latched {
		g.touching = time.Time{}
		return false
	}
	if g.touching.IsZero() {
		g.touching = now
		return false
	}
	if now.Sub(g.touching) < dwell {
		return false
	}
	// Suspend triggering while the offer is in flight. A failed offer
	// must preserve this approach's retry count until the next outcome.
	g.touching = time.Time{}
	g.latched = true
	g.cooldown = now.Add(500 * time.Millisecond)
	return true
}

// Failed is only for edge offers which never became active. Retry twice
// after a short backoff and a fresh safe dwell, then require movement.
func (g *Gate) Failed(now time.Time) {
	switch g.failures {
	case 0:
		*g = Gate{failures: 1, cooldown: now.Add(160 * time.Millisecond)}
	case 1:
		*g = Gate{failures: 2, cooldown: now.Add(350 * time.Millisecond)}
	default:
		g.WaitForMotion(now)
	}
}

// The active window changed during an offer. Do not reclaim focus until
// the user makes a fresh approach or slides along the seam.
func (g *Gate) WaitForMotion(now time.Time) {
	*g = Gate{failures: 3, latched: true, cooldown: now.Add(350 * time.Millisecond)}
}

// EdgeMotion receives only valid seam samples, before Cross. The seam is
// three pixels wide, so five pixels on either axis implies motion along
// the edge. Measure displacement from a fixed point to reject jitter.
func (g *Gate) EdgeMotion(p Point) {
	if g.failures < 3 {
		return
	}
	if !g.anchored {
		g.anchor, g.anchored = p, true
		return
	}
	dx, dy := p.X-g.anchor.X, p.Y-g.anchor.Y
	if dx >= 5 || dx <= -5 || dy >= 5 || dy <= -5 {
		*g = Gate{cooldown: g.cooldown}
	}
}

// Reset latches a completed or explicitly cancelled visit. Motion along
// the edge may never override that latch.
func (g *Gate) Reset(now time.Time) {
	*g = Gate{latched: true, cooldown: now.Add(500 * time.Millisecond)}
}

// Called only after a successful return warp inside the monitor. The
// cursor has already left the seam even if it reaches the edge again before
// the first timer tick. An unconfirmed return must stay latched.
func (g *Gate) AfterWarp(now time.Time, side Side, b Bounds, screens []Bounds, actual Point) {
	// Motion can arrive between SetCursorPos and GetCursorPos. The observed
	// point may differ from the target while still proving the cursor is in.
	if !b.Contains(actual) {
		return
	}
	if _, atEdge := side.Seam(b, screens, actual); !atEdge {
		*g = Gate{cooldown: now.Add(180 * time.Millisecond)}
	}
}

type Lease struct {
	id         uint64
	last, held time.Time
	accepted   bool
}

const LeaseTimeout = 500 * time.Millisecond

func (l *Lease) Open(now time.Time) uint64 {
	l.id++
	l.last, l.held, l.accepted = now, now, false
	return l.id
}
func (l Lease) ID() uint64                { return l.id }
func (l Lease) Live(now time.Time) bool   { return !l.last.IsZero() && now.Sub(l.last) < LeaseTimeout }
func (l Lease) Active(now time.Time) bool { return l.accepted && l.Live(now) }
func (l *Lease) Close()                   { l.last = time.Time{}; l.accepted = false }
func (l *Lease) Confirm(id uint64, now time.Time, accept bool) bool {
	if l.id != id || !l.Live(now) || accept == l.accepted {
		return false
	}
	l.accepted = true
	l.last = now
	return true
}
func (l *Lease) Hold(now time.Time) bool {
	if !l.Active(now) || now.Sub(l.held) < 120*time.Millisecond {
		return false
	}
	l.held = now
	return true
}

// Sided modifier codes are in the scan and extended flags of WM_KEY*.
// Alt and Win keep their sides so the Mac can distinguish ⌘ and ⌥.
// Esc stays local. Windows-reserved shortcuts remain with the OS.
func VirtualKey(vk, lParam uintptr) int {
	right := lParam&(1<<24) != 0
	switch vk {
	case 0x10:
		if lParam>>16&0xff == 0x36 {
			return 0xa1
		}
		return 0xa0
	case 0x11:
		if right {
			return 0xa3
		}
		return 0xa2
	case 0x12:
		if right {
			return 0xa5
		}
		return 0xa4
	case 0x1b, 0xe5, 0xe7:
		return 0
	}
	if vk < 8 || vk > 0xfe {
		return 0
	}
	return int(vk)
}

// Marker clamps the whole focus window inside its chosen monitor.
func (b Bounds) Marker(p Point, size int) Bounds {
	x := max(b.Left, min(b.Right-size, p.X-size/2))
	y := max(b.Top, min(b.Bottom-size, p.Y-size/2))
	return Bounds{x, y, x + size, y + size}
}

// Anchor puts the native wheel target at the seam even when crossing
// via the hotkey. Motion now uses raw deltas and needs no edge margin.
func (s Side) Anchor(b Bounds, pos float64) Point {
	p := s.Restore(b, pos)
	switch s {
	case Left:
		p.X = b.Left
	case Right:
		p.X = b.Right - 1
	case Top:
		p.Y = b.Top
	case Bottom:
		p.Y = b.Bottom - 1
	}
	return p
}

// CommandOnly identifies the plain paste chord on the Windows keyboard.
// Do not delay Ctrl+V or an unrelated multi-modifier shortcut.
func CommandOnly(pressed *[256]bool) bool {
	return (pressed[0xa4] || pressed[0xa5]) &&
		!pressed[0xa0] && !pressed[0xa1] && !pressed[0xa2] && !pressed[0xa3] && !pressed[0x5b] && !pressed[0x5c]
}

// Both wheel messages carry a signed high word. Preserve partial ticks.
func Wheel(msg, wp uintptr) (x, y int, ok bool) {
	delta := int(int16(wp >> 16))
	switch msg {
	case 0x20a: // WM_MOUSEWHEEL
		return 0, delta, true
	case 0x20e: // WM_MOUSEHWHEEL
		return delta, 0, true
	}
	return 0, 0, false
}
