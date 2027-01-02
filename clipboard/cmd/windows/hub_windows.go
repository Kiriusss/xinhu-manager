package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/link"
	"xinhu/clipboard/winmedia"
)

const (
	idControl = iota + 201
	idScreen
	idSide
	idInput
	idHistory
	idInbox
	idCancelFiles
	idMonitor
	idAudio
	idShot
	idAction
	idApps
	idDisable
	idShortcut
	idWheel
	idEdgeSwitch
	idMotionRate

	wmMedia     = 0x8003
	wmDropFiles = 0x233
	wmHotKey    = 0x312
)

type historyEntry struct {
	ID    uint64 `json:"id"`
	Label string `json:"label"`
}

type hub struct {
	receiving
	padControl
	screen, where, enable, edgeToggle, now, guide, hint              uintptr
	historyButton, cancelFile, monitor, audio, shot, action, sharing uintptr
	historyOn, legacy                                                bool
	history                                                          []historyEntry
	caps                                                             desk.Caps
	sessionsOK                                                       bool
	workers                                                          map[string]*mediaJob
	complete                                                         chan mediaResult
	requesting                                                       bool
	lastShot, lastAction                                             time.Time
}

func (a *app) initHub() {
	h := &a.hub
	h.workers = make(map[string]*mediaJob)
	h.complete = make(chan mediaResult, 8)
	if !desk.Side(a.prefs.Edge).Valid() {
		a.prefs.Edge = string(desk.Left)
	}
	a.enumerateDisplays()
	a.initPad()
	shell.NewProc("DragAcceptFiles").Call(a.hwnd, 1)
}

func (a *app) connected() bool {
	return a.board != nil && !a.locked && !a.suspended && !a.forgetting && !a.prefs.Paused &&
		a.state.Status == "connected" && a.state.Session != ""
}
func (a *app) sharingAllowed() bool {
	return a.connected() && a.state.Bridge && a.hub.sessionsOK
}

func (a *app) advertise() bool {
	if !a.sharingAllowed() {
		return false
	}
	a.hub.caps.Edge = desk.Side(a.prefs.Edge)
	a.hub.caps.Duplex = true
	a.hub.caps.EdgeSwitch = a.hub.caps.Input && a.prefs.EdgeSwitch
	return a.bridgeJSON("caps", a.hub.caps)
}

func (a *app) bridgeJSON(kind string, payload any) bool {
	data, err := json.Marshal(payload)
	return err == nil && a.bridge(kind, data)
}

func (a *app) bridge(kind string, data []byte) bool {
	if !a.sharingAllowed() {
		return false
	}
	select {
	case a.commands <- link.Command{Op: "bridge", Session: a.state.Session, Kind: kind, Data: data}:
		return true
	default:
		return false
	}
}

// Clear live grants. The saved duplex preference can be restored only after
// reconnecting to the original pair and receiving a fresh duplex handshake.
func (a *app) resetHub() {
	h := &a.hub
	a.disableSharing()
	h.receiver = desk.Receiver{}
	h.inputStatus = ""
	h.history, h.historyOn = nil, false
	h.allowed, h.legacy = false, false
	h.lastShot, h.lastAction = time.Time{}, time.Time{}
}

func (a *app) disableSharing() {
	a.returnInput(false)
	a.hub.caps = desk.Caps{}
	a.syncControl()
	for key := range a.hub.workers {
		a.stopMedia(key)
	}
}

func enable(hwnd uintptr, enabled bool) {
	user.NewProc("EnableWindow").Call(hwnd, boolArg(enabled))
}

func (h *hub) canChangeSwitch() bool {
	return !h.requesting && !h.choosing && h.phase == padOff && !h.receiver.Running()
}

