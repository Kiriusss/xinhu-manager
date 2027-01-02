package main

import (
	"encoding/json"
	"syscall"
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/winclip"
)

const (
	switchHotkey = 13
	controlTimer = 14
	padSize      = 8
	wsExLayered  = 0x00080000
	lwaAlpha     = 0x02
)

const (
	padOff = iota
	padOffer
	padPending
	padLive
)

type padControl struct {
	lastEdgeFailure                    string
	sides                              sideButtons
	pad, prior                         uintptr
	screens                            []display
	layout                             []desk.Bounds
	selected                           int
	allowed, hotkey, choosing          bool
	escapeKey                          bool
	shortcutButton, wheelButton        uintptr
	rateButton                         uintptr
	wheel                              desk.WheelScale
	quick                              quickKey
	gate                               desk.Gate
	fromEdge, hoverRetry, focusRetried bool
	lastRetry                          time.Time
	lease                              desk.Lease
	pause                              desk.SecurePause
	phase                              int
	pos                                float64
	restore                            desk.Point
	pointer                            pointerSession
	offered, returned                  time.Time
	pressed                            [256]bool
	buttons                            [5]bool
	pasteSeq                           uint32
	pasteDeadline                      time.Time
}

func (a *app) initPad() {
	cursor, _, _ := user.NewProc("LoadCursorW").Call(0, 32512)
	wc := windowClass{proc: syscall.NewCallback(a.padProc), instance: a.instance, icon: a.icon(32), cursor: cursor, brush: 16, name: str("Xinhu.Control.Pad"), smallIcon: a.trayIcon} // COLOR_BTNFACE + 1
	wc.size = uint32(unsafe.Sizeof(wc))
	if ok, _, _ := user.NewProc("RegisterClassExW").Call(uintptr(unsafe.Pointer(&wc))); ok == 0 {
		return
	}
	h := &a.hub
	// The pad still needs normal foreground focus. Only show it on a switch.
	h.pad, _, _ = createWindow.Call(0x88|wsExLayered, uintptr(unsafe.Pointer(wc.name)), uintptr(unsafe.Pointer(str("心狐互联 · 双向跨屏"))),
		0x80000000, 0, 0, a.px(padSize), a.px(padSize), 0, 0, a.instance, 0)
	if h.pad == 0 {
		return
	}
	// Apply the smallest nonzero opacity before the first show. Zero alpha
	// or WS_EX_TRANSPARENT would pass mouse events to the window underneath.
	if ok, _, _ := user.NewProc("SetLayeredWindowAttributes").Call(h.pad, 0, 1, lwaAlpha); ok == 0 {
		user.NewProc("DestroyWindow").Call(h.pad)
		h.pad = 0
		return
	}
	// Only the controller uses physical keys. The destination uses its own IME.
	systemDLL("imm32.dll").NewProc("ImmAssociateContext").Call(h.pad, 0)
}

func (a *app) duplexReady() bool {
	h := &a.hub
	return a.sharingAllowed() && a.prefs.DuplexPair != "" && a.prefs.DuplexPair == a.state.PairID && h.caps.DuplexReady(h.allowed) && h.pad != 0 && len(h.layout) > 0
}

func (a *app) canControl() bool {
	h := &a.hub
	return a.duplexReady() && !h.receiver.Running() && !h.choosing && !h.requesting
}

// When both mouse gestures are off, there is no idle mouse polling. A
// shortcut still starts the normal focus, input and heartbeat timer.
func (a *app) needsControlTimer() bool {
	return a.prefs.EdgeSwitch || a.prefs.SideChord || a.hub.phase != padOff
}
func (a *app) updateControlTimer() bool {
	if !a.needsControlTimer() {
		user.NewProc("KillTimer").Call(a.hwnd, controlTimer)
		return true
	}
	timer, _, _ := user.NewProc("SetTimer").Call(a.hwnd, controlTimer, 16, 0)
	return timer != 0
}
func (a *app) syncControl() {
	h := &a.hub
	if !h.caps.Input {
		h.allowed = false
	}
	if !a.duplexReady() {
		h.escapeKey = false
		a.syncSides(false)
		a.returnInput(false)
		a.leaveControl(nil)
		h.gate = desk.Gate{}
		h.lastEdgeFailure = ""
		user.NewProc("KillTimer").Call(a.hwnd, controlTimer)
		h.quick.unregister(a.hwnd)
		if h.hotkey {
			user.NewProc("UnregisterHotKey").Call(a.hwnd, switchHotkey)
			h.hotkey = false
		}
		return
	}
	if !a.updateControlTimer() {
		h.caps.SetDuplex(false)
		a.syncControl()
		return
	}
	a.syncSides(true)
	if h.quick.id == 0 {
		h.quick = lookupShortcut(a.prefs.Shortcut)
		if !h.quick.register(a.hwnd) {
			h.quick = quickKey{}
		}
	}
	if !h.hotkey {
		ok, _, _ := user.NewProc("RegisterHotKey").Call(a.hwnd, switchHotkey, 0x4002, 0xc0) // MOD_NOREPEAT | MOD_CONTROL, VK_OEM_3
		h.hotkey = ok != 0
	}
}

