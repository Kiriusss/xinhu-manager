// Minimal native Win32 surface. Windows builds use only 64-bit targets.
package main

import (
	"syscall"
	"time"
	"unsafe"
)

const (
	title           = "心狐互联"
	panelWidth      = 760
	panelHeight     = 548
	className       = "Xinhu.Clipboard.Window.1"
	wmActivate      = 6
	wmCommand       = 0x111
	wmClose         = 0x10
	wmDestroy       = 2
	wmTimer         = 0x113
	wmTray          = 0x8001
	wmLink          = 0x8002
	wmSessionChange = 0x02b1
	wsTabStop       = 0x10000
	wsVisibleChild  = 0x50000000
	wsFrame         = 0x02ca0000 // caption, system menu, minimize, clip child controls
)

func str(s string) *uint16 {
	v, _ := syscall.UTF16PtrFromString(s)
	return v
}

var kernel = syscall.NewLazyDLL("kernel32.dll")

func systemPath(name string) string {
	var buf [32768]uint16
	n, _, _ := kernel.NewProc("GetSystemDirectoryW").Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if n == 0 || n >= uintptr(len(buf)) {
		panic("system directory unavailable")
	}
	return syscall.UTF16ToString(buf[:n]) + "\\" + name
}

func systemDLL(name string) *syscall.LazyDLL {
	return syscall.NewLazyDLL(systemPath(name))
}

var (
	user       = systemDLL("user32.dll")
	shell      = systemDLL("shell32.dll")
	gdi        = systemDLL("gdi32.dll")
	wts        = systemDLL("wtsapi32.dll")
	post       = user.NewProc("PostMessageW")
	send       = user.NewProc("SendMessageW")
	setText    = user.NewProc("SetWindowTextW")
	showWindow = user.NewProc("ShowWindow")

	createWindow = user.NewProc("CreateWindowExW")
	notify       = shell.NewProc("Shell_NotifyIconW")
	defProc      = user.NewProc("DefWindowProcW")
)

type windowClass struct {
	size, style                   uint32
	proc                          uintptr
	extraClass, extraWnd          int32
	instance, icon, cursor, brush uintptr
	menu, name                    *uint16
	smallIcon                     uintptr
}

type msg struct {
	hwnd    uintptr
	message uint32
	wp, lp  uintptr
	time    uint32
	x, y    int32
	private uint32
}

type notifyIcon struct {
	size                uint32
	hwnd                uintptr
	id, flags, callback uint32
	icon                uintptr
	tip                 [128]uint16
	state, mask         uint32
	info                [256]uint16
	timeout             uint32
	title               [64]uint16
	infoFlags           uint32
	guid                [16]byte
	balloon             uintptr
}

type rect struct{ left, top, right, bottom int32 }

func dialog(hwnd uintptr, message string, flags uintptr) uintptr {
	r, _, _ := user.NewProc("MessageBoxW").Call(hwnd, uintptr(unsafe.Pointer(str(message))), uintptr(unsafe.Pointer(str(title))), flags)
	return r
}

func text(hwnd uintptr, s string) {
	setText.Call(hwnd, uintptr(unsafe.Pointer(str(s))))
}

func input(hwnd uintptr) string {
	var buf [128]uint16
	user.NewProc("GetWindowTextW").Call(hwnd, uintptr(unsafe.Pointer(&buf)), uintptr(len(buf)))
	return syscall.UTF16ToString(buf[:])
}

func boolArg(b bool) uintptr {
	if b {
		return 1
	}
	return 0
}
func visible(hwnd uintptr, v bool) { showWindow.Call(hwnd, boolArg(v)*5) }

func check(hwnd uintptr, v bool) { send.Call(hwnd, 0xf1, boolArg(v), 0) }
func checked(hwnd uintptr) bool  { v, _, _ := send.Call(hwnd, 0xf0, 0, 0); return v == 1 }

func (a *app) px(n int) uintptr { return uintptr((n*a.dpi + 48) / 96) }
func (a *app) font(size, weight int) uintptr {
	h, _, _ := gdi.NewProc("CreateFontW").Call(-a.px(size), 0, 0, 0, uintptr(weight), 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(str("Microsoft YaHei UI"))))
	return h
}
func (a *app) icon(size int) uintptr {
	h, _, _ := user.NewProc("LoadImageW").Call(a.instance, 1, 1, a.px(size), a.px(size), 0x8000)
	if h == 0 {
		h, _, _ = user.NewProc("LoadIconW").Call(0, 32512)
	}
	return h
}

