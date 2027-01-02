package main

import (
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/link"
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
	// The keyboard follows foreground focus (NULL target, no INPUTSINK).
	// Keep ordinary WM_KEY*/WM_SYSKEY* delivery, but during this visit
	// Windows should not route registered application hotkeys elsewhere.
	// Both registrations have the same lifetime as the foreground pin.
	devices := [2]rawDevice{{Page: 1, Usage: 2, Target: hwnd}, {Page: 1, Usage: 6, Flags: 0x200}} // RIDEV_NOHOTKEYS
	if hwnd == 0 {
		devices[0].Flags, devices[1].Flags = 1, 1 // RIDEV_REMOVE, both targets NULL
	}
	ok, _, _ := registerMouse.Call(uintptr(unsafe.Pointer(&devices[0])), 2, unsafe.Sizeof(devices[0]))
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
	lastSent         time.Time
	wake             *time.Timer
	wakePending      bool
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
	if p.wake != nil {
		p.wake.Stop()
	}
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
	// The focus-only keyboard registration also produces WM_INPUT.
	// Never read its payload or forward it twice. Its layout is shorter
	// than RAWMOUSE and must not be mistaken for loss of the pointer.
	var hdr rawHeader
	n := uint32(unsafe.Sizeof(hdr))
	read, _, _ := readMouse.Call(handle, 0x10000005, uintptr(unsafe.Pointer(&hdr)), uintptr(unsafe.Pointer(&n)), unsafe.Sizeof(hdr)) // RID_HEADER
	if read != unsafe.Sizeof(hdr) || hdr.WP != 0 || hdr.Type > 1 {
		a.leaveControl(nil)
		return
	}
	if hdr.Type == 1 {
		return
	}
	var report mouseReport
	n = uint32(unsafe.Sizeof(report))
	count, _, _ := readMouse.Call(handle, 0x10000003, uintptr(unsafe.Pointer(&report)), uintptr(unsafe.Pointer(&n)), unsafe.Sizeof(report.header)) // RID_INPUT
	if count != unsafe.Sizeof(report) || report.header.Type != 0 || report.header.WP != 0 {
		a.leaveControl(nil)
		return
	}
	p := &h.pointer
	p.motion.Add(report.flags, report.dx, report.dy, p.primary, p.desktop)
	a.pointerMotion(time.Now(), false)
}

const wmMotionDue = 0x8005

// The only off-thread action is a wakeup carrying the lease identity. All
// state, foreground checks, movement and button ordering stay on the UI thread.
// This single-shot timer is armed only when a whole point is waiting. It
// makes the last movement independent of the slower control watchdog tick.
func (p *pointerSession) schedule(hwnd uintptr, lease uint64, delay time.Duration) {
	if p.wakePending {
		return
	}
	p.wakePending = true
	if p.wake == nil {
		p.wake = time.AfterFunc(delay, func() { post.Call(hwnd, wmMotionDue, uintptr(lease), 0) })
	} else {
		p.wake.Reset(delay)
	}
}

func (a *app) motionDue(lease uint64) {
	h := &a.hub
	if h.phase != padLive || !h.pointer.wakePending || h.lease.ID() != lease {
		return
	}
	h.pointer.wakePending = false
	if h.pointer.motion.Ready(a.dpi) && a.inputActive() {
		a.pointerMotion(time.Now(), false)
	}
}

// Called after inputActive on the GUI thread. Clicks, scrolls and keys form
// an ordering boundary. Deliver all earlier movement before that boundary.
func (a *app) pointerMotion(now time.Time, flush bool) bool {
	h := &a.hub
	if h.phase != padLive || h.pause.Paused() {
		return false
	}
	p := &h.pointer
	if !p.motion.Ready(a.dpi) {
		return true
	}
	a.cancelPaste()
	id := h.lease.ID()
	interval := time.Second / time.Duration(desk.MotionRate(a.prefs.MotionHz, a.state.FastMotion))
	if !flush {
		// If the sender is catching up, accumulate in place. Keep command
		// queue capacity available for key releases and the heartbeat.
		delay := interval - now.Sub(p.lastSent)
		if len(a.commands) >= 4 {
			// Check again as soon as the queue can drain without adding
			// another full interval to a nearly due sample.
			delay = max(delay, time.Millisecond)
		}
		if delay > 0 {
			p.schedule(a.hwnd, id, delay)
			return true
		}
	}
	for p.motion.Ready(a.dpi) {
		d := p.motion.Take(a.dpi)
		if !a.bridge("move", link.MoveJSON(id, int64(d.X), int64(d.Y))) {
			a.leaveControl(nil)
			return false
		}
		p.lastSent = now
		if !flush && p.motion.Ready(a.dpi) {
			p.schedule(a.hwnd, id, interval)
			break
		}
	}
	return true
}