func (a *app) toggleControl() {
	h := &a.hub
	if h.receiver.Running() {
		a.returnInput(false)
		return
	}
	if time.Since(h.returned) < 300*time.Millisecond {
		return
	}
	if a.canControl() && h.canPromote() {
		// A registered shortcut supersedes an unfinished edge switch. Keep
		// the foreground marker and prior window, but close the old lease
		// first. A delayed accept for that lease cannot start the new visit.
		id := h.promote(time.Now())
		if id != 0 && !a.bridgeJSON("leave", map[string]any{"id": id}) {
			a.leaveControl(nil)
			return
		}
		user.NewProc("SetForegroundWindow").Call(h.pad)
		a.beginControl()
		return
	}
	if a.hub.phase != padOff {
		a.leaveControl(nil)
		return
	}
	if !a.canControl() {
		return
	}
	p, ok := readPoint()
	if ok {
		a.offerControl(p, 0.5, false)
	}
}

func (h *padControl) canPromote() bool {
	return h.phase == padOffer || (h.phase == padPending && h.fromEdge)
}

func (h *padControl) promote(now time.Time) uint64 {
	if !h.canPromote() {
		return 0
	}
	var stale uint64
	if h.phase == padPending {
		stale = h.lease.ID()
		h.lease.Close()
	}
	h.phase, h.offered = padOffer, now
	h.fromEdge, h.hoverRetry, h.focusRetried = false, false, false
	return stale
}

func (a *app) offerControl(restore desk.Point, pos float64, fromEdge bool) {
	h := &a.hub
	if h.phase != padOff || !a.canControl() || (fromEdge && !a.prefs.EdgeSwitch) {
		return
	}
	h.phase, h.pos, h.restore, h.offered = padOffer, pos, restore, time.Now()
	h.fromEdge, h.hoverRetry, h.focusRetried, h.lastRetry = fromEdge, false, false, time.Time{}
	b := h.layout[h.selected]
	h.inputStatus = ""
	if !a.updateControlTimer() {
		a.failOffer("无法启动跨屏计时器")
		h.inputStatus = "无法启动跨屏计时器，请重新打开程序。"
		a.render()
		return
	}
	h.prior, _, _ = foreground.Call()
	// Keep the full hit target under the pointer for hover and wheel routing.
	box := b.Marker(desk.Side(a.prefs.Edge).Anchor(b, pos), int(a.px(padSize)))
	// Never send anything until Windows grants focus. If the initial
	// request fails, actual mouse messages on the marker let us retry.
	if ok, _, _ := user.NewProc("SetWindowPos").Call(h.pad, ^uintptr(0), uintptr(int32(box.Left)), uintptr(int32(box.Top)), 0, 0, 0x51); ok == 0 {
		a.failOffer("窗口未显示")
		return
	}
	if h.phase == padOffer {
		user.NewProc("SetForegroundWindow").Call(h.pad)
		a.beginControl()
	}
}