func (a *app) create() bool {
	a.instance, _, _ = kernel.NewProc("GetModuleHandleW").Call(0)
	a.dpi = 96
	if dpi := user.NewProc("GetDpiForSystem"); dpi.Find() == nil {
		if v, _, _ := dpi.Call(); v > 0 {
			a.dpi = int(v)
		}
	}
	a.trayIcon = a.icon(16)
	a.taskbarMsg, _, _ = user.NewProc("RegisterWindowMessageW").Call(uintptr(unsafe.Pointer(str("TaskbarCreated"))))
	cursor, _, _ := user.NewProc("LoadCursorW").Call(0, 32512)
	wc := windowClass{proc: syscall.NewCallback(a.wndProc), instance: a.instance, icon: a.icon(32), cursor: cursor, brush: 16, name: str(className), smallIcon: a.trayIcon}
	wc.size = uint32(unsafe.Sizeof(wc))
	if ok, _, _ := user.NewProc("RegisterClassExW").Call(uintptr(unsafe.Pointer(&wc))); ok == 0 {
		return false
	}
	var area rect
	user.NewProc("SystemParametersInfoW").Call(48, 0, uintptr(unsafe.Pointer(&area)), 0)
	rc := rect{right: int32(a.px(panelWidth)), bottom: int32(a.px(panelHeight))}
	user.NewProc("AdjustWindowRectEx").Call(uintptr(unsafe.Pointer(&rc)), wsFrame, 0, 0)
	w, h := rc.right-rc.left, rc.bottom-rc.top
	x := area.left + max(0, (area.right-area.left-w)/2)
	y := area.top + max(0, (area.bottom-area.top-h)/2)
	a.hwnd, _, _ = createWindow.Call(0, uintptr(unsafe.Pointer(wc.name)), uintptr(unsafe.Pointer(str(title))), wsFrame, uintptr(x), uintptr(y), uintptr(w), uintptr(h), 0, 0, a.instance, 0)
	if a.hwnd == 0 {
		return false
	}
	a.controls()
	ok, _, _ := wts.NewProc("WTSRegisterSessionNotification").Call(a.hwnd, 0)
	a.hub.sessionsOK = ok != 0
	return true
}

func (a *app) control(class, caption string, style, id uintptr, x, y, w, h int, font uintptr) uintptr {
	var ex uintptr
	if class == "EDIT" {
		ex = 0x200
	}
	hwnd, _, _ := createWindow.Call(ex, uintptr(unsafe.Pointer(str(class))), uintptr(unsafe.Pointer(str(caption))), wsVisibleChild|style, a.px(x), a.px(y), a.px(w), a.px(h), a.hwnd, id, a.instance, 0)
	if font != 0 {
		send.Call(hwnd, 0x30, font, 1)
	}
	return hwnd
}

