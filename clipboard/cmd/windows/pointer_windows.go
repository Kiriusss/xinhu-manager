package main

import (
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

// RAWINPUTHEADER followed by RAWMOUSE. Buttons and wheel remain on the
// foreground window's normal message path so each tick is sent only once.
type mouseReport struct {
	header rawHeader
	flags  uint16
	_      uint16
	_      [2]uint32
	dx, dy int32
	_      uint32
}

var (
	queryClip     = user.NewProc("GetClipCursor")
	setClip       = user.NewProc("ClipCursor")
	registerMouse = user.NewProc("RegisterRawInputDevices")
	readMouse     = user.NewProc("GetRawInputData")
)

type pointerDevice interface {
	mouse(uintptr) bool
	clip() (rect, bool)
	set(*rect) bool
}

type systemPointer struct{}

func (systemPointer) mouse(hwnd uintptr) bool {
	// No INPUTSINK and no keyboard registration. The receiver separately
	// subscribes to presence only after this foreground session has ended.
	device := rawDevice{Page: 1, Usage: 2, Target: hwnd}
	if hwnd == 0 {
		device.Flags = 1
	} // RIDEV_REMOVE
	ok, _, _ := registerMouse.Call(uintptr(unsafe.Pointer(&device)), 1, unsafe.Sizeof(device))
	return ok != 0
}

func (systemPointer) clip() (rect, bool) {
	var r rect
	ok, _, _ := queryClip.Call(uintptr(unsafe.Pointer(&r)))
	return r, ok != 0
}

func (systemPointer) set(r *rect) bool {
	ok, _, _ := setClip.Call(uintptr(unsafe.Pointer(r)))
	return ok != 0
}

type pointerSession struct {
	device           pointerDevice
	area             rect
	desktop, primary desk.Bounds
	pinned           bool
	motion           desk.Motion
}

// Never borrow another program's confinement. The only prior state accepted
// is a free pointer on the entire virtual desktop. Release only our own pin.
func (p *pointerSession) start(d pointerDevice, pad uintptr, screens []desk.Bounds, anchor desk.Point) bool {
	if p.device != nil || len(screens) == 0 || pad == 0 {
		return false
	}
	desktop := screens[0]
	for _, b := range screens[1:] {
		desktop.Left = min(desktop.Left, b.Left)
		desktop.Top = min(desktop.Top, b.Top)
		desktop.Right = max(desktop.Right, b.Right)
		desktop.Bottom = max(desktop.Bottom, b.Bottom)
	}
	full := rect{int32(desktop.Left), int32(desktop.Top), int32(desktop.Right), int32(desktop.Bottom)}
	if current, ok := d.clip(); !ok || current != full || !desktop.Contains(anchor) || !d.mouse(pad) {
		return false
	}
	p.device, p.primary, p.desktop = d, screens[0], desktop
	x, y := int32(anchor.X), int32(anchor.Y)
	p.area = rect{x, y, x + 1, y + 1}
	// ClipCursor moves a pointer already outside this pixel into it. There
	// are no further cursor warps during the visit, even on a fast mouse.
	if current, ok := d.clip(); !ok || current != full || !d.set(&p.area) {
		return false
	}
	p.pinned = true
	return p.ownsPin()
}

func (p *pointerSession) ownsPin() bool {
	if !p.pinned {
		return false
	}
	r, ok := p.device.clip()
	return ok && r == p.area
}

// Return whether restoring our saved point is still appropriate. If the
// foreground has acquired a different clip, never move its pointer.
func (p *pointerSession) stop() bool {
	if p.device == nil {
		return false
	}
	restore := false
	if p.pinned {
		if current, ok := p.device.clip(); !ok || current == p.area {
			restore = p.device.set(nil)
		} else {
			restore = current == (rect{int32(p.desktop.Left), int32(p.desktop.Top), int32(p.desktop.Right), int32(p.desktop.Bottom)})
		}
	}
	p.device.mouse(0)
	*p = pointerSession{}
	return restore
}

func (a *app) relativeMouse(handle uintptr) {
	h := &a.hub
	if !a.inputActive() {
		return
	}
	var report mouseReport
	n := uint32(unsafe.Sizeof(report))
	count, _, _ := readMouse.Call(handle, 0x10000003, uintptr(unsafe.Pointer(&report)), uintptr(unsafe.Pointer(&n)), unsafe.Sizeof(report.header)) // RID_INPUT
	if count != unsafe.Sizeof(report) || report.header.Type != 0 || report.header.WP != 0 {
		a.leaveControl(nil)
		return
	}
	p := &h.pointer
	p.motion.Add(report.flags, report.dx, report.dy, p.primary, p.desktop)
	a.pointerMotion(time.Now())
}

func (a *app) pointerMotion(now time.Time) {
	h := &a.hub
	if h.phase != padLive || now.Sub(h.motionAt) < 8*time.Millisecond {
		return
	}
	d := h.pointer.motion.Take(a.dpi)
	if d.X != 0 || d.Y != 0 {
		h.motionAt = now
		a.cancelPaste()
		a.deliverInput("move", map[string]any{"x": d.X, "y": d.Y})
	}
}