// Only retry after Windows routed a mouse move to our marker, while the
// original window remains foreground. A different window wins immediately.
// No synthetic click, keyboard hook or cross-thread input attachment.
func (h *padControl) retryHover(now time.Time, current uintptr) bool {
	if h.phase != padOffer || !h.fromEdge || !h.hoverRetry || current == 0 || current != h.prior ||
		now.Sub(h.offered) < 30*time.Millisecond || now.Sub(h.offered) >= 1200*time.Millisecond ||
		now.Sub(h.lastRetry) < 100*time.Millisecond {
		return false
	}
	h.hoverRetry = false
	h.lastRetry = now
	return true
}
func (a *app) checkOffer(now time.Time) {
	h := &a.hub
	if h.fromEdge {
		p, ok := readPoint()
		b := h.layout[h.selected]
		side := desk.Side(a.prefs.Edge)
		pos, edge := side.StillAtSeam(b, h.layout, p)
		current, _, _ := foreground.Call()
		if !ok || !edge || (current != 0 && current != h.prior && current != h.pad) {
			a.interruptOffer()
			if ok && !edge {
				h.gate = desk.Gate{}
			}
			return
		}
		// A diagonal push may have already left the small marker by the
		// time Windows routes the next mouse event. Keep it under the
		// pointer only while the same exposed seam is still being used.
		size := int(a.px(padSize))
		if current == h.prior && current != 0 && !b.Marker(side.Anchor(b, h.pos), size).Contains(p) && buttonsUp() {
			box := b.Marker(side.Anchor(b, pos), size)
			if ok, _, _ := user.NewProc("SetWindowPos").Call(h.pad, ^uintptr(0), uintptr(int32(box.Left)), uintptr(int32(box.Top)), 0, 0, 0x11); ok != 0 && h.phase == padOffer {
				h.pos = pos
				h.restore = p
			}
		}
		if buttonsUp() && h.retryHover(now, current) {
			user.NewProc("SetForegroundWindow").Call(h.pad)
		}
	}
	if h.phase != padOffer {
		return
	}
	if now.Sub(h.offered) >= 1200*time.Millisecond {
		reason := "上次切换未获得焦点。"
		if !buttonsUp() {
			reason = "切屏前请先松开鼠标按键。"
		}
		a.failOffer("等待焦点超时")
		h.inputStatus = reason + h.switchHint()
		a.render()
		return
	}
	a.beginControl()
}

// Reuse the resolved entry points on every raw report. The focus and
// visibility values themselves must always be read fresh.
var (
	padFocus   = user.NewProc("GetFocus")
	padVisible = user.NewProc("IsWindowVisible")
)

func (a *app) focused() bool {
	hwnd, _, _ := foreground.Call()
	focus, _, _ := padFocus.Call()
	if a.hub.pad == 0 || hwnd != a.hub.pad || focus != a.hub.pad {
		return false
	}
	shown, _, _ := padVisible.Call(a.hub.pad)
	return shown != 0
}

func (a *app) beginControl() {
	h := &a.hub
	if h.phase != padOffer || !a.canControl() || !primaryButtonsUp() || (!h.sides.chord.Paired() && !buttonsUp()) {
		return
	}
	if !h.focusRetried && !a.focused() {
		// Activation and keyboard focus can be delivered separately.
		// Repair only our own foreground window, never another application.
		if current, _, _ := foreground.Call(); current == h.pad && h.pad != 0 {
			h.focusRetried = true
			user.NewProc("SetFocus").Call(h.pad)
		}
	}
	if h.phase != padOffer || !a.focused() {
		return
	}
	a.cancelMediaKey()
	h.phase = padPending
	id := h.lease.Open(time.Now())
	if !a.bridgeJSON("enter", h.entryPacket(id, a.prefs.Edge, a.prefs.EdgeSwitch)) {
		a.failOffer("请求未发出")
	}
}

// Only an explicit switch requests a centered landing. Prior peers ignore
// the optional field and keep their default edge location.
func (h *padControl) entryPacket(id uint64, edge string, edgeSwitch bool) map[string]any {
	return map[string]any{"id": id, "edge": edge, "pos": h.pos, "center": !h.fromEdge, "edgeReturn": edgeSwitch, "motion": true}
}

