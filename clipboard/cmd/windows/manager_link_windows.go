package main

import (
	"fmt"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

// Navigation stays on the tray surface. The original idOpen is reserved
// for the tray context menu and explicit requests to open the full window.
const (
	managerLink = 530 + iota
	managerBack
	managerGrant
	managerPrevPage
	managerNextPage
	managerOption
)

const linkPageSize = 7

type linkMenu struct {
	active bool
	sub    uintptr
	first  int
	note   string
	// A pending permission is valid only for the connection we showed.
	session, pair string
}

type linkMenuView struct {
	active                                                 bool
	sub                                                    uintptr
	first, total, selected                                 int
	items                                                  [linkPageSize]string
	note                                                   string
	canEdit, canDuplex, canShare, canGrant, ready, limited bool
	duplex, edge, text, images, files                      bool
	monitor, audio, shot, action                           bool
	shortcut, screen, side, rate, wheel                    string
	multiple                                               bool
}

func (a *app) linkMenuView() linkMenuView {
	m, p, h := a.manager.link, a.prefs, &a.hub
	if !m.active {
		return linkMenuView{}
	}
	v := linkMenuView{
		active: true, sub: m.sub, note: m.note, selected: -1,
		canEdit: h.canChangeSwitch(), canDuplex: a.duplexAvailable(),
		canShare: a.sharingAllowed(), ready: a.duplexReady(),
		duplex: p.DuplexPair != "", edge: p.EdgeSwitch,
		text: p.Text, images: p.Images, files: p.Files,
		monitor: h.caps.Monitor, audio: h.caps.Audio, shot: h.caps.Shot, action: h.caps.Action,
		shortcut: lookupShortcut(p.Shortcut).label, screen: "无可用显示器",
		side: edgeLabel[desk.Side(p.Edge)], wheel: wheelLabel(p.WheelPercent),
		multiple: len(h.screens) > 1,
	}
	if h.selected >= 0 && h.selected < len(h.screens) {
		v.screen = h.screens[h.selected].label(h.selected)
	}
	hz := desk.MotionRate(p.MotionHz, true)
	v.limited = v.canShare && !a.state.FastMotion && hz > 125
	v.rate = fmt.Sprintf("%d Hz", hz)
	if v.limited {
		v.rate += " · 当前 125 Hz"
	}
	switch m.sub {
	case idShortcut:
		v.total = len(quickKeys)
		for i, key := range quickKeys {
			v.items[i] = key.label
			if key.name == lookupShortcut(p.Shortcut).name {
				v.selected = i
			}
		}
	case idSide:
		v.total = len(layoutSides)
		for i, side := range layoutSides {
			v.items[i] = edgeLabel[side]
			if string(side) == p.Edge {
				v.selected = i
			}
		}
	case idScreen:
		v.total, v.selected = len(h.screens), h.selected
		v.first = min(m.first, max(0, v.total-1)/linkPageSize*linkPageSize)
		for i := v.first; i < min(v.first+linkPageSize, v.total); i++ {
			v.items[i-v.first] = h.screens[i].label(i)
		}
	case idWheel:
		v.total = len(desk.WheelSteps)
		for i, rate := range desk.WheelSteps {
			v.items[i] = wheelLabel(rate)
			if rate == desk.WheelRate(p.WheelPercent) {
				v.selected = i
			}
		}
	case idMotionRate:
		v.total = len(desk.MotionRates)
		for i, rate := range desk.MotionRates {
			v.items[i] = fmt.Sprintf("%d Hz", rate)
			if rate == hz {
				v.selected = i
			}
		}
	case idInput, idMonitor, idAudio, idShot, idAction:
		v.canGrant = m.session != "" && m.session == a.state.Session && m.pair == a.state.PairID &&
			v.available(m.sub) && !v.on(m.sub)
	}
	return v
}

func (v linkMenuView) on(id uintptr) bool {
	switch id {
	case idEdgeSwitch:
		return v.edge
	case idInput:
		return v.duplex
	case idText:
		return v.text
	case idImages:
		return v.images
	case idFiles:
		return v.files
	case idMonitor:
		return v.monitor
	case idAudio:
		return v.audio
	case idShot:
		return v.shot
	case idAction:
		return v.action
	}
	return false
}

func (v linkMenuView) available(id uintptr) bool {
	switch id {
	case idInput:
		return v.canEdit && (v.duplex || v.canDuplex)
	case idEdgeSwitch, idShortcut, idSide, idMotionRate, idWheel:
		return v.canEdit
	case idScreen:
		return v.canEdit && v.multiple
	case idText, idImages, idFiles:
		return true
	case idMonitor, idAudio, idShot, idAction:
		return v.canShare
	}
	return false
}

func (v linkMenuView) enabled(id uintptr) bool {
	if id == managerBack || id == managerClose {
		return true
	}
	if v.sub == 0 {
		return v.available(id)
	}
	switch id {
	case managerGrant:
		return v.canGrant
	case managerPrevPage:
		return v.first > 0
	case managerNextPage:
		return v.first+linkPageSize < v.total
	}
	return id >= managerOption && id < managerOption+linkPageSize &&
		v.first+int(id-managerOption) < v.total && v.available(v.sub)
}

func (a *app) linkMenuAction(id uintptr) {
	m := &a.manager
	v := m.view.link
	m.hot, m.pressed = 0, 0
	if id == managerBack {
		if v.sub == 0 {
			m.link, m.hot = linkMenu{}, managerLink
			a.updateManager()
			a.readManager()
		} else {
			m.link, m.hot = linkMenu{active: true}, v.sub
			a.updateManager()
		}
		return
	}
	// Do not apply an option to a different display list or a new session.
	if v != a.linkMenuView() || !v.enabled(id) {
		a.updateManager()
		return
	}
	m.link.note = ""
	switch id {
	case managerPrevPage, managerNextPage:
		m.link.first = v.first + linkPageSize
		if id == managerPrevPage {
			m.link.first = v.first - linkPageSize
		}
		a.updateManager()
		return
	case idShortcut, idSide, idScreen, idWheel, idMotionRate:
		m.link.sub = id
		if id == idScreen {
			m.link.first = a.hub.selected / linkPageSize * linkPageSize
		}
		a.updateManager()
		return
	case idText, idImages, idFiles:
		next := a.prefs
		switch id {
		case idText:
			next.Text = !next.Text
		case idImages:
			next.Images = !next.Images
		case idFiles:
			next.Files = !next.Files
		}
		if !next.Text && !next.Images && !next.Files {
			m.link.note = "至少保留一项。要全部停用，请返回并暂停同步"
			a.updateManager()
			return
		}
		if !a.applyClipboard(next) {
			return
		}
	case idEdgeSwitch:
		if !a.applyEdgeSwitch(!v.edge) {
			return
		}
	case idInput, idMonitor, idAudio, idShot, idAction, managerGrant:
		if id != managerGrant && !v.on(id) {
			m.link.sub, m.link.session, m.link.pair = id, a.state.Session, a.state.PairID
			a.updateManager()
			return
		}
		on := id == managerGrant
		if on {
			id = v.sub
			m.link = linkMenu{active: true}
		}
		if id == idInput {
			if !a.applyDuplex(on) {
				a.updateManager()
				return
			}
		} else {
			caps := a.hub.caps
			switch id {
			case idMonitor:
				caps.Monitor = on
			case idAudio:
				caps.Audio = on
			case idShot:
				caps.Shot = on
			case idAction:
				caps.Action = on
			}
			a.applySharing(caps)
			if on && !a.linkMenuView().on(id) {
				m.link.note = "连接繁忙，未能开启共享，请稍后再试"
			}
		}
	default:
		idx := v.first + int(id-managerOption)
		m.link = linkMenu{active: true}
		id = v.sub
		switch id {
		case idSide, idScreen:
			a.applyLayout(id, idx)
		case idShortcut:
			a.applyShortcut(idx)
			if a.prefs.Shortcut != quickKeys[idx].name {
				m.link.note = "快捷键已被占用，保留原来的切屏键"
			}
		case idMotionRate:
			a.applyMotionRate(idx)
		case idWheel:
			a.applyWheel(idx)
		}
	}
	if m.hwnd != 0 {
		m.hot = id
		a.render()
	}
}
