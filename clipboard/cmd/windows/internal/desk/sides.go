package desk

import "time"

// The first side button is deferred only until release or this deadline.
// Holding it longer restores normal press-and-hold behaviour. A completed
// chord consumes both releases, including any bounce before both are up.
const SideWindow = 200 * time.Millisecond

type SideAction uint8

const (
	SidePass SideAction = iota
	SideEat
	SideClick
	SidePress
	SideSwitch
)

type SideChord struct {
	held, deferred uint8
	paired         bool
	since          time.Time
}

func (c *SideChord) Paired() bool  { return c.paired }
func (c *SideChord) Busy() bool    { return c.held != 0 }
func (c *SideChord) Waiting() bool { return c.deferred != 0 }

// Call only when Windows reports all mouse buttons up. A filtered or
// dropped XBUTTONUP must not block the seam indefinitely. Keep completed
// chords intact briefly so their releases cannot become a second switch.
func (c *SideChord) BlocksEdge(now time.Time) bool {
	if c.Busy() && !c.Waiting() && now.Sub(c.since) >= 2*time.Second {
		*c = SideChord{}
	}
	return c.Busy()
}

// Expire returns a held single button. Its physical up event is passed on.
func (c *SideChord) Expire(now time.Time) uint8 {
	if c.deferred == 0 || now.Sub(c.since) < SideWindow {
		return 0
	}
	first := c.deferred
	c.deferred = 0
	return first
}

// Event consumes only XBUTTON1/2 (values 1 and 2, also distinct mask bits).
// eligible is false during a drag, a foreground change or an unavailable link.
func (c *SideChord) Event(now time.Time, button uint8, down, eligible bool) SideAction {
	if button != 1 && button != 2 {
		return SidePass
	}
	if !down {
		if c.held&button == 0 {
			return SidePass
		}
		eat := c.paired
		click := c.deferred == button
		c.held &^= button
		if click {
			c.deferred = 0
		}
		if c.held == 0 {
			*c = SideChord{}
		}
		if eat {
			return SideEat
		}
		if click {
			return SideClick
		}
		return SidePass
	}
	if c.held&button != 0 {
		if c.paired || c.deferred == button {
			return SideEat
		}
		return SidePass
	}
	if c.held == 0 {
		c.since = now
	}
	c.held |= button
	if c.paired {
		return SideEat
	}
	if !eligible {
		return SidePass
	}
	if c.held == button {
		c.deferred = button
		return SideEat
	}
	if c.deferred == 0 || now.Sub(c.since) >= SideWindow {
		return SidePass
	}
	c.deferred = 0
	c.paired = true
	return SideSwitch
}