func (a *app) controlReply(kind string, data []byte) {
	h := &a.hub
	var msg struct {
		ID   uint64   `json:"id"`
		Pos  *float64 `json:"pos"`
		Gate uint64   `json:"gate"`
	}
	if json.Unmarshal(data, &msg) != nil || h.phase < padPending || msg.ID != h.lease.ID() {
		return
	}
	now := time.Now()
	if !a.canControl() || !a.focused() || !h.lease.Live(now) {
		a.failOffer("确认前失焦或超时")
		return
	}
	if kind == "return" {
		if h.phase != padPending {
			a.leaveControl(msg.Pos)
		} else {
			a.failOffer("Mac 未接受")
			h.inputStatus = "Mac 暂未接受切屏，请检查安全输入和目标屏幕。"
			a.render()
		}
		return
	}
	if kind == "alive" {
		if h.phase != padLive || !h.lease.Confirm(msg.ID, now, false) {
			return
		}
		if msg.Gate != 0 && h.caps.SecurePause && a.visitActive() && a.receiveGate(msg.Gate) {
			a.renderHub(false)
		}
		return
	}
	if kind != "accept" || !h.lease.Confirm(msg.ID, now, true) {
		return
	}
	if h.phase != padPending {
		return
	}
	// Only an accepted foreground visit can put the local mouse in
	// relative mode. Wheel routing by hit test stays on the edge marker.
	b := h.layout[h.selected]
	box := b.Marker(desk.Side(a.prefs.Edge).Anchor(b, h.pos), int(a.px(padSize)))
	user.NewProc("SetCapture").Call(h.pad)
	capture, _, _ := hasCapture.Call()
	if h.phase != padPending || capture != h.pad || !a.focused() || !a.canControl() || !h.lease.Active(time.Now()) {
		a.interruptOffer()
		return
	}
	if !h.pointer.start(systemPointer{}, h.pad, h.layout, box.Center()) {
		a.failOffer("鼠标固定失败")
		h.inputStatus = "Windows 暂时限制了鼠标移动，请离开独占鼠标的应用后再试。"
		a.render()
		return
	}
	h.phase = padLive
	user.NewProc("SetCursor").Call(0)
	if !a.inputActive() {
		return
	}
	a.renderHub(false)
	a.refreshTray()
}

// Only unsuccessful edge offers are eligible for bounded retries. Explicit
// switches, loss of permission and completed visits stay latched.
func (a *app) interruptOffer() {
	h := &a.hub
	interrupted := h.fromEdge && (h.phase == padOffer || h.phase == padPending) && a.canControl()
	a.leaveControl(nil)
	if interrupted && a.canControl() && h.phase == padOff {
		h.gate.WaitForMotion(time.Now())
	}
}
func (a *app) failOffer(reason string) {
	h := &a.hub
	retry := h.fromEdge && (h.phase == padOffer || h.phase == padPending) && a.canControl()
	if retry {
		h.lastEdgeFailure = time.Now().Format("15:04:05") + "  " + reason
	}
	a.endControl(nil, retry)
}
func (a *app) leaveControl(pos *float64) { a.endControl(pos, false) }
func (a *app) endControl(pos *float64, retry bool) {
	h := &a.hub
	if h.phase == padOff {
		return
	}
	active := h.phase >= padPending
	prior := h.prior
	h.prior = 0
	h.phase = padOff
	if !a.needsControlTimer() {
		user.NewProc("KillTimer").Call(a.hwnd, controlTimer)
	}
	restore := h.pointer.stop()
	if active {
		a.bridgeJSON("leave", map[string]any{"id": h.lease.ID()})
	}
	h.lease.Close()
	if retry {
		h.gate.Failed(time.Now())
	} else {
		h.gate.Reset(time.Now())
	}
	h.clearInput()
	h.pause = desk.SecurePause{}
	if capture, _, _ := hasCapture.Call(); capture == h.pad {
		user.NewProc("ReleaseCapture").Call()
	}
	if restore {
		p := h.restore
		if h.selected >= 0 && h.selected < len(h.layout) {
			b, side := h.layout[h.selected], desk.Side(a.prefs.Edge)
			if pos != nil && a.prefs.EdgeSwitch {
				p = side.Restore(b, *pos)
			} else if where, edge := side.Seam(b, h.layout, p); edge && a.prefs.EdgeSwitch {
				p = side.Restore(b, where)
			}
			if warp(p) && a.prefs.EdgeSwitch {
				if actual, ok := readPoint(); ok {
					h.gate.AfterWarp(time.Now(), side, b, h.layout, actual)
				}
			}
		}
	}
	if active {
		cursor, _, _ := user.NewProc("LoadCursorW").Call(0, 32512)
		user.NewProc("SetCursor").Call(cursor)
	}
	// Restore only the window from which this crossing began, and only
	// while the pad still owns focus. Never displace a newer user choice.
	if prior != 0 && prior != h.pad && a.focused() {
		shown, _, _ := padVisible.Call(prior)
		iconic, _, _ := user.NewProc("IsIconic").Call(prior)
		if shown != 0 && iconic == 0 {
			user.NewProc("SetForegroundWindow").Call(prior)
		}
	}
	visible(h.pad, false)
	a.renderHub(a.canPair() || a.state.Status == "pairing" || a.state.Status == "confirm")
	a.refreshTray()
}