func (a *app) renderHub(hideHint bool) {
	h := &a.hub
	connected, ready := a.connected(), a.sharingAllowed()
	visible(h.hint, !hideHint)
	switch {
	case !connected:
		text(h.hint, "连接后可共享键鼠、主屏截图与系统声音。")
	case !h.sessionsOK:
		text(h.hint, "无法监听会话锁定，跨屏和媒体共享已停用。")
	case !ready:
		text(h.hint, "扩展功能需两端升级，并通过局域网连接。")
	default:
		text(h.hint, "双向跨屏会记住这对设备。临时共享的权限会在连接断开时自动关闭。")
	}
	for _, c := range []struct {
		hwnd uintptr
		on   bool
	}{
		{h.monitor, h.caps.Monitor}, {h.shot, h.caps.Shot}, {h.audio, h.caps.Audio}, {h.action, h.caps.Action},
	} {
		check(c.hwnd, c.on)
		enable(c.hwnd, ready)
	}
	check(h.enable, a.prefs.DuplexPair != "")
	enable(h.enable, a.prefs.DuplexPair != "" || a.duplexAvailable())
	enable(h.historyButton, connected && h.sessionsOK && a.prefs.Text && a.prefs.Images)
	if h.historyOn {
		text(h.historyButton, fmt.Sprintf("最近复制  ·  %d", len(h.history)))
	} else {
		text(h.historyButton, "最近复制")
	}
	enable(h.cancelFile, connected && a.prefs.Files)
	enable(h.now, a.canControl())
	choice := lookupShortcut(a.prefs.Shortcut)
	text(h.shortcutButton, "切屏键　"+choice.label)
	canChange := h.canChangeSwitch()
	check(h.edgeToggle, a.prefs.EdgeSwitch)
	enable(h.edgeToggle, canChange)
	enable(h.shortcutButton, canChange)
	text(h.rateButton, fmt.Sprintf("上限 %d Hz", desk.MotionRate(a.prefs.MotionHz, !ready || a.state.FastMotion)))
	enable(h.rateButton, canChange)
	text(h.wheelButton, "滚轮灵敏度　"+wheelLabel(a.prefs.WheelPercent))
	enable(h.wheelButton, canChange)
	enable(h.screen, len(h.screens) > 1)
	text(h.where, "Mac 在"+edgeLabel[desk.Side(a.prefs.Edge)])
	text(h.screen, "无可用显示器")
	if len(h.screens) > 0 {
		text(h.screen, h.screens[h.selected].label(h.selected))
	}
	switch {
	case h.receiver.Running():
		text(h.guide, "指针已从 Mac 移到这里。\r\n使用本机键鼠可结束本次跨屏。")
	case h.pad == 0:
		text(h.guide, "无法创建跨屏焦点窗口，请重新打开程序。")
	case a.prefs.DuplexPair == "":
		text(h.guide, "在两端开启双向跨屏后，按切屏键即可切换键鼠。也可勾选「边缘切换」。")
	case !h.caps.Input:
		text(h.guide, "双向跨屏已暂挂。这对设备恢复局域网连接后会自动继续。")
	case h.legacy:
		text(h.guide, "Mac 端版本暂不支持双向跨屏，请升级两端。")
	case !h.allowed:
		text(h.guide, "请在 Mac 开启双向跨屏，并允许辅助功能。若看不到此选项，请升级 Mac 端。")
	case h.phase == padLive && h.pause.Resuming():
		text(h.guide, "请松开所有按键和鼠标按钮，稍停片刻后自动恢复跨屏。\r\n"+h.switchHint())
	case h.phase == padLive && h.pause.Paused():
		text(h.guide, "跨屏已暂停。请在 Mac 本机完成验证。\r\n"+h.switchHint())
	case h.phase == padLive:
		text(h.guide, "指针已移到 Mac。"+h.switchHint())
	case choice.id != 0 && h.quick.id == 0:
		text(h.guide, choice.label+" 已被占用，请在下方更换切屏键。\r\n"+h.switchHint())
	case a.prefs.SideChord && h.sides.hook == 0:
		text(h.guide, "双侧键切屏暂不可用。"+h.switchHint())
	case h.inputStatus != "":
		text(h.guide, h.inputStatus)
	default:
		text(h.guide, h.switchHint()+"\r\nAlt → Command　Win → Option\r\n在 Mac 按 Ctrl + Shift + S 截取选区到剪贴板。")
	}
	active := a.mediaSummary()
	if active == "" {
		active = "快捷操作需在 Windows 单独确认。"
	}
	text(h.sharing, active)
}

