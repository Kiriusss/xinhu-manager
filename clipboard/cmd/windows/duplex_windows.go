package main

import "xinhu/clipboard/cmd/windows/internal/desk"

// Persist the authenticated pair's public identity only. History, media,
// application launches and live keyboard state never use this preference.
func (a *app) clearDuplexPair() bool {
	if a.prefs.DuplexPair == "" {
		return true
	}
	next := a.prefs
	next.DuplexPair = ""
	return a.persist(next)
}

func (a *app) validateDuplexPair() bool {
	if a.state.Status == "unpaired" || a.state.Status == "connected" && desk.ValidPairID(a.state.PairID) && a.prefs.DuplexPair != "" && !desk.BoundTo(a.prefs.DuplexPair, a.state.PairID) {
		return a.clearDuplexPair()
	}
	return true
}

func (a *app) duplexAvailable() bool {
	h := &a.hub
	return a.sharingAllowed() && desk.ValidPairID(a.state.PairID) && h.pad != 0 && len(h.layout) > 0
}

func (a *app) restoreDuplex() {
	h := &a.hub
	h.allowed, h.legacy, h.inputStatus = false, false, ""
	h.caps.SetDuplex(a.duplexAvailable() && desk.BoundTo(a.prefs.DuplexPair, a.state.PairID))
	a.syncControl()
}

func (a *app) chooseDuplex() {
	h := &a.hub
	on := checked(h.enable)
	if on {
		if !a.duplexAvailable() || h.choosing || h.requesting {
			a.render()
			return
		}
		session, pair := a.state.Session, a.state.PairID
		h.choosing = true
		ok := dialog(a.hwnd, "与这台已配对的 Mac 开启双向跨屏？\r\n\r\n两台电脑的键盘和鼠标都可以移到另一块屏幕。将为这对设备记住此选择，重连或解锁后自动恢复。\r\n\r\n再按一次切屏键可返回。取消勾选可随时关闭。", 0x134) == 6
		h.choosing = false
		if !ok || !a.duplexAvailable() || a.state.Session != session || a.state.PairID != pair {
			a.render()
			return
		}
	}
	if a.applyDuplex(on) {
		a.render()
	}
}

// The caller confirms enabling against the same session and pair before
// applying. Disabling remains available even if the peer is offline.
func (a *app) applyDuplex(on bool) bool {
	if !on {
		a.returnInput(false)
		a.leaveControl(nil)
		if !a.clearDuplexPair() {
			return false
		}
	} else {
		if !a.duplexAvailable() || a.hub.choosing || a.hub.requesting {
			return false
		}
		next := a.prefs
		next.DuplexPair = a.state.PairID
		if !a.persist(next) {
			return false
		}
	}
	a.restoreDuplex()
	a.advertiseDuplex()
	return true
}

func (a *app) advertiseDuplex() {
	if a.sharingAllowed() && !a.advertise() {
		a.hub.caps.SetDuplex(false)
		a.syncControl()
		a.clipStatus = "连接繁忙，跨屏已暂挂。重新连接后将自动恢复。"
	}
}

func (a *app) acceptDuplex(data []byte) {
	h := &a.hub
	enabled, compatible, escapeKey := desk.AllowDuplex(data)
	h.legacy = !compatible
	h.allowed = enabled && h.caps.DuplexReady(true) && a.duplexAvailable() && desk.BoundTo(a.prefs.DuplexPair, a.state.PairID)
	h.escapeKey = h.allowed && escapeKey
	if !h.allowed {
		a.returnInput(false)
	}
	a.syncControl()
}