func (a *app) tickControl() {
	h := &a.hub
	if h.sides.hook != 0 {
		a.dispatchSides(time.Now())
	}
	if !a.canControl() {
		a.leaveControl(nil)
		return
	}
	now := time.Now()
	switch h.phase {
	case padOff:
		// A hotkey-only desktop must not sample, arm or activate at the seam.
		if !a.prefs.EdgeSwitch {
			return
		}
		p, ok := readPoint()
		b := h.layout[h.selected]
		pos, edge := desk.Side(a.prefs.Edge).Seam(b, h.layout, p)
		if !ok || !edge {
			h.gate.Cross(now, false, false)
			return
		}
		h.gate.EdgeMotion(p)
		safe := buttonsUp() && !h.sides.chord.BlocksEdge(now)
		var ready bool
		if fullScreen(b) {
			ready = h.gate.CrossWithDwell(now, true, safe && cursorVisible(), 220*time.Millisecond)
		} else {
			ready = h.gate.Cross(now, true, safe)
		}
		if ready {
			a.offerControl(p, pos, true)
		}
	case padOffer:
		a.checkOffer(now)
	case padPending, padLive:
		if !h.lease.Live(now) || !a.focused() {
			pending := h.phase == padPending
			a.failOffer("确认前失焦或超时")
			if pending {
				h.inputStatus = "上次切换在确认前超时或失去焦点。" + h.switchHint()
				a.render()
			}
			return
		}
		if h.phase == padPending {
			return
		}
		if !a.keepVisit() {
			return
		}
		if h.pause.Paused() {
			a.checkResume(now)
			return
		}
		if a.pointerMotion(now, false) {
			a.tryPaste(now)
		}
	}
}

func (a *app) visitActive() bool {
	h := &a.hub
	if h.phase != padLive {
		return false
	}
	cap, _, _ := hasCapture.Call()
	if !a.canControl() || !h.lease.Active(time.Now()) || !a.focused() || cap != h.pad || !h.pointer.ownsPin() {
		a.leaveControl(nil)
		return false
	}
	return true
}

func (a *app) keepVisit() bool {
	h := &a.hub
	if !a.visitActive() {
		return false
	}
	// WM_TIMER is low priority. Sustain the lease on foreground messages
	// too, so a high-polling mouse cannot starve the keepalive.
	if h.lease.Hold(time.Now()) && !a.bridgeJSON("hold", map[string]any{"id": h.lease.ID()}) {
		a.leaveControl(nil)
		return false
	}
	return true
}

func (a *app) inputActive() bool {
	if !a.keepVisit() {
		return false
	}
	if a.hub.pause.Paused() {
		a.hub.pause.Activity()
		return false
	}
	return true
}

func (a *app) deliverInput(kind string, payload map[string]any) {
	if !a.inputActive() {
		return
	}
	payload["id"] = a.hub.lease.ID()
	if !a.bridgeJSON(kind, payload) {
		a.leaveControl(nil)
	}
}

func (a *app) cancelPaste() {
	a.hub.pasteSeq = 0
}

// Never replay a shortcut after the user released it or switched sessions.
// The image must still be the same copy, both keys must remain depressed and
// the same foreground pad must still hold the active lease.
func (a *app) tryPaste(now time.Time) {
	h := &a.hub
	if h.pasteSeq == 0 {
		return
	}
	if !now.Before(h.pasteDeadline) || !desk.CommandOnly(&h.pressed) || !a.inputActive() || winclip.Sequence() != h.pasteSeq {
		a.cancelPaste()
		return
	}
	switch a.board.Paste(h.pasteSeq) {
	case relay.Wait:
		return
	case relay.Failed:
		a.cancelPaste()
	case relay.Ready:
		h.pasteSeq = 0
		h.pressed['V'] = true
		a.deliverInput("key", map[string]any{"key": int('V'), "down": true})
	}
}

// Older Macs use Escape as a return request. Don't forward either former
// exit gesture until the current peer confirms ordinary-key support.
func (h *padControl) forwardKey(w, l uintptr, down bool) int {
	if h.phase != padLive || h.pause.Paused() {
		return 0
	}
	if !h.escapeKey {
		if w == 0x1b || w == 0x73 && down && (l&(1<<29) != 0 || h.pressed[0xa4] || h.pressed[0xa5]) {
			return 0
		}
	}
	return desk.VirtualKey(w, l)
}

