package main

import (
	"syscall"
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

const (
	wmSideAction = 0x8004
	wmXDown      = 0x20b
	wmXUp        = 0x20c
)

// Only the two mouse thumb buttons are candidates. Other messages pass
// straight through without examining the packet. Never subscribe to keys.
type mouseHookPacket struct {
	_                  [2]int32
	data, flags, stamp uint32
	extra              uintptr
}

type sideTarget struct {
	window uintptr
	phase  int
	lease  uint64
}

type sideAction struct {
	target sideTarget
	action desk.SideAction
	button uint8
	at     time.Time
}

type sideButtons struct {
	hook, callback uintptr
	chord          desk.SideChord
	start          sideTarget
	queue          []sideAction
}

var (
	nextMouseHook = user.NewProc("CallNextHookEx")
	sendSideInput = user.NewProc("SendInput")
)

// Called by the GUI thread's normal message loop, even for global LL mouse
// callbacks. The hook is installed only for an active opted-in desktop pair.
func (a *app) syncSides(on bool) {
	s := &a.hub.sides
	if !on || !a.prefs.SideChord {
		if s.hook != 0 {
			user.NewProc("UnhookWindowsHookEx").Call(s.hook)
		}
		*s = sideButtons{callback: s.callback}
		return
	}
	if s.hook != 0 {
		return
	}
	if s.callback == 0 {
		s.callback = syscall.NewCallback(a.sideProc)
	}
	s.hook, _, _ = user.NewProc("SetWindowsHookExW").Call(14, s.callback, a.instance, 0)
}

func (a *app) currentSideTarget() sideTarget {
	window, _, _ := foreground.Call()
	return sideTarget{window, a.hub.phase, a.hub.lease.ID()}
}

func primaryButtonsUp() bool {
	for _, b := range [...]uintptr{1, 2, 4} {
		if pressed, _, _ := mouseDown.Call(b); pressed&0x8000 != 0 {
			return false
		}
	}
	return true
}

func (a *app) sideProc(code, msg uintptr, packet *mouseHookPacket) uintptr {
	// Ignore injected clicks, including our own deferred single-button clicks.
	if code == 0 && (msg == wmXDown || msg == wmXUp) && packet != nil && packet.flags&3 == 0 && a.hub.sides.hook != 0 {
		id := packet.data >> 16
		if (id == 1 || id == 2) && a.routeSide(time.Now(), uint8(id), msg == wmXDown) {
			return 1
		}
	}
	r, _, _ := nextMouseHook.Call(0, code, msg, uintptr(unsafe.Pointer(packet)))
	return r
}

// Keep window activation, network sends and deferred clicks out of the hook.
// Post only a wakeup. Message parameters can never request a click or switch.
func (a *app) routeSide(now time.Time, id uint8, down bool) bool {
	s := &a.hub.sides
	if !s.chord.Busy() && !down {
		return false
	}
	var target sideTarget
	if down && a.canControl() && primaryButtonsUp() {
		target = a.currentSideTarget()
	}
	action := s.observe(now, id, down, target)
	switch action {
	case desk.SidePass:
		return false
	case desk.SideClick, desk.SideSwitch:
		if len(s.queue) < 32 {
			s.queue = append(s.queue, sideAction{s.start, action, id, now})
			post.Call(a.hwnd, wmSideAction, 0, 0)
		}
	}
	return true
}

func (s *sideButtons) observe(now time.Time, id uint8, down bool, target sideTarget) desk.SideAction {
	if down && !s.chord.Busy() {
		s.start = target
	}
	return s.chord.Event(now, id, down, target.window != 0 && target == s.start)
}

func (a *app) dispatchSides(now time.Time) {
	s := &a.hub.sides
	// Drain before working so focus changes and reentrant messages never
	// run an action twice. Drop stale events after a pause or switch.
	queue := s.queue
	s.queue = nil
	for _, act := range queue {
		if now.Sub(act.at) < 500*time.Millisecond {
			a.performSide(act)
		}
	}
	if id := s.chord.Expire(now); id != 0 {
		a.performSide(sideAction{s.start, desk.SidePress, id, now})
	}
}

func (a *app) performSide(act sideAction) {
	h := &a.hub
	if h.sides.hook == 0 || !a.canControl() || act.target != a.currentSideTarget() {
		return
	}
	if act.action == desk.SideSwitch {
		if primaryButtonsUp() {
			a.toggleControl()
		}
		return
	}
	// Only restore the user's original single thumb click, never movement,
	// a key, another button, or an event intended for a different window.
	if act.button != 1 && act.button != 2 {
		return
	}
	click := act.action == desk.SideClick
	if h.phase == padLive && act.target.window == h.pad {
		a.padMouse(wmXDown, uintptr(act.button)<<16)
		if click {
			a.padMouse(wmXUp, uintptr(act.button)<<16)
		}
	} else if h.phase == padOff && act.target.window != 0 {
		restoreSide(act.button, click)
	}
}

// Win32 INPUT with a MOUSEINPUT union on x64/arm64. For a long hold the
// original physical up is delivered normally. A tap sends the pair together.
type sideMouseInput struct {
	kind, pad          uint32
	x, y               int32
	data, flags, stamp uint32
	extra              uintptr
}

func restoreSide(button uint8, click bool) {
	inputs := [2]sideMouseInput{{data: uint32(button), flags: 0x80}, {data: uint32(button), flags: 0x100}}
	n := uintptr(1)
	if click {
		n = 2
	}
	count, _, _ := sendSideInput.Call(n, uintptr(unsafe.Pointer(&inputs[0])), unsafe.Sizeof(inputs[0]))
	if click && count == 1 {
		sendSideInput.Call(1, uintptr(unsafe.Pointer(&inputs[1])), unsafe.Sizeof(inputs[1]))
	}
}
