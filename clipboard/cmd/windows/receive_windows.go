package main

import (
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/winmedia"
)

const receiveTimer = 15

type receiving struct {
	receiver    desk.Receiver
	inputStatus string
}

type rawDevice struct {
	Page, Usage uint16
	Flags       uint32
	Target      uintptr
}
type rawHeader struct {
	Type, Size uint32
	Device, WP uintptr
}

// During an accepted visit a real local action cancels forwarding. A mouse
// report is tested for idleness only. No input data is saved or forwarded.
func (a *app) localStopSignal(enable bool) bool {
	var flags uint32 = 1 // RIDEV_REMOVE requires a nil target
	var target uintptr
	if enable {
		flags = 0x100
		target = a.hwnd
	}
	devices := [2]rawDevice{{1, 2, flags, target}, {1, 6, flags, target}}
	ok, _, _ := user.NewProc("RegisterRawInputDevices").Call(uintptr(unsafe.Pointer(&devices[0])), 2, unsafe.Sizeof(devices[0]))
	return ok != 0
}

func (a *app) localActivity(handle uintptr) {
	if !a.hub.receiver.Running() {
		return
	}
	var hdr rawHeader
	n := uint32(unsafe.Sizeof(hdr))
	read, _, _ := user.NewProc("GetRawInputData").Call(handle, 0x10000005, uintptr(unsafe.Pointer(&hdr)), uintptr(unsafe.Pointer(&n)), unsafe.Sizeof(hdr)) // RID_HEADER only
	if read == unsafe.Sizeof(hdr) && hdr.Device == 0 {
		return
	}
	// High-polling mice may send idle reports. Do not end a visit merely
	// because such a device is connected. Never fetch a keyboard payload.
	if read == unsafe.Sizeof(hdr) && hdr.Type == 0 {
		var mouse struct {
			hdr             rawHeader
			flags, reserved uint16
			buttons         uint32
			rawButtons      uint32
			x, y            int32
			extra           uint32
		}
		n = uint32(unsafe.Sizeof(mouse))
		size, _, _ := readMouse.Call(handle, 0x10000003, uintptr(unsafe.Pointer(&mouse)), uintptr(unsafe.Pointer(&n)), unsafe.Sizeof(hdr))
		if size == unsafe.Sizeof(mouse) && idleMouseReport(mouse.flags, mouse.buttons, mouse.x, mouse.y) {
			return
		}
	}
	rep := a.hub.receiver.Stop(true)
	rep.Cause = "local"
	a.dispatchReverse(rep)
}

func idleMouseReport(flags uint16, buttons uint32, x, y int32) bool {
	return flags&1 == 0 && uint16(buttons) == 0 && x == 0 && y == 0
}

func (a *app) dispatchReverse(result desk.Reply) {
	h := &a.hub
	if result.Kind == "" {
		return
	}
	reply := map[string]any{"id": result.ID}
	if result.Kind == "rreturn" {
		a.hideReceiver()
		h.returned = time.Now()
		h.gate.Reset(h.returned)
		reply["pos"] = result.Pos
		if result.Revoke {
			switch result.Cause {
			case "heartbeat":
				h.inputStatus = "上次跨屏因心跳超时结束，指针已释放。"
			case "desktop":
				h.inputStatus = "上次跨屏因本机鼠标位置或桌面权限变化结束。"
			case "destination":
				h.inputStatus = "上次跨屏的目标窗口拒绝了输入。请用普通应用。"
			case "local":
				h.inputStatus = "上次跨屏由 Windows 本机键鼠接回。"
			default:
				h.inputStatus = "上次跨屏已由本机结束。"
			}
			reply["reason"] = result.Cause
		}
	}
	if !a.bridgeJSON(result.Kind, reply) && result.Kind != "rreturn" {
		a.returnInput(true)
		return
	}
	if result.Kind != "ralive" {
		a.render()
	}
}

func (a *app) hideReceiver() {
	a.localStopSignal(false)
	user.NewProc("KillTimer").Call(a.hwnd, receiveTimer)
}

func (a *app) returnInput(revoke bool) {
	if a.hub.receiver.Running() {
		a.dispatchReverse(a.hub.receiver.Stop(revoke))
	}
}

func (a *app) receiverCheck() {
	h := &a.hub
	if !h.receiver.Running() {
		return
	}
	if !a.duplexReady() {
		a.returnInput(true)
		return
	}
	a.dispatchReverse(h.receiver.Check(time.Now()))
}

// A simultaneous visit yields to an outbound Windows crossing. An already
// admitted visit blocks the Windows seam until its own release.
func (a *app) mayReceive(p desk.Packet) bool {
	h := &a.hub
	return a.duplexReady() && !h.requesting && !h.choosing && h.phase == padOff && h.receiver.ValidEntry(p, desk.Side(a.prefs.Edge))
}

func (a *app) reverseEvent(kind string, data []byte) {
	h := &a.hub
	p, valid := desk.ParsePacket(data)
	if !valid {
		a.returnInput(true)
		return
	}
	if kind != "renter" {
		if !a.duplexReady() {
			a.returnInput(true)
			return
		}
		a.dispatchReverse(h.receiver.Apply(kind, p, time.Now()))
		return
	}
	reject := func(reason string) { a.bridgeJSON("rreturn", map[string]any{"id": p.ID, "pos": 0.5, "reason": reason}) }
	side := desk.Side(a.prefs.Edge)
	if !a.mayReceive(p) || !buttonsUp() {
		reject("busy")
		return
	}
	b := h.layout[h.selected]
	h.inputStatus = ""
	timer, _, _ := user.NewProc("SetTimer").Call(a.hwnd, receiveTimer, 40, 0)
	if timer == 0 || !a.localStopSignal(true) {
		a.hideReceiver()
		reject("initialization")
		return
	}
	dst, err := winmedia.StartInput([4]int{b.Left, b.Top, b.Right, b.Bottom}, string(side), *p.Pos, a.hwnd)
	if err != nil {
		a.hideReceiver()
		reject("permission")
		h.inputStatus = err.Error()
		a.render()
		return
	}
	a.cancelMediaKey()
	dst.SetEdgeReturn(a.prefs.EdgeSwitch && p.EdgeReturn)
	a.dispatchReverse(h.receiver.Start(p, dst, time.Now()))
}