func (a *app) applyEdgeSwitch(on bool) bool {
	h := &a.hub
	if !h.canChangeSwitch() {
		return false
	}
	next := a.prefs
	next.EdgeSwitch = on
	if !a.persist(next) {
		return false
	}
	h.gate = desk.Gate{}
	h.inputStatus, h.lastEdgeFailure = "", ""
	a.syncControl()
	a.advertiseDuplex()
	return true
}

// The temporary sharing switches must not grant or revoke keyboard and
// pointer access. That requires a separate, pair-specific confirmation.
func (a *app) applySharing(caps desk.Caps) {
	if !a.sharingAllowed() {
		return
	}
	h := &a.hub
	h.caps.Monitor, h.caps.Shot, h.caps.Audio, h.caps.Action = caps.Monitor, caps.Shot, caps.Audio, caps.Action
	for kind := range h.workers {
		if !h.caps.Permits(kind) {
			a.stopMedia(kind)
		}
	}
	a.syncControl()
	if !a.advertise() {
		a.disableSharing()
		a.clipStatus = "无法更新互联权限，已停用共享。请稍后重试。"
	}
}

func (a *app) hubAction(id uintptr) bool {
	h := &a.hub
	switch id {
	case idEdgeSwitch:
		if !h.canChangeSwitch() || a.applyEdgeSwitch(checked(h.edgeToggle)) {
			a.render()
		}
	case idMotionRate:
		a.chooseMotionRate()
	case idWheel:
		a.chooseWheel()
	case idShortcut:
		a.chooseShortcut()
	case idInput:
		a.chooseDuplex()
	case idControl:
		a.toggleControl()
	case idSide, idScreen:
		a.chooseLayout(id)
	case idHistory:
		a.historyMenu()
	case idInbox:
		dir := a.files.path("Transfers")
		err := os.MkdirAll(dir, 0700)
		if err == nil {
			result, _, _ := shell.NewProc("ShellExecuteW").Call(a.hwnd, uintptr(unsafe.Pointer(str("open"))), uintptr(unsafe.Pointer(str(dir))), 0, 0, 1)
			if result > 32 {
				return true
			}
		}
		dialog(a.hwnd, "无法打开本机收件区。", 0x30)
	case idCancelFiles:
		if a.connected() && a.prefs.Files {
			a.command(link.Command{Op: "cancelFiles", Session: a.state.Session})
		}
	case idApps:
		if err := winmedia.ConfigureApps(); err != nil {
			dialog(a.hwnd, err.Error(), 0x30)
		}
	case idDisable:
		a.historyCommand("off", 0)
		a.disableSharing()
		if !a.clearDuplexPair() {
			return true
		}
		a.advertise()
		a.render()
	case idShot, idMonitor, idAudio, idAction:
		if a.sharingAllowed() {
			a.applySharing(desk.Caps{Monitor: checked(h.monitor), Shot: checked(h.shot), Audio: checked(h.audio), Action: checked(h.action)})
		}
		a.render()
	default:
		return false
	}
	return true
}

func (a *app) hubEvent(e link.Event) {
	if e.Session != a.state.Session || !a.connected() {
		return
	}
	h := &a.hub
	if e.Event == "history" {
		var entries []historyEntry
		h.historyOn = e.Status == "on" && a.prefs.Text && a.prefs.Images && h.sessionsOK
		if h.historyOn && json.Unmarshal(e.Data, &entries) == nil {
			h.history = entries
		} else {
			h.history = nil
		}
		a.render()
		return
	}
	if !a.sharingAllowed() {
		return
	}
	switch e.Kind {
	case "renter", "rleave", "rhold", "rkey", "rbutton", "rmove", "rscroll":
		a.reverseEvent(e.Kind, e.Data)
	case "allow":
		a.acceptDuplex(e.Data)
		a.render()
	case "accept", "alive", "return":
		a.controlReply(e.Kind, e.Data)
	case "subscribe", "capture", "action":
		a.requestMedia(e.Kind, e.Data)
	}
}

