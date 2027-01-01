package main

import (
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

func (h *padControl) clearInput() {
	if h.pointer.wake != nil {
		h.pointer.wake.Stop()
	}
	h.pointer.wakePending = false
	h.pointer.motion, h.pointer.lastSent = desk.Motion{}, time.Time{}
	h.wheel = desk.WheelScale{}
	h.pressed, h.buttons = [256]bool{}, [5]bool{}
	h.pasteSeq, h.pasteDeadline = 0, time.Time{}
	// Invalidate deferred thumb clicks without leaking the releases of
	// an already consumed pair to a different desktop.
	h.sides.queue = nil
	h.sides.start = sideTarget{}
}

func (a *app) gateHold(gate uint64) bool {
	return a.bridgeJSON("hold", map[string]uint64{"id": a.hub.lease.ID(), "gate": gate})
}

// Called only after validating the accepted lease, focus, capture and pin.
// Report a change to the guide line only on a new pause or resume request.
func (a *app) receiveGate(gate uint64) bool {
	h := &a.hub
	wasResuming := h.pause.Resuming()
	if h.pause.Observe(gate) {
		h.clearInput()
		if a.gateHold(gate) {
			return true
		}
		a.leaveControl(nil)
		return false
	}
	return wasResuming != h.pause.Resuming()
}

// Called on the foreground pad's watchdog tick. GetKeyboardState is local
// to this message queue. Use only the aggregate down bit, never retain key
// identities. Lock toggles are not held keys.
func padIdle() bool {
	var keys [256]byte
	if ok, _, _ := user.NewProc("GetKeyboardState").Call(uintptr(unsafe.Pointer(&keys))); ok == 0 {
		return false
	}
	for _, state := range keys {
		if state&0x80 != 0 {
			return false
		}
	}
	queued, _, _ := user.NewProc("GetQueueStatus").Call(0x407) // key, mouse and raw input
	return queued>>16 == 0 && buttonsUp()
}

func (a *app) checkResume(now time.Time) {
	h := &a.hub
	if !h.pause.Resuming() {
		return
	}
	idle := padIdle() && len(h.sides.queue) == 0 && !h.sides.chord.BlocksEdge(now)
	if !h.pause.TryResume(now, idle, a.gateHold) {
		a.leaveControl(nil)
	} else if !h.pause.Paused() {
		a.renderHub(false)
	}
}

// RIDEV_NOHOTKEYS can suppress our own WM_HOTKEY. Check the foreground
// message's modifiers only for a registered return key. Do not rebuild the
// forwarded key state during authentication.
func (h *padControl) pausedReturn(key uintptr) bool {
	if !(h.hotkey && key == 0xc0 || h.quick.id != 0 && key == h.quick.vk) {
		return false
	}
	var mods uintptr
	state := user.NewProc("GetKeyState")
	for i, vk := range [...]uintptr{0x12, 0x11, 0x10, 0x5b, 0x5c} {
		if down, _, _ := state.Call(vk); down&0x8000 != 0 {
			mods |= 1 << min(i, 3)
		}
	}
	return h.matchesSwitch(key, mods)
}
