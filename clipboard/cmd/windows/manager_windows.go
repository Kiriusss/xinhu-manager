package main

import (
	"math"
	"syscall"
	"time"
	"unsafe"
)

const wmManagerReady = 0x8008

// This window belongs to the tray's UI thread. Closing it releases the
// surface and its timer. A late status result belongs only to its own visit.
type managerPanel struct {
	class, hwnd    uintptr
	frame          *cardSurface
	base           []uint32
	point          [2]int32
	hot, pressed   uintptr
	view           managerView
	loaded         bool
	apps           companionApps
	pending        chan companionApps
	notice         string
	confirmPredict time.Time
	target         string
	link           linkMenu
}

func managerPlacement(work rect, x, y, dpi int) (point [2]int32, w, h int, scale float64) {
	left, top, right, bottom := int(work.left), int(work.top), int(work.right), int(work.bottom)
	const fullW, fullH = managerW + 2*cardMargin, managerH + 2*cardMargin
	scale = min(float64(dpi)/96, 4., float64(right-left)/fullW, float64(bottom-top)/fullH)
	if scale < .5 {
		return point, 0, 0, 0
	}
	w, h = int(math.Round(fullW*scale)), int(math.Round(fullH*scale))
	px, py := x-w/2, y-h
	if y < top+(bottom-top)/2 {
		py = y
	}
	// Stay inside the cursor's work area, also on screens left of the primary.
	point = [2]int32{int32(max(left, min(right-w, px))), int32(max(top, min(bottom-h, py)))}
	return
}

func (a *app) newManagerWindow() uintptr {
	m := &a.manager
	if m.class == 0 {
		cursor, _, _ := user.NewProc("LoadCursorW").Call(0, 32512)
		wc := windowClass{proc: syscall.NewCallback(a.managerProc), instance: a.instance, cursor: cursor, name: str("Xinhu.Manager.Popup")}
		wc.size = uint32(unsafe.Sizeof(wc))
		m.class, _, _ = user.NewProc("RegisterClassExW").Call(uintptr(unsafe.Pointer(&wc)))
		if m.class == 0 {
			return 0
		}
	}
	// Layered tool window. Unlike the music indicator it takes keyboard focus.
	h, _, _ := createWindow.Call(0x80088, m.class, uintptr(unsafe.Pointer(str("心狐管理"))),
		0x80000000, 0, 0, 0, 0, 0, 0, a.instance, 0)
	return h
}

func (a *app) showManager() bool {
	if a.locked || a.suspended {
		return true
	}
	m := &a.manager
	if m.hwnd != 0 {
		a.closeManager()
		return true
	}
	p, ok := readPoint()
	if !ok {
		return false
	}
	pt := uintptr(uint32(p.X)) | uintptr(uint32(p.Y))<<32
	monitor, _, _ := user.NewProc("MonitorFromPoint").Call(pt, 2)
	var info monitorInfo
	info.Size = uint32(unsafe.Sizeof(info))
	if ok, _, _ := user.NewProc("GetMonitorInfoW").Call(monitor, uintptr(unsafe.Pointer(&info))); ok == 0 {
		return false
	}
	pos, w, h, s := managerPlacement(info.Work, p.X, p.Y, a.dpi)
	if w == 0 {
		return false
	}
	a.returnInput(true)
	m.frame = newSurface(w, h, s)
	if m.frame == nil {
		return false
	}
	m.point = pos
	m.hwnd = a.newManagerWindow()
	if m.hwnd == 0 || !a.paintManager() {
		a.closeManager()
		return false
	}
	if ok, _, _ := user.NewProc("SetTimer").Call(m.hwnd, 1, 2500, 0); ok == 0 {
		a.closeManager()
		return false
	}
	showWindow.Call(m.hwnd, 5)
	user.NewProc("SetForegroundWindow").Call(m.hwnd)
	a.readManager()
	return true
}

func (a *app) closeManager() {
	m := &a.manager
	h, frame := m.hwnd, m.frame
	*m = managerPanel{class: m.class}
	if h != 0 {
		user.NewProc("DestroyWindow").Call(h)
	}
	if frame != nil {
		frame.close()
	}
}

func (a *app) readManager() {
	m := &a.manager
	if m.hwnd == 0 {
		return
	}
	if m.link.active {
		// Local settings are updated by render(). No polling of other apps here.
		return
	}
	if !m.confirmPredict.IsZero() && time.Now().After(m.confirmPredict) {
		m.confirmPredict, m.notice = time.Time{}, ""
		a.updateManager()
	}
	if m.target == "" {
		a.startModelJob("status")
	}
	if m.pending != nil || a.quick.change != nil {
		return
	}
	pending, owner := make(chan companionApps, 1), a.hwnd
	m.pending = pending
	go func() {
		pending <- managerApps()
		post.Call(owner, wmManagerReady, 0, 0)
	}()
}

func (a *app) finishManagerRead() {
	m := &a.manager
	a.finishManagerJobs()
	select {
	case apps := <-m.pending:
		m.pending = nil
		m.apps, m.loaded = apps, true
	default:
	}
	if m.hwnd != 0 && m.view != a.managerView() {
		a.updateManager()
	}
}

