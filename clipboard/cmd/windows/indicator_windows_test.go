package main

import (
	"context"
	"image"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"xinhu/clipboard/winmedia"
)

func TestIndicatorLifecycle(t *testing.T) {
	now := time.Now()
	m := mediaIndicator{start: now, end: now.Add(2 * time.Second)}
	for _, e := range []struct {
		at   time.Duration
		want byte
	}{
		{0, 15}, {fadeIn, 255}, {time.Second, 255}, {2*time.Second - fadeOut/2, 127}, {2 * time.Second, 0},
	} {
		alpha, next := m.opacity(now.Add(e.at))
		if alpha != e.want || (next == 0) != (e.want == 0) {
			t.Fatalf("opacity=%d delay=%v at %v", alpha, next, e.at)
		}
	}
	a := &app{}
	ctx, cancel := context.WithCancel(context.Background())
	r := &indicatorRead{window: 42, cancel: cancel, result: make(chan indicatorData, 1)}
	a.requestIndicator(42, 9, false)
	a.requestIndicator(42, 10, false)
	if a.local.indicator.read != nil || a.local.indicator.popup != 0 {
		t.Fatal("volume should only use the system output")
	}
	a.local.indicator.read = r
	a.cancelMediaKey()
	r.result <- indicatorData{cmd: 14}
	a.finishIndicator()
	if ctx.Err() == nil || a.local.indicator.read != nil || a.local.indicator.popup != 0 {
		t.Fatal("lookup survived cancellation")
	}
}

func TestIndicatorHoverAndTransport(t *testing.T) {
	now := time.Now()
	for _, dpi := range []int{96, 120, 144, 192, 288, 384} {
		c := cardSurface{scale: float64(dpi) / 96}
		m := mediaIndicator{start: now.Add(-5 * time.Second), end: now.Add(-time.Second)}
		if in, _ := c.hit(c.coord(0), c.coord(0)); in {
			t.Fatal("shadow is interactive")
		}
		inside, button := c.hit(c.coord(57), c.coord(28))
		if !inside || button != 0 {
			t.Fatal("cover must hold, not command")
		}
		m.movePointer(inside, button, now)
		if a, wait := m.opacity(now.Add(2 * time.Hour)); a != 255 || wait == 0 {
			t.Fatal("expired during hover")
		}
		for x, want := range map[int]uintptr{134: 12, 192: 14, 250: 11} {
			in, button := c.hit(c.coord(x), c.coord(145))
			if !in || button != want {
				t.Fatalf("dpi=%d x=%d command=%d", dpi, x, button)
			}
			m.movePointer(in, button, now)
			m.pressed = button
			if m.releaseButton() != want || m.releaseButton() != 0 {
				t.Fatal("wrong click or replay")
			}
			m.pressed = button
			m.movePointer(true, 0, now)
			if m.releaseButton() != 0 {
				t.Fatal("drag triggered playback")
			}
		}
		m.movePointer(false, 0, now)
		if a, _ := m.opacity(now.Add(time.Second)); a != 255 {
			t.Fatal("immediate hide after leaving")
		}
		if a, _ := m.opacity(now.Add(cardLifetime)); a != 0 {
			t.Fatal("still visible after leaving")
		}
	}
}

func TestIndicatorProgressRefresh(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	now := time.Now()
	track := winmedia.Track{Title: "Track", Playing: true}
	c := renderCard(120, indicatorData{cmd: playPause, track: track})
	if c == nil {
		t.Fatal("frame")
	}
	defer c.close()
	unknown := slices.Clone(c.pixels)
	if c.updateTransport(track, now.Add(time.Minute), 0, 0) {
		t.Fatal("idle card redrawn without a timeline")
	}
	track.Timeline = winmedia.Timeline{Duration: 120 * time.Second, Position: 59 * time.Second, Updated: now, Rate: 1}
	if !c.updateTransport(track, now.Add(time.Second), nextTrack, 0) || c.transport.fill != c.coord(192)-c.coord(22) {
		t.Fatal("timeline failed to update at half duration")
	}
	if !slices.Equal(unknown[:c.coord(101)*c.width], c.pixels[:c.coord(101)*c.width]) {
		t.Fatal("progress changed artwork")
	}
	track.Timeline = winmedia.Timeline{}
	if !c.updateTransport(track, now, 0, 0) || !slices.Equal(unknown, c.pixels) {
		t.Fatal("stale progress or button highlight after losing timeline")
	}
}

func TestIndicatorSurface(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	for _, dpi := range []int{96, 120, 144, 192, 288, 384} {
		for _, d := range []indicatorData{
			{cmd: 14, cloud: true, track: winmedia.Track{Title: strings.Repeat("很长的曲名 & ", 64), Artist: "演唱者", Playing: true}},
			{cmd: 11, track: winmedia.Track{Title: "Title", Paused: true, Cover: image.NewRGBA(image.Rect(0, 0, 13, 9))}},
			{cmd: 14, track: winmedia.Track{Title: "Track", Playing: true, Timeline: winmedia.Timeline{Duration: 220 * time.Second, Position: 74 * time.Second}}},
		} {
			c := renderCard(dpi, d)
			if c == nil {
				t.Fatal("DIB allocation")
			}
			work := rect{-2560, 0, 0, 1440}
			point := indicatorOrigin(work, c)
			if point[0] < work.left || point[0]+int32(c.width) > work.right || point[1]+int32(c.height) > work.bottom {
				t.Fatal("outside work area")
			}
			if c.pixels[0]>>24 != 0 || c.pixels[c.width*(c.height/2)+c.width/2]>>24 != 255 {
				t.Fatal("background alpha")
			}
			for _, pixel := range c.pixels {
				a := pixel >> 24
				if max(pixel&255, (pixel>>8)&255, (pixel>>16)&255) > a {
					t.Fatal("not premultiplied")
				}
			}
			c.close()
			if c.dc != 0 || c.bitmap != 0 || c.pixels != nil {
				t.Fatal("surface retained")
			}
		}
	}
}

// Present to a hidden window only. Do not activate, display, send input,
// read media sessions or change the system volume.
func TestIndicatorLayeredWindow(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	instance, _, _ := kernel.NewProc("GetModuleHandleW").Call(0)
	a := &app{instance: instance}
	m := &a.local.indicator
	m.popup = a.newIndicatorWindow()
	if m.popup == 0 {
		t.Fatal("window creation failed")
	}
	defer user.NewProc("UnregisterClassW").Call(m.class, instance)
	defer user.NewProc("DestroyWindow").Call(m.popup)
	style, _, _ := user.NewProc("GetWindowLongW").Call(m.popup, ^uintptr(19))
	if style&0x080800a8 != 0x08080088 {
		t.Fatalf("wrong interactive window styles: %x", style)
	}
	if v, _, _ := send.Call(m.popup, 0x21, 0, 0); v != 3 {
		t.Fatal("click should not activate window")
	}
	m.frame = renderCard(96, indicatorData{cmd: 14})
	if m.frame == nil {
		t.Fatal("frame")
	}
	defer m.frame.close()
	if hit, _, _ := send.Call(m.popup, 0x84, 0, uintptr(m.frame.coord(192))|uintptr(m.frame.coord(145))<<16); hit != 1 {
		t.Fatal("play button did not receive a hit")
	}
	for _, alpha := range []byte{15, 255, 120} {
		if !m.present(alpha) {
			t.Fatal("layered presentation failed")
		}
	}
	if shown, _, _ := padVisible.Call(m.popup); shown != 0 {
		t.Fatal("unexpected visible test window")
	}
}