func (a *app) tray(op uintptr, tip string) bool {
	n := notifyIcon{hwnd: a.hwnd, id: 1, flags: 7, callback: wmTray, icon: a.trayIcon}
	n.size = uint32(unsafe.Sizeof(n))
	u, _ := syscall.UTF16FromString(tip)
	copy(n.tip[:len(n.tip)-1], u)
	ok, _, _ := notify.Call(op, uintptr(unsafe.Pointer(&n)))
	return ok != 0
}
func (a *app) refreshTray() {
	tip := title + " · " + a.summary()
	if a.hub.receiver.Running() {
		tip += " · 跨屏 Mac → Windows"
	}
	if a.hub.phase == padLive {
		tip += " · 跨屏 Windows → Mac · " + a.hub.switchHint()
	}
	if summary := a.mediaSummary(); summary != "" {
		tip += " · " + summary
	}
	if a.inTray && a.tray(1, tip) {
		return
	}
	a.inTray = a.tray(0, tip)
	if !a.inTray {
		user.NewProc("SetTimer").Call(a.hwnd, 1, 5000, 0)
	} else {
		user.NewProc("KillTimer").Call(a.hwnd, 1)
		if a.awaitingTray {
			a.awaitingTray = false
			visible(a.hwnd, false)
		}
	}
}
func (a *app) open() {
	a.closeManager()
	a.awaitingTray = false
	showWindow.Call(a.hwnd, 9)
	user.NewProc("SetForegroundWindow").Call(a.hwnd)
	if a.canPair() {
		user.NewProc("SetFocus").Call(a.address)
	}
}
func (a *app) menu() {
	a.closeManager()
	pop, _, _ := user.NewProc("CreatePopupMenu").Call()
	if pop == 0 {
		return
	}
	defer user.NewProc("DestroyMenu").Call(pop)
	add := func(flags, id uintptr, label string) {
		user.NewProc("AppendMenuW").Call(pop, flags, id, uintptr(unsafe.Pointer(str(label))))
	}
	add(1, 0, a.summary())
	if a.hub.lastEdgeFailure != "" {
		add(1, 0, "最近一次触边未成功　"+a.hub.lastEdgeFailure)
	}
	if summary := a.mediaSummary(); summary != "" {
		add(1, 0, summary)
	}
	add(0, idOpen, "配对与设置")
	keyLabel, flags := "媒体侧键（Scroll Lock）", uintptr(0)
	if a.local.keyHook != 0 {
		flags = 8 // MF_CHECKED
	} else if a.prefs.MediaKey {
		keyLabel = "媒体侧键（未启用，点此重试）"
	}
	add(flags, idLocalMedia, keyLabel)
	if a.hasPair {
		add(0, idPause, a.pauseTitle())
		if a.canControl() {
			add(0, idControl, "切换屏幕")
		}
		if a.prefs.DuplexPair != "" || a.sharingAllowed() && a.hub.caps.Any() || a.hub.historyOn {
			add(0, idDisable, "关闭双向跨屏及本次共享")
		}
	}
	add(0x800, 0, "")
	add(0, idQuit, "退出心狐互联")
	var pt struct{ x, y int32 }
	user.NewProc("GetCursorPos").Call(uintptr(unsafe.Pointer(&pt)))
	user.NewProc("SetForegroundWindow").Call(a.hwnd)
	id, _, _ := user.NewProc("TrackPopupMenu").Call(pop, 0x102, uintptr(pt.x), uintptr(pt.y), 0, a.hwnd, 0)
	post.Call(a.hwnd, 0, 0, 0)
	if id == idLocalMedia {
		a.toggleMediaKey()
	} else if id != 0 {
		a.action(id)
	}
}