func (a *app) padKey(w, l uintptr, down bool) {
	h := &a.hub
	if !a.inputActive() {
		if h.pause.Paused() && down && l&(1<<30) == 0 && h.pausedReturn(w) {
			h.returned = time.Now()
			a.leaveControl(nil)
		}
		return
	}
	if !a.pointerMotion(time.Now(), true) {
		return
	}
	key := h.forwardKey(w, l, down)
	if key == 0 {
		return
	}
	if h.pasteSeq != 0 {
		if key == 'V' && down {
			return
		}
		a.cancelPaste()
	}
	if down && l&(1<<30) != 0 && !h.pressed[key] {
		return
	}
	if !down && !h.pressed[key] {
		return
	}
	// RIDEV_NOHOTKEYS includes our own registered shortcuts. Handle
	// their ordinary foreground keydowns here when WM_HOTKEY is absent.
	if down && l&(1<<30) == 0 && h.returnChord(key) {
		h.returned = time.Now() // also debounce a queued WM_HOTKEY
		a.leaveControl(nil)
		return
	}
	if key == 'V' && down && desk.CommandOnly(&h.pressed) {
		if h.pressed[key] {
			return
		}
		seq := winclip.Sequence()
		if seq == 0 {
			return
		}
		h.pasteSeq, h.pasteDeadline = seq, time.Now().Add(3*time.Second)
		a.tryPaste(time.Now())
		return
	}
	h.pressed[key] = down
	a.deliverInput("key", map[string]any{"key": key, "down": down})
}

func (a *app) padMouse(m, w uintptr) {
	if !a.inputActive() || !a.pointerMotion(time.Now(), true) {
		return
	}
	h := &a.hub
	a.cancelPaste()
	if x, y, wheel := desk.Wheel(m, w); wheel {
		remaining := h.wheel.Apply(x, y, a.prefs.WheelPercent)
		for remaining != (desk.Point{}) && h.phase == padLive {
			part, rest := desk.WheelChunk(remaining)
			a.deliverInput("scroll", map[string]any{"x": part.X, "y": part.Y})
			remaining = rest
		}
		return
	}
	var key int
	switch m {
	case 0x201, 0x202:
		key = 0
	case 0x204, 0x205:
		key = 1
	case 0x207, 0x208:
		key = 2
	case 0x20b, 0x20c:
		key = 3
		if uint16(w>>16) == 2 {
			key = 4
		}
	default:
		return
	}
	down := m == 0x201 || m == 0x204 || m == 0x207 || m == 0x20b
	if h.buttons[key] == down {
		return
	}
	h.buttons[key] = down
	a.deliverInput("button", map[string]any{"button": key, "down": down})
}

func (a *app) padProc(hwnd, m, w, l uintptr) uintptr {
	h := &a.hub
	switch m {
	case 0x08, 0x1f, 0x215, wmClose: // lost focus, cancel mode, lost capture, close
		a.interruptOffer()
		return 0
	case wmActivate:
		if w&0xffff == 0 {
			a.interruptOffer()
		}
	case 0x20: // WM_SETCURSOR
		if h.phase == padLive {
			user.NewProc("SetCursor").Call(0)
			return 1
		}
	case 0x100, 0x101, 0x104, 0x105:
		// Consume WM_SYSKEYDOWN/UP here too. DefWindowProc would turn
		// Alt+F4 into a close request against our foreground pad.
		a.padKey(w, l, m == 0x100 || m == 0x104)
		return 0
	case 0xff: // WM_INPUT: only RIM_INPUT, then DefWindowProc cleanup
		if w == 0 && h.phase == padLive && hwnd == h.pad {
			a.relativeMouse(l)
		}
	case 0x200: // WM_MOUSEMOVE on the marker. Motion itself uses WM_INPUT.
		if h.phase == padOffer && h.fromEdge {
			h.hoverRetry = true
		}
		return 0
	case 0x201, 0x202, 0x204, 0x205, 0x207, 0x208, 0x20a, 0x20b, 0x20c, 0x20e:
		a.padMouse(m, w)
		if m == 0x20b || m == 0x20c {
			return 1
		}
		return 0
	}
	r, _, _ := defProc.Call(hwnd, m, w, l)
	return r
}