func (a *app) historyCommand(kind string, id uint64) {
	if !a.connected() {
		return
	}
	if kind == "off" {
		a.hub.historyOn = false
	}
	if kind == "off" || kind == "clear" {
		a.hub.history = nil
	}
	a.command(link.Command{Op: "history", Kind: kind, Session: a.state.Session, HistoryID: id})
}

func (a *app) popup(hwnd uintptr, entries []string) int {
	menu, _, _ := user.NewProc("CreatePopupMenu").Call()
	if menu == 0 {
		return -1
	}
	defer user.NewProc("DestroyMenu").Call(menu)
	for i, v := range entries {
		label := strings.ReplaceAll(strings.Map(func(r rune) rune {
			if r < 32 {
				return ' '
			}
			return r
		}, v), "&", "&&")
		user.NewProc("AppendMenuW").Call(menu, 0, uintptr(i+1), uintptr(unsafe.Pointer(str(label))))
	}
	var area rect
	user.NewProc("GetWindowRect").Call(hwnd, uintptr(unsafe.Pointer(&area)))
	index, _, _ := user.NewProc("TrackPopupMenu").Call(menu, 0x102, uintptr(area.left), uintptr(area.bottom), 0, a.hwnd, 0)
	if index == 0 || index > uintptr(len(entries)) {
		return -1
	}
	return int(index - 1)
}

func (a *app) historyMenu() {
	if !a.connected() || !a.hub.sessionsOK || !a.prefs.Text || !a.prefs.Images {
		return
	}
	prior := a.state.Session
	h := &a.hub
	items := append([]historyEntry(nil), h.history...)
	if !h.historyOn {
		if a.popup(h.historyButton, []string{"开启本次连接的剪贴板历史（仅内存）"}) == 0 && a.state.Session == prior {
			a.historyCommand("on", 0)
		}
		return
	}
	labels := []string{"清空历史", "关闭并清空"}
	for _, item := range items {
		labels = append(labels, item.Label)
	}
	index := a.popup(h.historyButton, labels)
	if a.state.Session != prior || !h.historyOn || index < 0 {
		return
	}
	switch index {
	case 0:
		a.historyCommand("clear", 0)
	case 1:
		a.historyCommand("off", 0)
	default:
		a.historyCommand("recall", items[index-2].ID)
	}
}

func (a *app) drop(handle uintptr) {
	defer shell.NewProc("DragFinish").Call(handle)
	if !a.connected() || !a.prefs.Files {
		dialog(a.hwnd, "请先连接 Mac 并启用文件同步。", 0x40)
		return
	}
	session := a.state.Session
	query := shell.NewProc("DragQueryFileW")
	count, _, _ := query.Call(handle, 0xffffffff, 0, 0)
	if count < 1 || count > 128 {
		dialog(a.hwnd, "一次请拖入 1 到 128 个本地项目。", 0x30)
		return
	}
	paths := make([]string, 0, count)
	for i := uintptr(0); i < count; i++ {
		var buf [32768]uint16
		n, _, _ := query.Call(handle, i, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
		if n < 3 || n >= uintptr(len(buf)-1) {
			dialog(a.hwnd, "无法读取拖入项目的路径。", 0x30)
			return
		}
		path := syscall.UTF16ToString(buf[:n])
		if !filepath.IsAbs(path) || len(filepath.VolumeName(path)) != 2 {
			dialog(a.hwnd, "仅支持本地项目。", 0x30)
			return
		}
		paths = append(paths, path)
	}
	data, err := json.Marshal(paths)
	if err != nil || len(data) > 1<<20 {
		dialog(a.hwnd, "项目路径过长，请分批发送。", 0x30)
		return
	}
	if dialog(a.hwnd, fmt.Sprintf("向已配对的 Mac 发送 %d 个项目？文件夹及其内容将打包为 ZIP。", count), 0x124) != 6 {
		return
	}
	if !a.connected() || a.state.Session != session || !a.prefs.Files {
		return
	}
	a.command(link.Command{Op: "send", Kind: "drop", Session: session, Data: data})
}
