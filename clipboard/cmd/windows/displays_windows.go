package main

import (
	"fmt"
	"sort"
	"syscall"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

type display struct {
	key     string
	primary bool
	bounds  desk.Bounds
}

func (m display) label(i int) string {
	name := fmt.Sprintf("屏幕 %d", i+1)
	if m.primary {
		name = "主屏"
	}
	return fmt.Sprintf("%s   %d × %d", name, m.bounds.Right-m.bounds.Left, m.bounds.Bottom-m.bounds.Top)
}

type monitorInfo struct {
	Size          uint32
	Monitor, Work rect
	Flags         uint32
	Device        [32]uint16
}

var edgeLabel = map[desk.Side]string{desk.Left: "左侧", desk.Right: "右侧", desk.Top: "上方", desk.Bottom: "下方"}

// EnumDisplayMonitors calls synchronously on the UI thread. Keep one callback
// for the application lifetime instead of leaking one thunk on every hot-plug.
var enumerated []display
var addDisplay = syscall.NewCallback(func(handle, _, _, _ uintptr) uintptr {
	var info monitorInfo
	info.Size = uint32(unsafe.Sizeof(info))
	ok, _, _ := user.NewProc("GetMonitorInfoW").Call(handle, uintptr(unsafe.Pointer(&info)))
	if ok != 0 {
		b := info.Monitor
		if b.right-b.left >= 64 && b.bottom-b.top >= 64 {
			enumerated = append(enumerated, display{key: syscall.UTF16ToString(info.Device[:]), primary: info.Flags&1 != 0,
				bounds: desk.Bounds{Left: int(b.left), Top: int(b.top), Right: int(b.right), Bottom: int(b.bottom)}})
		}
	}
	return 1
})

func (a *app) enumerateDisplays() {
	h := &a.hub
	enumerated = nil
	ok, _, _ := user.NewProc("EnumDisplayMonitors").Call(0, 0, addDisplay, 0)
	if ok == 0 {
		enumerated = nil
	}
	h.screens, enumerated = enumerated, nil
	sort.Slice(h.screens, func(i, j int) bool {
		l, r := h.screens[i], h.screens[j]
		if l.primary != r.primary {
			return l.primary
		}
		if l.bounds.Left != r.bounds.Left {
			return l.bounds.Left < r.bounds.Left
		}
		return l.bounds.Top < r.bounds.Top
	})
	h.selected, h.layout = 0, nil
	for i, m := range h.screens {
		h.layout = append(h.layout, m.bounds)
		if m.key == a.prefs.Display {
			h.selected = i
		}
	}
}

func (a *app) resetDisplays() {
	// An old index may now point to a different screen of the same size.
	if a.manager.link.sub == idScreen {
		a.manager.link = linkMenu{active: true, note: "显示器已变化，请重新选择"}
	}
	a.returnInput(true)
	a.leaveControl(nil)
	a.enumerateDisplays()
	a.restoreDuplex()
	a.advertise()
	a.render()
}

var layoutSides = [...]desk.Side{desk.Left, desk.Right, desk.Top, desk.Bottom}

func (a *app) chooseLayout(id uintptr) {
	h := &a.hub
	a.leaveControl(nil)
	a.returnInput(true)
	button := h.where
	var items []string
	if id == idScreen {
		button = h.screen
		for i, d := range h.screens {
			items = append(items, d.label(i)+"   "+d.key)
		}
	} else {
		for _, side := range layoutSides {
			items = append(items, "Mac 在"+edgeLabel[side])
		}
	}
	h.choosing = true
	idx := a.popup(button, items)
	h.choosing = false
	if !a.applyLayout(id, idx) {
		a.syncControl()
	}
	a.render()
}

func (a *app) applyLayout(id uintptr, idx int) bool {
	h := &a.hub
	if idx < 0 {
		return false
	}
	next := a.prefs
	switch id {
	case idScreen:
		if idx >= len(h.screens) {
			return false
		}
		next.Display = h.screens[idx].key
	case idSide:
		if idx >= len(layoutSides) {
			return false
		}
		next.Edge = string(layoutSides[idx])
	default:
		return false
	}
	a.leaveControl(nil)
	a.returnInput(true)
	if !a.persist(next) {
		return false
	}
	if id == idScreen {
		h.selected = idx
	}
	a.advertise()
	a.syncControl()
	return true
}

var (
	cursorPos  = user.NewProc("GetCursorPos")
	warpCursor = user.NewProc("SetCursorPos")
	foreground = user.NewProc("GetForegroundWindow")
	hasCapture = user.NewProc("GetCapture")
	mouseDown  = user.NewProc("GetAsyncKeyState")
)

func readPoint() (desk.Point, bool) {
	var pt struct{ x, y int32 }
	ok, _, _ := cursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	return desk.Point{X: int(pt.x), Y: int(pt.y)}, ok != 0
}
func warp(p desk.Point) bool {
	ok, _, _ := warpCursor.Call(uintptr(int32(p.X)), uintptr(int32(p.Y)))
	return ok != 0
}

func buttonsUp() bool {
	// Check only the five mouse buttons to avoid crossing during a local drag.
	for _, button := range []uintptr{1, 2, 4, 5, 6} {
		pressed, _, _ := mouseDown.Call(button)
		if pressed&0x8000 != 0 {
			return false
		}
	}
	return true
}

func fullScreen(b desk.Bounds) bool {
	hwnd, _, _ := foreground.Call()
	shellWindow, _, _ := user.NewProc("GetShellWindow").Call()
	if hwnd == 0 || hwnd == shellWindow {
		return false
	}
	var r rect
	ok, _, _ := user.NewProc("GetWindowRect").Call(hwnd, uintptr(unsafe.Pointer(&r)))
	if ok == 0 {
		return false
	}
	// A maximized desktop window has a caption. Do not block ordinary apps
	// on monitors with an auto-hidden taskbar.
	style, _, _ := user.NewProc("GetWindowLongW").Call(hwnd, ^uintptr(15)) // GWL_STYLE
	return style&0x00c00000 == 0 && int(r.left) <= b.Left && int(r.top) <= b.Top &&
		int(r.right) >= b.Right && int(r.bottom) >= b.Bottom
}

// Games with a hidden or suppressed cursor keep the full screen to
// themselves. We still respect existing mouse confinement in pointer.start.
func cursorVisible() bool {
	var c struct {
		Size, Flags uint32
		Cursor      uintptr
		X, Y        int32
	}
	c.Size = uint32(unsafe.Sizeof(c))
	ok, _, _ := user.NewProc("GetCursorInfo").Call(uintptr(unsafe.Pointer(&c)))
	return ok != 0 && c.Flags&3 == 1 && c.Cursor != 0
}
