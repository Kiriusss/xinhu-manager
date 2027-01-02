package main

import (
	"fmt"
	"math"
	"time"

	"xinhu/clipboard/winmedia"
)

const (
	controlsY     = 145
	progressWidth = cardWidth - 44
)

// Use one layout for drawing and hit testing at every scale.
var cardButtons = [...]struct {
	cmd uintptr
	x   float64
}{
	{prevTrack, 134}, {playPause, 192}, {nextTrack, 250},
}

func (c *cardSurface) hit(x, y int) (inside bool, button uintptr) {
	u, v := (float64(x)+.5)/c.scale-cardMargin, (float64(y)+.5)/c.scale-cardMargin
	if roundDistance(u, v, cardWidth, cardHeight, cardRadius) > 0 {
		return false, 0
	}
	for _, b := range cardButtons {
		if math.Hypot(u-b.x, v-controlsY) <= 23 {
			return true, b.cmd
		}
	}
	return true, 0
}

type transportState struct {
	ready, playing     bool
	hot, down          uintptr
	position, duration time.Duration
	fill               int
}

func timeLabel(d time.Duration) string {
	s := int(max(0, d/time.Second))
	if s >= 3600 {
		return fmt.Sprintf("%d:%02d:%02d", s/3600, s/60%60, s%60)
	}
	return fmt.Sprintf("%d:%02d", s/60, s%60)
}

func (c *cardSurface) updateTransport(t winmedia.Track, now time.Time, hot, down uintptr) bool {
	elapsed, total := t.Timeline.Elapsed(now), t.Timeline.Duration
	state := transportState{ready: true, playing: t.Playing, hot: hot, down: down, position: elapsed.Truncate(time.Second), duration: total}
	if total > 0 {
		state.fill = int(math.Round(float64(elapsed) / float64(total) * progressWidth * c.scale))
	}
	if state == c.transport {
		return false
	}
	c.transport = state
	copy(c.pixels[c.coord(101)*c.width:], c.strip)
	c.shape(22, 109, progressWidth, 4, 2, 0x514956)
	if total > 0 {
		width := min(float64(progressWidth), float64(state.fill)/c.scale)
		if width > 0 {
			c.shape(22, 109, width, 4, min(2, width/2), 0xffb598)
		}
		c.shape(17.5+width, 106.5, 9, 9, 4.5, 0xffdbc7)
		c.label(timeLabel(elapsed), 22, 131, 84, 28, 13, 500, 0xdfd7e2, 0)
		c.label(timeLabel(total), cardWidth-106, 131, 84, 28, 13, 500, 0xbeb7d0, 2)
	} else {
		c.label("进度未知", 22, 131, 84, 28, 12, 400, 0xc8bfd3, 0)
		c.label("--:--", cardWidth-106, 131, 84, 28, 13, 500, 0xbeb7d0, 2)
	}
	for _, b := range cardButtons {
		c.buttonArt(b.x, b.cmd, state)
	}
	return true
}

func (c *cardSurface) buttonArt(x float64, cmd uintptr, state transportState) {
	const y = controlsY
	fg := uint32(0xf6edf5)
	hot, pressed := cmd == state.hot, cmd == state.down && cmd == state.hot
	if cmd == playPause {
		bg := uint32(0xffbda6)
		r := 20.0
		if hot {
			bg = 0xffd3c1
			r = 21
		}
		if pressed {
			bg = 0xf69780
			r = 19
		}
		c.shape(x-r, y-r, 2*r, 2*r, r, bg)
		fg = 0x2c1f2b
		if state.playing {
			c.shape(x-6, y-8, 4.5, 16, 1.4, fg)
			c.shape(x+1.5, y-8, 4.5, 16, 1.4, fg)
		} else {
			c.triangle(x+1, 1, fg)
		}
		return
	}
	dir := 1.0
	if cmd == prevTrack {
		dir = -1
	}
	if hot {
		bg := uint32(0x494152)
		if pressed {
			bg = 0x655161
		}
		c.shape(x-19, y-19, 38, 38, 19, bg)
		fg = 0xffc9b6
	}
	c.triangle(x-1.5*dir, dir, fg)
	c.shape(x+6*dir-1.4, y-7.5, 2.8, 15, 1, fg)
}

func (c *cardSurface) triangle(x, dir float64, color uint32) {
	for j := c.coord(controlsY - 10); j < c.coord(controlsY+10); j++ {
		for i := c.coord(int(x) - 10); i < c.coord(int(x)+11); i++ {
			u := dir * ((float64(i)+.5)/c.scale - cardMargin - x)
			v := math.Abs((float64(j)+.5)/c.scale - cardMargin - controlsY)
			d := min(u+6, (7-u-v*1.65)/1.93)
			k := j*c.width + i
			c.pixels[k] = tint(c.pixels[k], color, .5+c.scale*d)
		}
	}
}
