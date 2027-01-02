package main

import (
	"context"
	"syscall"
	"time"
	"unsafe"

	"xinhu/clipboard/winmedia"
)

const (
	wmIndicatorReady = 0x8007
	indicatorTimer   = 27
	fadeIn           = 110 * time.Millisecond
	fadeOut          = 210 * time.Millisecond
	cardLifetime     = 2600 * time.Millisecond
)

// Pending lookups belong to a single gesture. No metadata is read while idle,
// passed over the link, posted as a pointer or written to the settings file.
type indicatorRead struct {
	window  uintptr
	refresh bool
	cancel  context.CancelFunc
	result  chan indicatorData
}

type mediaIndicator struct {
	read         *indicatorRead
	class        uintptr
	popup        uintptr
	frame        *cardSurface
	point        [2]int32
	start, end   time.Time
	data         indicatorData
	over         bool
	hot, pressed uintptr
	pollAt       time.Time
	alpha        byte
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
	if cmd != playPause && cmd != nextTrack && cmd != prevTrack {
		return
	}
	var prior winmedia.Track
	if refresh && m.data.cloud == cloud {
		prior = m.data.track
	}
	m.cancelRead()
	ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
	r := &indicatorRead{window: window, refresh: refresh, cancel: cancel, result: make(chan indicatorData, 1)}
	m.read = r
	hwnd := a.hwnd
	go func() {
		defer cancel()
		// Allow the player to publish the new title and timestamp.
		delay := 100 * time.Millisecond
		if refresh {
			delay = 650 * time.Millisecond
		} else if cmd == nextTrack || cmd == prevTrack {
			delay = 210 * time.Millisecond
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		d := indicatorData{cmd: cmd, cloud: cloud, track: winmedia.ReadTrack(ctx, cloud, prior)}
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
	if !a.mediaKeyReady() || !mediaDesktop(r.window) {
		a.clearIndicator()
		return
	}
	// Players can publish the next title and artwork after acknowledging
	// skip. Refresh once without sending another command or restarting the
	// timer. A newer gesture cancels this read.
	if r.refresh && (d.track.Title == "" || m.popup == 0 || (!m.over && !time.Now().Before(m.end))) {
		return
	}
	if r.refresh && m.data.track.Title == d.track.Title && m.data.track.Artist == d.track.Artist &&
		m.data.track.Playing == d.track.Playing && m.data.track.Paused == d.track.Paused && m.data.track.Cover == d.track.Cover {
		m.data.track.Timeline = d.track.Timeline
		a.animateIndicator(time.Now())
		return
	}
	a.showIndicator(r.window, d, r.refresh)
	if !r.refresh && (d.cmd == nextTrack || d.cmd == prevTrack) && m.popup != 0 {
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
	m.data = indicatorData{}
	m.over, m.hot, m.pressed = false, 0, 0
	m.alpha = 0
	if m.read != nil && m.read.refresh {
		m.cancelRead()
	}
}

func indicatorOrigin(work rect, frame *cardSurface) [2]int32 {
	return [2]int32{
		work.left + (work.right-work.left-int32(frame.width))/2,
		work.bottom - int32(frame.height) - int32(24*frame.scale),
	}
}

func (a *app) newIndicatorWindow() uintptr {
	m := &a.local.indicator
	if m.class == 0 {
		cursor, _, _ := user.NewProc("LoadCursorW").Call(0, 32512)
		wc := windowClass{proc: syscall.NewCallback(a.indicatorProc), instance: a.instance, cursor: cursor, name: str("Xinhu.Playback.Card")}
		wc.size = uint32(unsafe.Sizeof(wc))
		m.class, _, _ = user.NewProc("RegisterClassExW").Call(uintptr(unsafe.Pointer(&wc)))
		if m.class == 0 {
			return 0
		}
	}
	// WS_EX_NOACTIVATE | LAYERED | TOOLWINDOW | TOPMOST. Allow mouse
	// interaction without taking keyboard focus from the foreground app.
	h, _, _ := createWindow.Call(0x08080088, m.class, 0,
		0x80000000, 0, 0, 0, 0, 0, 0, a.instance, 0)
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
		m.popup = a.newIndicatorWindow()
		if m.popup == 0 {
			frame.close()
			return
		}
	}
	if m.frame != nil {
		m.frame.close()
	}
	m.frame = frame
	m.data = d
	m.alpha = 0
	if !visible || !m.over {
		m.point = indicatorOrigin(info.Work, frame)
	}
	now := time.Now()
	m.pollAt = now.Add(1350 * time.Millisecond)
	m.start = now
	if visible {
		m.start = now.Add(-fadeIn)
	}
	if !refresh {
		m.end = now.Add(cardLifetime)
	}
	a.animateIndicator(now)
	if !visible && m.popup != 0 {
		showWindow.Call(m.popup, 4) // SW_SHOWNOACTIVATE
	}
}

func (m *mediaIndicator) opacity(now time.Time) (alpha byte, next time.Duration) {
	if m.over {
		return 255, 250 * time.Millisecond
	}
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
	return m.frame.present(m.popup, m.point, alpha)
}

func (c *cardSurface) present(hwnd uintptr, point [2]int32, alpha byte) bool {
	size := [2]int32{int32(c.width), int32(c.height)}
	origin := [2]int32{}
	blend := [4]byte{0, 0, alpha, 1} // AC_SRC_OVER | AC_SRC_ALPHA
	ok, _, _ := user.NewProc("UpdateLayeredWindow").Call(hwnd, 0, uintptr(unsafe.Pointer(&point[0])),
		uintptr(unsafe.Pointer(&size[0])), c.dc, uintptr(unsafe.Pointer(&origin[0])), 0, uintptr(unsafe.Pointer(&blend[0])), 2)
	return ok != 0
}

func (a *app) animateIndicator(now time.Time) {
	m := &a.local.indicator
	alpha, next := m.opacity(now)
	if m.popup == 0 || next == 0 || !a.mediaKeyReady() {
		a.hideIndicator()
		return
	}
	changed := m.frame.updateTransport(m.data.track, now, m.hot, m.pressed)
	if changed || alpha != m.alpha {
		if !m.present(alpha) {
			a.hideIndicator()
			return
		}
		m.alpha = alpha
	}
	next = min(next, 250*time.Millisecond)
	if ok, _, _ := mediaSetTimer.Call(a.hwnd, indicatorTimer, uintptr(max(1, next/time.Millisecond)), 0); ok == 0 {
		a.hideIndicator()
	}
}

// Hover overrides even an in-progress fade. Start a fresh countdown only
// after leaving the card, including when the pointer crosses the shadow.
func (m *mediaIndicator) movePointer(inside bool, button uintptr, now time.Time) bool {
	if !inside {
		button = 0
	}
	if m.over == inside && m.hot == button {
		return false
	}
	if m.over && !inside {
		m.end = now.Add(cardLifetime)
	}
	if button != m.pressed {
		m.pressed = 0
	}
	m.over, m.hot = inside, button
	return true
}

func (m *mediaIndicator) releaseButton() uintptr {
	down := m.pressed
	m.pressed = 0
	if m.over && m.hot == down {
		return down
	}
	return 0
}

func (m *mediaIndicator) cursorHit() (bool, uintptr) {
	pt, ok := readPoint()
	if !ok || m.frame == nil {
		return false, 0
	}
	return m.frame.hit(pt.X-int(m.point[0]), pt.Y-int(m.point[1]))
}

func (a *app) tickIndicator(now time.Time) {
	m := &a.local.indicator
	if m.popup == 0 {
		return
	}
	// Also check the stationary cursor when the popup appears under it.
	inside, btn := m.cursorHit()
	m.movePointer(inside, btn, now)
	if m.over && m.read == nil && a.local.route == nil && !now.Before(m.pollAt) {
		win, _, _ := foreground.Call()
		if !a.mediaKeyReady() || !mediaDesktop(win) {
			a.clearIndicator()
			return
		}
		m.pollAt = now.Add(2 * time.Second)
		a.readIndicator(win, m.data.cmd, m.data.cloud, true)
	}
	a.animateIndicator(now)
}

func (a *app) indicatorProc(hwnd, msg, w, l uintptr) uintptr {
	m := &a.local.indicator
	if msg == 0x21 {
		return 3
	} // WM_MOUSEACTIVATE: MA_NOACTIVATE, keep click
	if m.frame != nil && m.popup == hwnd {
		switch msg {
		case 0x84: // WM_NCHITTEST: pass through the shadow and rounded corners.
			if inside, _ := m.frame.hit(int(int16(l))-int(m.point[0]), int(int16(l>>16))-int(m.point[1])); inside {
				return 1
			}
			return ^uintptr(0)
		case 0x20: // WM_SETCURSOR
			if _, button := m.cursorHit(); button != 0 {
				hand, _, _ := user.NewProc("LoadCursorW").Call(0, 32649)
				user.NewProc("SetCursor").Call(hand)
				return 1
			}
		case 0x2a3: // WM_MOUSELEAVE
			now := time.Now()
			if m.movePointer(false, 0, now) {
				a.animateIndicator(now)
			}
			return 0
		case 0x200, 0x201, 0x202: // mouse move, left down, left up
			now := time.Now()
			inside, button := m.frame.hit(int(int16(l)), int(int16(l>>16)))
			if inside && !m.over {
				tracker := struct {
					size, flags uint32
					window      uintptr
					hover       uint32
				}{flags: 2, window: hwnd}
				tracker.size = uint32(unsafe.Sizeof(tracker))
				user.NewProc("TrackMouseEvent").Call(uintptr(unsafe.Pointer(&tracker)))
			}
			changed := m.movePointer(inside, button, now)
			switch msg {
			case 0x201:
				m.pressed = button
				changed = true
			case 0x202:
				changed = true
				if cmd := m.releaseButton(); cmd != 0 && a.mediaKeyReady() {
					window, _, _ := foreground.Call()
					if window != hwnd && mediaDesktop(window) && a.mediaKeyReady() {
						m.cancelRead()
						a.startMediaRoute(cmd, window, now)
					}
				}
			}
			if changed {
				a.animateIndicator(now)
			}
			return 0
		}
	}
	ret, _, _ := defProc.Call(hwnd, msg, w, l)
	return ret
}
