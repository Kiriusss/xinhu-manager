package main

import (
	"context"
	"image"
	"runtime"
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
	r := &indicatorRead{window: 42, volume: true, cancel: cancel, result: make(chan indicatorData, 1)}
	a.local.indicator.read = r
	a.requestIndicator(42, 10, false)
	if !r.again || a.local.indicator.read != r {
		t.Fatal("wheel burst not coalesced")
	}
	a.cancelMediaKey()
	r.result <- indicatorData{volume: true, level: 50}
	a.finishIndicator()
	if ctx.Err() == nil || a.local.indicator.read != nil || a.local.indicator.popup != 0 {
		t.Fatal("lookup survived cancellation")
	}
}

func TestIndicatorSurface(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	for _, dpi := range []int{96, 120, 144, 192, 288, 384} {
		for _, d := range []indicatorData{
			{cmd: 14, cloud: true, track: winmedia.Track{Title: strings.Repeat("很长的曲名 & ", 64), Artist: "演唱者", Playing: true}},
			{cmd: 11, track: winmedia.Track{Title: "Title", Paused: true, Cover: image.NewRGBA(image.Rect(0, 0, 13, 9))}},
			{volume: true, level: 100}, {volume: true, muted: true},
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
	m := mediaIndicator{popup: newIndicatorWindow(instance)}
	if m.popup == 0 {
		t.Fatal("window creation failed")
	}
	defer user.NewProc("DestroyWindow").Call(m.popup)
	style, _, _ := user.NewProc("GetWindowLongW").Call(m.popup, ^uintptr(19))
	if style&0x080800a8 != 0x080800a8 {
		t.Fatalf("missing passive window styles: %x", style)
	}
	m.frame = renderCard(96, indicatorData{cmd: 14})
	if m.frame == nil {
		t.Fatal("frame")
	}
	defer m.frame.close()
	for _, alpha := range []byte{15, 255, 120} {
		if !m.present(alpha) {
			t.Fatal("layered presentation failed")
		}
	}
	if shown, _, _ := padVisible.Call(m.popup); shown != 0 {
		t.Fatal("unexpected visible test window")
	}
}