func (a *app) wndProc(hwnd, m, w, l uintptr) uintptr {
	switch m {
	case 0x14, 0x318: // WM_ERASEBKGND, WM_PRINTCLIENT
		if a.ui.ready {
			a.paintSettings(w)
			return 1
		}
		r, _, _ := defProc.Call(hwnd, m, w, l)
		return r
	case 0x138, 0x135: // WM_CTLCOLORSTATIC, WM_CTLCOLORBTN
		if a.ui.ready {
			return a.controlColors(w, l)
		}
		r, _, _ := defProc.Call(hwnd, m, w, l)
		return r
	case 0x15, 0x31a: // WM_SYSCOLORCHANGE, WM_THEMECHANGED
		if a.ui.ready {
			a.ui.updateColors()
			user.NewProc("RedrawWindow").Call(hwnd, 0, 0, 0x85) // children, invalidate, erase
		}
		r, _, _ := defProc.Call(hwnd, m, w, l)
		return r
	case wmActivate:
		if w&0xffff != 0 {
			a.awaitingTray = false
			a.returnInput(true)
			a.refreshLogin()
		}
		r, _, _ := defProc.Call(hwnd, m, w, l)
		return r
	case wmTray:
		switch l {
		case 0x202, 0x400, 0x401:
			if !smoothBarRunning() || !a.showManager() {
				a.open()
			}
		case 0x205, 0x7b:
			a.menu()
		}
	case wmManagerReady:
		a.finishManagerRead()
	case wmCommand:
		if w>>16 == 0 {
			a.action(w & 0xffff)
		}
	case wmLink:
		select {
		case e := <-a.events:
			a.handle(e)
		default:
		}
	case wmSessionChange:
		switch w {
		case 7:
			a.desktopLocked = true
		case 8:
			a.desktopLocked = false
		case 2, 4, 6:
			a.detached = true
		case 1, 3:
			a.detached = false
		}
		a.interrupt(a.desktopLocked || a.detached, a.suspended)
	case wmDropFiles:
		a.drop(w)
	case 0x31d: // WM_CLIPBOARDUPDATE
		if a.board != nil {
			a.board.Notify()
		}
	case wmMedia:
		a.finishMedia()
	case wmMotionDue:
		a.motionDue(uint64(w))
	case wmSideAction:
		a.dispatchSides(time.Now())
	case wmLocalMedia:
		a.dispatchMediaKey()
	case wmIndicatorReady:
		a.finishIndicator()
	case wmHotKey:
		if a.hub.switchKey(w) {
			a.toggleControl()
		}
	case 0x7e: // WM_DISPLAYCHANGE
		if a.hwnd != 0 {
			a.closeManager()
			a.clearIndicator()
			a.resetDisplays()
		}
	case 0x218: // WM_POWERBROADCAST
		switch w {
		case 4:
			a.interrupt(a.locked, true)
		case 7, 18:
			a.interrupt(a.locked, false)
		}
		return 1
	case 0xff: // WM_INPUT, local presence only
		a.localActivity(l)
		defProc.Call(hwnd, m, w, l)
		return 0
	case wmTimer:
		if w == indicatorTimer {
			a.tickIndicator(time.Now())
		}
		if w == localMediaTimer && a.local.keyHook != 0 {
			now := time.Now()
			a.scheduleMediaKey(now, a.local.key.Due(now))
		}
		if w == receiveTimer {
			a.receiverCheck()
		}
		if w == controlTimer {
			a.tickControl()
		}
		if w == 1 {
			a.refreshTray()
		}
	case wmClose:
		if !a.inTray {
			a.refreshTray()
		}
		if a.inTray {
			visible(hwnd, false)
		} else {
			showWindow.Call(hwnd, 6)
		}
	case wmDestroy:
		a.closeManager()
		a.stopMediaKey()
		a.resetHub()
		a.stopBoard()
		a.cancel()
		wts.NewProc("WTSUnRegisterSessionNotification").Call(hwnd)
		a.tray(2, "")
		user.NewProc("PostQuitMessage").Call(0)
	default:
		if m != 0 && m == a.taskbarMsg {
			a.inTray = false
			a.refreshTray()
			return 0
		}
		r, _, _ := defProc.Call(hwnd, m, w, l)
		return r
	}
	return 0
}

func (a *app) loop() {
	get := user.NewProc("GetMessageW")
	dialogMessage := user.NewProc("IsDialogMessageW")
	translate := user.NewProc("TranslateMessage")
	dispatch := user.NewProc("DispatchMessageW")
	var m msg
	for {
		r, _, _ := get.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			return
		}
		if m.hwnd == a.manager.hwnd && a.manager.hwnd != 0 {
			// Keep keyboard navigation local to the tray popup.
			dispatch.Call(uintptr(unsafe.Pointer(&m)))
			continue
		}
		if m.hwnd == a.hwnd && m.message == wmHotKey {
			// The tray window may be hidden. Deliver the registered switch
			// before dialog navigation, irrespective of which pad has focus.
			dispatch.Call(uintptr(unsafe.Pointer(&m)))
			continue
		}
		if m.hwnd == a.hub.pad && a.hub.pad != 0 {
			// Only messages actually addressed to our visible, foreground
			// control window are eligible. Local media events never enter it.
			dispatch.Call(uintptr(unsafe.Pointer(&m)))
			continue
		}
		if m.message == 0x100 && m.wp == 13 {
			focus, _, _ := padFocus.Call()
			if focus == a.address {
				a.action(idPair)
				continue
			}
		}
		if handled, _, _ := dialogMessage.Call(a.hwnd, uintptr(unsafe.Pointer(&m))); handled == 0 {
			translate.Call(uintptr(unsafe.Pointer(&m)))
			dispatch.Call(uintptr(unsafe.Pointer(&m)))
		}
	}
}
