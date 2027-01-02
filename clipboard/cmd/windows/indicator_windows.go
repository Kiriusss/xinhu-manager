package main

import (
	"context"
	"time"
	"unsafe"

	"xinhu/clipboard/winmedia"
)

const (
	wmIndicatorReady = 0x8007
	indicatorTimer   = 27
	fadeIn           = 110 * time.Millisecond
	fadeOut          = 210 * time.Millisecond
)

// Pending lookups belong to a single gesture. No metadata is read while idle,
// passed over the link, posted as a pointer or written to the settings file.
type indicatorRead struct {
	window        uintptr
	volume, again bool
	refresh       bool
	cancel        context.CancelFunc
	result        chan indicatorData
}

type mediaIndicator struct {
	read       *indicatorRead
	popup      uintptr
	frame      *cardSurface
	point      [2]int32
	start, end time.Time
}

func (m *mediaIndicator) cancelRead() {
	if m.read != nil {
		m.read.cancel()
		m.read = nil
	}
}

func (a *app) requestIndicator(window, cmd uintptr, cloud bool) {
	a.readIndicator(window, cmd, cloud, false)
}

func (a *app) readIndicator(window, cmd uintptr, cloud, refresh bool) {
	m := &a.local.indicator
	volume := cmd == 9 || cmd == 10
	if volume && m.read != nil && m.read.volume && m.read.window == window {
		m.read.again = true
		return
	}
	m.cancelRead()
	ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
	r := &indicatorRead{window: window, volume: volume, refresh: refresh, cancel: cancel, result: make(chan indicatorData, 1)}
	m.read = r
	hwnd := a.hwnd
	go func() {
		defer cancel()
		// Allow the player to publish the new song. A wheel burst shares
		// one endpoint query and schedules at most one trailing refresh.
		delay := 100 * time.Millisecond
		if volume {
			delay = 28 * time.Millisecond
		} else if refresh {
			delay = 650 * time.Millisecond
		} else if cmd == 11 || cmd == 12 {
			delay = 210 * time.Millisecond
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		d := indicatorData{cmd: cmd, cloud: cloud, volume: volume}
		if volume {
			var ok bool
			d.level, d.muted, ok = winmedia.OutputVolume()
			if !ok {
				d.level = -1
			}
		} else {
			d.track = winmedia.NowPlaying(ctx, cloud)
		}
		r.result <- d
		post.Call(hwnd, wmIndicatorReady, 0, 0)
	}()
}

func (a *app) finishIndicator() {
	m := &a.local.indicator
	r := m.read
	if r == nil {
		return
	}
	var d indicatorData
	select {
	case d = <-r.result:
		m.cancelRead()
	default:
		return
	}
	if !a.mediaKeyReady() || (!d.volume && !mediaDesktop(r.window)) {
		a.clearIndicator()
		return
	}
	if d.volume && r.again {
		a.requestIndicator(r.window, d.cmd, false)
	}
	if d.level < 0 {
		return
	}
	// Players can publish the next title and artwork after acknowledging
	// skip. Refresh once without sending another command or restarting the
	// timer. A newer gesture cancels this read.
	if r.refresh && (d.track.Title == "" || m.popup == 0 || !time.Now().Before(m.end)) {
		return
	}
	a.showIndicator(r.window, d, r.refresh)
	if !r.refresh && (d.cmd == 11 || d.cmd == 12) && m.popup != 0 {
		a.readIndicator(r.window, d.cmd, d.cloud, true)
	}
}

func (a *app) clearIndicator() {
	a.local.indicator.cancelRead()
	a.hideIndicator()
}

func (a *app) hideIndicator() {
	m := &a.local.indicator
	if m.popup != 0 {
		mediaKillTimer.Call(a.hwnd, indicatorTimer)
		user.NewProc("DestroyWindow").Call(m.popup)
		m.popup = 0
	}
	if m.frame != nil {
		m.frame.close()
		m.frame = nil
	}
}

func indicatorOrigin(work rect, frame *cardSurface) [2]int32 {
	return [2]int32{
		work.left + (work.right-work.left-int32(frame.width))/2,
		work.bottom - int32(frame.height) - int32(24*frame.scale),
	}
}

func newIndicatorWindow(instance uintptr) uintptr {
	// WS_EX_NOACTIVATE | LAYERED | TOOLWINDOW | TRANSPARENT | TOPMOST.
	// No taskbar entry, keyboard focus, hit testing or input capture.
	h, _, _ := createWindow.Call(0x080800a8, uintptr(unsafe.Pointer(str("STATIC"))), 0,
		0x80000000, 0, 0, 0, 0, 0, 0, instance, 0)
	return h
}

func (a *app) showIndicator(window uintptr, d indicatorData, refresh bool) {
	monitor, _, _ := user.NewProc("MonitorFromWindow").Call(window, 2)
	var info monitorInfo
	info.Size = uint32(unsafe.Sizeof(info))
	if ok, _, _ := user.NewProc("GetMonitorInfoW").Call(monitor, uintptr(unsafe.Pointer(&info))); ok == 0 {
		return
	}
	frame := renderCard(a.dpi, d)
	if frame == nil {
		return
	}
	m := &a.local.indicator
	visible := m.popup != 0
	if !visible {
		m.popup = newIndicatorWindow(a.instance)
		if m.popup == 0 {
			frame.close()
			return
		}
	}
	if m.frame != nil {
		m.frame.close()
	}
	m.frame = frame
	m.point = indicatorOrigin(info.Work, frame)
	now := time.Now()
	m.start = now
	if visible {
		m.start = now.Add(-fadeIn)
	}
	if !refresh {
		m.end = now.Add(2600 * time.Millisecond)
		if d.volume {
			m.end = now.Add(1300 * time.Millisecond)
		}
	}
	a.animateIndicator(now)
	if !visible && m.popup != 0 {
		showWindow.Call(m.popup, 4) // SW_SHOWNOACTIVATE
	}
}

func (m *mediaIndicator) opacity(now time.Time) (alpha byte, next time.Duration) {
	left := m.end.Sub(now)
	if left <= 0 {
		return 0, 0
	}
	if elapsed := now.Sub(m.start); elapsed < fadeIn {
		t := 1 - max(0.0, float64(elapsed)/float64(fadeIn))
		return byte(255 - 240*t*t*t), 16 * time.Millisecond
	}
	if left <= fadeOut {
		return byte(255 * left / fadeOut), 16 * time.Millisecond
	}
	return 255, left - fadeOut
}

func (m *mediaIndicator) present(alpha byte) bool {
	size := [2]int32{int32(m.frame.width), int32(m.frame.height)}
	origin := [2]int32{}
	blend := [4]byte{0, 0, alpha, 1} // AC_SRC_OVER | AC_SRC_ALPHA
	ok, _, _ := user.NewProc("UpdateLayeredWindow").Call(m.popup, 0, uintptr(unsafe.Pointer(&m.point[0])),
		uintptr(unsafe.Pointer(&size[0])), m.frame.dc, uintptr(unsafe.Pointer(&origin[0])), 0, uintptr(unsafe.Pointer(&blend[0])), 2)
	return ok != 0
}

func (a *app) animateIndicator(now time.Time) {
	m := &a.local.indicator
	alpha, next := m.opacity(now)
	if m.popup == 0 || next == 0 || !a.mediaKeyReady() || !m.present(alpha) {
		a.hideIndicator()
		return
	}
	if ok, _, _ := mediaSetTimer.Call(a.hwnd, indicatorTimer, uintptr(max(1, next/time.Millisecond)), 0); ok == 0 {
		a.hideIndicator()
	}
}