func (a *app) paintManager() bool {
	m := &a.manager
	if m.hwnd == 0 {
		return false
	}
	c, v := m.frame, a.managerView()
	if m.base == nil || m.view != v {
		if m.view.link != v.link {
			m.pressed = 0
		}
		m.view = v
		if !v.enabled(m.hot) {
			m.hot, m.pressed = 0, 0
		}
		c.drawManager(v, a.icon(40))
		m.base = append(m.base[:0], c.pixels...)
	} else {
		copy(c.pixels, m.base)
	}
	c.managerHighlight(v, m.hot, m.pressed != 0)
	return c.present(m.hwnd, m.point, 255)
}

func (a *app) updateManager() {
	if a.manager.hwnd != 0 && !a.paintManager() {
		a.closeManager()
	}
}

func (a *app) managerAction(id uintptr) {
	m := &a.manager
	if m.hwnd == 0 || a.locked || a.suspended || !m.view.enabled(id) || !a.managerView().enabled(id) {
		a.updateManager()
		return
	}
	if id != managerPredict && !m.confirmPredict.IsZero() {
		m.confirmPredict, m.notice = time.Time{}, ""
	}
	if m.link.active && id != managerClose {
		a.linkMenuAction(id)
		return
	}
	if id >= managerChoice && id < managerChoice+uintptr(len(managerBackends)) {
		m.target = managerBackends[id-managerChoice]
		a.updateManager()
		return
	}
	switch id {
	case managerLink:
		m.link = linkMenu{active: true}
		m.hot, m.pressed = 0, 0
		a.updateManager()
	case managerPick:
		if m.target != "" {
			m.target = ""
		} else {
			m.target = a.quick.model.Backend
		}
		m.notice = ""
		a.updateManager()
	case managerCheck, managerSchedule, managerPredict, managerAuto, managerBar, managerCorrection:
		a.changeManagerSetting(id)
	case managerModel:
		if m.target != "" {
			a.startModelJob("switch")
		} else if a.quick.model.Stopped {
			a.startModelJob("start")
		} else {
			a.startModelJob("stop")
		}
	case managerClose:
		a.closeManager()
	case managerSync, managerIME:
		err := openCompanion(id == managerIME)
		a.closeManager()
		if err != nil {
			dialog(a.hwnd, err.Error(), 0x30)
		}
	case idPause:
		a.action(id)
	case idLocalMedia:
		if a.local.keyHook == 0 { // show the normal opt-in dialog
			a.closeManager()
		}
		a.toggleMediaKey()
		a.updateManager()
	case idControl, idInbox:
		a.closeManager()
		a.action(id)
	}
}

func (a *app) managerProc(hwnd, msg, w, l uintptr) uintptr {
	m := &a.manager
	if m.hwnd == hwnd && hwnd != 0 {
		switch msg {
		case wmClose:
			a.closeManager()
			return 0
		case wmActivate:
			if w&0xffff == 0 {
				post.Call(hwnd, wmClose, 0, 0)
			}
		case wmTimer:
			if fg, _, _ := foreground.Call(); fg != hwnd {
				a.closeManager()
				return 0
			}
			a.readManager()
			return 0
		case 0x84: // WM_NCHITTEST: transparent shadow
			x := float64(int(int16(l))-int(m.point[0]))/m.frame.scale - cardMargin
			y := float64(int(int16(l>>16))-int(m.point[1]))/m.frame.scale - cardMargin
			if roundDistance(x, y, managerW, managerH, cardRadius) > 0 {
				return ^uintptr(0)
			}
			return 1
		case 0x20: // WM_SETCURSOR
			if p, ok := readPoint(); ok && m.view.hit(m.frame, p.X-int(m.point[0]), p.Y-int(m.point[1])) != 0 {
				hand, _, _ := user.NewProc("LoadCursorW").Call(0, 32649)
				user.NewProc("SetCursor").Call(hand)
				return 1
			}
		case 0x100: // WM_KEYDOWN
			switch w {
			case 27, 8:
				if l&(1<<30) != 0 {
					return 0
				}
				if m.link.active {
					a.managerAction(managerBack)
				} else if m.target != "" {
					m.target = ""
					m.hot = managerPick
					a.updateManager()
				} else if w == 27 {
					a.closeManager()
				}
			case 9, 37, 38, 39, 40:
				shift, _, _ := user.NewProc("GetKeyState").Call(16)
				m.hot = m.view.step(m.hot, w == 37 || w == 38 || w == 9 && shift&0x8000 != 0)
				m.pressed = 0
				a.updateManager()
			case 13, 32:
				if l&(1<<30) == 0 {
					a.managerAction(m.hot)
				}
			}
			return 0
		case 0x2a3: // WM_MOUSELEAVE
			if m.hot != 0 {
				m.hot, m.pressed = 0, 0
				a.updateManager()
			}
			return 0
		case 0x200, 0x201, 0x202:
			hit := m.view.hit(m.frame, int(int16(l)), int(int16(l>>16)))
			if hit != 0 && m.hot == 0 {
				tracker := struct {
					size, flags uint32
					window      uintptr
					hover       uint32
				}{flags: 2, window: hwnd}
				tracker.size = uint32(unsafe.Sizeof(tracker))
				user.NewProc("TrackMouseEvent").Call(uintptr(unsafe.Pointer(&tracker)))
			}
			if msg == 0x200 && m.hot == hit {
				return 0
			}
			m.hot = hit
			if m.pressed != hit {
				m.pressed = 0
			}
			if msg == 0x201 {
				m.pressed = hit
			}
			if msg == 0x202 && m.pressed != 0 {
				m.pressed = 0
				a.managerAction(hit)
				return 0
			}
			a.updateManager()
			return 0
		}
	}
	r, _, _ := defProc.Call(hwnd, msg, w, l)
	return r
}
