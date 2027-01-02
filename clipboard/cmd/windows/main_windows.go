// The settings window, tray and foreground input pad share one UI thread.
// Clipboard, network and explicitly requested media jobs use workers.
package main

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"runtime"
	"strings"
	"syscall"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/cmd/windows/internal/startup"
	"xinhu/clipboard/link"
)

const (
	idPair = iota + 100
	idAddress
	idConfirm
	idPause
	idForget
	idText
	idImages
	idOpen
	idQuit
	idLogin
	idFiles
	idLocalMedia
)

type app struct {
	manager                                                         managerPanel
	quick                                                           managerJobs
	local                                                           localMedia
	desktopLocked, detached                                         bool
	hub                                                             hub
	ui                                                              windowStyle
	suspended                                                       bool
	root                                                            context.Context
	instance, hwnd, taskbarMsg, trayIcon                            uintptr
	dpi                                                             int
	inTray, awaitingTray                                            bool
	status, details, address, pair, code, confirm                   uintptr
	pause, forget, textToggle, imageToggle, fileToggle, loginToggle uintptr

	files                       store
	prefs                       preferences
	locked, hasPair, forgetting bool
	state                       link.Event
	clipStatus                  string
	cancel                      context.CancelFunc
	commands                    chan link.Command
	events                      chan link.Event
	board                       *relay.Board
}

func (a *app) controls() {
	a.ui.init()
	body, small, section := a.font(14, 400), a.font(13, 400), a.font(16, 600)
	label := func(s string, x, y, w, h int) uintptr {
		c := a.control("STATIC", s, 0x80, 0, x, y, w, h, small)
		a.ui.secondary[c] = true
		return c
	}
	head := func(s string, x, y, w int) { a.control("STATIC", s, 0, 0, x, y, w, 24, section) }
	button := func(s string, id uintptr, x, y, w int) uintptr {
		return a.control("BUTTON", s, wsTabStop, id, x, y, w, 32, body)
	}
	toggle := func(s string, id uintptr, x, y, w int) uintptr {
		return a.control("BUTTON", s, wsTabStop|3, id, x, y, w, 26, body)
	}

	// Connection summary and the pairing form occupy the same header in
	// every state, keeping the two sets of settings in stable positions.
	fox := a.control("STATIC", "", 3|0x40, 0, 34, 24, 44, 44, 0)
	send.Call(fox, 0x170, a.icon(44), 0)
	a.control("STATIC", title+"   5.2.22", 0, 0, 91, 18, 350, 30, a.font(20, 600))
	a.status = a.control("STATIC", "", 0x80, 0, 92, 49, 390, 23, a.font(14, 600))
	a.pause = button("", idPause, 506, 30, 102)
	a.forget = button("解除配对", idForget, 620, 30, 104)
	a.details = label("", 36, 86, 334, 54)
	a.address = a.control("EDIT", "", wsTabStop|0x80, idAddress, 406, 94, 189, 32, body)
	send.Call(a.address, 0xc5, 64, 0)
	send.Call(a.address, 0xd3, 3, 6|(6<<16))
	send.Call(a.address, 0x1501, 1, uintptr(unsafe.Pointer(str("Mac 的 IP 地址")))) // EM_SETCUEBANNER
	a.pair = button("连接 Mac", idPair, 605, 94, 119)
	a.code = a.control("STATIC", "", 0, 0, 406, 90, 133, 39, a.font(25, 600))
	a.confirm = button("两端号码一致", idConfirm, 551, 94, 173)
	a.hub.hint = label("", 406, 86, 318, 54)

	// Each feature area retains native tab stops, keyboard navigation and
	// accessible control names. All coordinates are 96-dpi logical pixels.
	head("键鼠跨屏", 46, 167, 82)
	a.hub.rateButton = a.control("BUTTON", "", wsTabStop, idMotionRate, 132, 161, 94, 28, small)
	a.hub.wheelButton = a.control("BUTTON", "", wsTabStop, idWheel, 232, 161, 122, 28, small)
	a.hub.enable = toggle("双向跨屏", idInput, 36, 199, 96)
	a.hub.edgeToggle = toggle("边缘切换", idEdgeSwitch, 141, 199, 96)
	a.hub.now = button("切换屏幕", idControl, 247, 196, 107)
	a.hub.screen = button("", idScreen, 36, 236, 182)
	a.hub.where = button("", idSide, 228, 236, 126)
	a.hub.guide = label("", 36, 276, 318, 61)

	head("临时共享", 46, 365, 128)
	label("仅限本次连接", 258, 368, 96, 22)
	a.hub.monitor = toggle("硬件监控", idMonitor, 36, 396, 148)
	a.hub.audio = toggle("系统声音", idAudio, 202, 396, 152)
	a.hub.shot = toggle("主屏截图", idShot, 36, 424, 148)
	a.hub.action = toggle("快捷操作", idAction, 202, 424, 152)
	a.hub.sharing = label("", 36, 456, 318, 30)

	head("剪贴板与文件", 416, 167, 292)
	a.textToggle = toggle("纯文字", idText, 406, 199, 103)
	a.imageToggle = toggle("图片", idImages, 522, 199, 90)
	a.fileToggle = toggle("文件", idFiles, 632, 199, 92)
	a.hub.historyButton = button("最近复制", idHistory, 406, 236, 154)
	button("打开收件区", idInbox, 570, 236, 154)
	head("发送到 Mac", 406, 303, 166)
	a.hub.cancelFile = button("取消传输", idCancelFiles, 605, 298, 119)
	label("将文件或文件夹拖到窗口即可发送。\r\n文件夹会打包为 ZIP，接收后请及时保存。", 406, 340, 318, 45)
	a.control("STATIC", "最近复制与隐私", 0, 0, 406, 411, 318, 22, a.font(14, 600))
	label("历史仅保存在内存中，需同时开启文字和图片。\r\n复制敏感信息前请暂停同步。", 406, 439, 318, 43)

	a.loginToggle = toggle(loginLabel, idLogin, 22, 507, 270)
	a.hub.shortcutButton = button("", idShortcut, 304, 504, 200)
	button("配置应用", idApps, 516, 504, 105)
	button("退出程序", idQuit, 633, 504, 105)
	// WM_ACTIVATE refreshes the login checkbox when settings are opened.
	// The logon path must not wait for the Task Scheduler query.
	a.initHub()
}

func (a *app) canPair() bool {
	return !a.hasPair && !a.locked && !a.suspended && !a.forgetting && (a.state.Status == "unpaired" || a.state.Status == "error")
}
func (a *app) pauseTitle() string {
	if a.prefs.Paused {
		return "恢复同步"
	}
	return "暂停同步"
}
func (a *app) connectionRoute() string {
	if addr, err := netip.ParseAddr(a.state.Address); err == nil && netip.MustParsePrefix("100.64.0.0/10").Contains(addr) {
		return "Tailscale"
	}
	return "局域网"
}
func (a *app) summary() string {
	if a.locked || a.suspended {
		return "系统会话暂停"
	}
	if a.forgetting {
		return "正在解除配对"
	}
	if a.prefs.Paused {
		return "已暂停"
	}
	switch a.state.Status {
	case "connected":
		return "已连接 · " + a.connectionRoute() + " · " + a.state.Address
	case "waiting":
		return "正在等待 Mac"
	case "pairing":
		return "正在配对"
	case "confirm":
		return "请核对配对码"
	case "error":
		return "连接异常"
	default:
		return "尚未配对"
	}
}

func (a *app) render() {
	s := a.state
	active := !a.locked && !a.suspended && !a.forgetting && !a.prefs.Paused
	pairing := active && (s.Status == "pairing" || s.Status == "confirm")
	text(a.status, a.summary())
	info := s.Message
	switch {
	case a.locked || a.suspended:
		info = "解锁后将恢复之前的设置。"
	case a.forgetting:
		info = "正在移除本机的配对记录。"
	case a.prefs.Paused:
		info = "暂停期间不读取或写入剪贴板。恢复后只同步新复制的内容。"
	case s.Status == "unpaired":
		info = "在 Mac 的「心狐管理 → 小功能」开始配对，输入显示的局域网或 Tailscale IPv4 地址。"
	case s.Status == "confirm":
		info = "请核对 Mac 上的六位配对码。只有两端号码完全一致时才分别确认。"
	case s.Status == "connected" && a.clipStatus != "":
		info = a.clipStatus
	case s.Status == "connected":
		info = "已启用加密连接，优先使用局域网。连接中断后会尝试通过 Tailscale 重连。"
	}
	text(a.details, info)
	visible(a.address, a.canPair())
	visible(a.pair, a.canPair())
	visible(a.code, pairing)
	if pairing {
		c := s.Code
		if len(c) == 6 {
			c = c[:3] + " " + c[3:]
		}
		text(a.code, c)
	}
	visible(a.confirm, pairing && s.Status == "confirm")
	visible(a.pause, !a.forgetting && !a.locked && !a.suspended && (a.hasPair || pairing))
	visible(a.forget, a.hasPair && !pairing && !a.forgetting && !a.locked && !a.suspended)
	if pairing {
		text(a.pause, "取消配对")
		// Do not overlap the verification code.
		user.NewProc("MoveWindow").Call(a.pause, a.px(620), a.px(30), a.px(104), a.px(32), 1)
	} else {
		text(a.pause, a.pauseTitle())
		user.NewProc("MoveWindow").Call(a.pause, a.px(506), a.px(30), a.px(102), a.px(32), 1)
	}
	check(a.textToggle, a.prefs.Text)
	check(a.imageToggle, a.prefs.Images)
	check(a.fileToggle, a.prefs.Files)
	a.renderHub(pairing || a.canPair())
	a.refreshTray()
	if a.manager.hwnd != 0 && a.manager.view != a.managerView() {
		a.updateManager()
	}
}

func (a *app) command(c link.Command) {
	if c.Op == "start" || c.Op == "pair" || c.Op == "options" {
		c.DisableFiles = !a.prefs.Files
	}
	select {
	case a.commands <- c:
	default:
		dialog(a.hwnd, "操作繁忙，请稍后再试。", 0x30)
	}
}

func (a *app) persist(next preferences) bool {
	if err := a.files.writePrefs(next); err != nil {
		dialog(a.hwnd, "设置保存失败。为保护剪贴板，程序将退出。", 0x10)
		user.NewProc("DestroyWindow").Call(a.hwnd)
		return false
	}
	a.prefs = next
	return true
}

func (a *app) action(id uintptr) {
	if a.hubAction(id) {
		return
	}
	switch id {
	case idOpen:
		a.open()
	case 2:
		post.Call(a.hwnd, wmClose, 0, 0) // Escape
	case idQuit:
		user.NewProc("DestroyWindow").Call(a.hwnd)
	case idPair:
		if !a.canPair() {
			return
		}
		addr := strings.TrimSpace(input(a.address))
		if addr == "" {
			dialog(a.hwnd, "请输入 Mac 显示的 IPv4 地址。", 0x40)
			return
		}
		if !a.clearDuplexPair() {
			return
		}
		a.state = link.Event{Status: "pairing", Message: "正在连接 Mac…"}
		a.render()
		a.command(link.Command{Op: "pair", Address: addr})
	case idConfirm:
		if a.state.Status != "confirm" || len(a.state.Code) != 6 {
			return
		}
		a.command(link.Command{Op: "confirm", Code: a.state.Code})
		a.state.Status = "pairing"
		a.state.Message = "已确认，正在等待 Mac…"
		a.render()
	case idPause:
		if a.state.Status == "pairing" || a.state.Status == "confirm" {
			a.state = link.Event{Status: "unpaired"}
			a.command(link.Command{Op: "start"})
			a.render()
			return
		}
		if !a.hasPair || a.locked || a.suspended || a.forgetting {
			return
		}
		a.resetHub()
		a.stopBoard()
		next := a.prefs
		next.Paused = !next.Paused
		if !a.persist(next) {
			return
		}
		if next.Paused {
			a.command(link.Command{Op: "stop"})
		} else {
			a.state = link.Event{Status: "waiting", Message: "正在连接 Mac…"}
			a.command(link.Command{Op: "start"})
		}
		a.render()
	case idForget:
		if !a.hasPair || a.forgetting {
			return
		}
		if dialog(a.hwnd, "解除与 Mac 的配对？重新连接前，也需要在 Mac 上解除配对。", 0x134) != 6 {
			return
		}
		a.resetHub()
		a.stopBoard()
		a.forgetting = true
		next := a.prefs
		next.DuplexPair = ""
		next.Paused = false
		if !a.persist(next) {
			return
		}
		a.command(link.Command{Op: "forget"})
		a.render()
	case idLogin:
		a.changeLogin()
	case idText, idImages, idFiles:
		next := a.prefs
		next.Text = checked(a.textToggle)
		next.Images = checked(a.imageToggle)
		next.Files = checked(a.fileToggle)
		if !next.Text && !next.Images && !next.Files {
			dialog(a.hwnd, "请至少选择一种内容。若要全部停用，请选择「暂停同步」。", 0x40)
			a.render()
			return
		}
		if a.applyClipboard(next) {
			a.render()
		}
	}
}

// A tray action may change content types only. Keep the current pairing,
// pause state and all other preferences even if a previous view is stale.
func (a *app) applyClipboard(next preferences) bool {
	if !next.Text && !next.Images && !next.Files {
		return false
	}
	p := a.prefs
	if (p.Text && !next.Text) || (p.Images && !next.Images) || (p.Files && !next.Files) {
		a.historyCommand("off", 0)
	}
	p.Text, p.Images, p.Files = next.Text, next.Images, next.Files
	a.stopBoard()
	if !a.persist(p) {
		return false
	}
	a.command(link.Command{Op: "options"})
	a.clipStatus = ""
	a.startBoard()
	return true
}

func (a *app) interrupt(locked, suspended bool) {
	was := a.locked || a.suspended
	a.locked, a.suspended = locked, suspended
	if was == (locked || suspended) {
		return
	}
	a.cancelMediaKey()
	a.closeManager()
	a.resetHub()
	a.stopBoard()
	if locked || suspended {
		a.command(link.Command{Op: "stop"})
	} else if !a.prefs.Paused {
		a.command(link.Command{Op: "start"})
	}
	a.render()
}
func (a *app) paired() bool {
	_, err := os.Stat(a.files.path(pairFile))
	return !errors.Is(err, os.ErrNotExist)
}

func (a *app) handle(e link.Event) {
	if e.Event == "history" || e.Event == "bridge" {
		a.hubEvent(e)
		return
	}
	if e.Event == "transfer" || e.Event == "boardStatus" || e.Event == "image" {
		if a.board == nil || e.Session != a.state.Session {
			return
		}
		if !a.prefs.Files && (e.Event == "transfer" || e.Kind == "files") ||
			!a.prefs.Images && (e.Event == "image" || e.Kind == "png") {
			return
		}
		if e.Event == "image" && !a.board.ImageResult(e.ImageID, e.Status == "ready") {
			return // a stale receipt must not replace a newer clipboard notice
		}
		if e.Event == "transfer" {
			a.board.Transfer(e)
			// Received means cached. The clipboard can still have changed
			// during transfer. Only a successful write makes it pasteable.
			if e.Status == "received" {
				return
			}
		}
		if e.Message != a.clipStatus {
			a.clipStatus = e.Message
			a.render()
		}
		return
	}
	if e.Event == "clip" {
		if a.board != nil {
			if e.Session == a.state.Session && e.Kind != "files" && a.clipStatus != "" {
				a.clipStatus = ""
				a.render()
			}
			a.board.Enqueue(e)
		}
		return
	}
	if e.Event != "state" {
		return
	}
	if a.forgetting {
		if e.Status != "unpaired" && e.Status != "error" {
			return
		}
		a.forgetting = false
	}
	if e.Status == "waiting" && a.state.Status == "waiting" && a.state.Message == e.Message {
		return
	}
	a.resetHub()
	a.stopBoard()
	a.clipStatus = ""
	a.state = e
	a.hasPair = a.paired()
	if !a.validateDuplexPair() {
		return
	}
	a.startBoard()
	a.restoreDuplex()
	a.advertise()
	a.render()
	if e.Status == "confirm" && !a.locked {
		a.open()
	}
}

func run(background bool) {
	files, err := openStore()
	if err != nil {
		dialog(0, "无法创建本机设置目录。", 0x10)
		return
	}
	prefs, err := files.readPrefs()
	if err != nil {
		dialog(0, "无法读取本机设置。请检查 %LOCALAPPDATA%\\XinhuClipboard\\settings.json。", 0x10)
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	a := &app{files: files, prefs: prefs, root: ctx, cancel: cancel, commands: make(chan link.Command, 96), events: make(chan link.Event, 8)}
	if !a.create() {
		dialog(0, "无法创建心狐互联窗口。", 0x10)
		return
	}
	a.hasPair = a.paired()
	if !a.hasPair && (a.prefs.Paused || a.prefs.DuplexPair != "") {
		a.prefs.Paused = false
		a.prefs.DuplexPair = ""
		if !a.persist(a.prefs) {
			return
		}
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		link.RunClient(ctx, a.commands, func(e link.Event) {
			select {
			case a.events <- e:
				post.Call(a.hwnd, wmLink, 0, 0)
			case <-ctx.Done():
			}
		}, files.load, files.save)
	}()
	a.state = link.Event{Status: "unpaired"}
	if a.hasPair {
		a.state = link.Event{Status: "waiting", Message: "正在连接 Mac…"}
	}
	if !a.prefs.Paused {
		a.command(link.Command{Op: "start"})
	}
	if a.prefs.MediaKey {
		// A standalone owner may still be exiting. Offer a manual retry in
		// the tray rather than blocking logon or forcing another app to quit.
		a.startMediaKey()
	}
	a.render()
	if !background {
		a.open()
	} else if !a.inTray {
		// Explorer may still be starting. Keep a minimized taskbar entry
		// without taking focus if tray registration fails.
		a.awaitingTray = true
		showWindow.Call(a.hwnd, 7)
	}
	a.loop()
	cancel()
	<-done
}

func main() {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	// Read-only health check from the installed path. The sync service checks
	// the identity of its caller, so a standalone probe cannot verify the link.
	if len(os.Args) == 2 && os.Args[1] == "--check-manager" {
		os.Exit(managerHealth())
	}
	// The per-user MSI calls this only during a full uninstall. Do not
	// open the UI or arbitrate the running instance for maintenance.
	if len(os.Args) == 2 && os.Args[1] == "--remove-login-task" {
		if err := removeLoginTask(); err != nil {
			os.Exit(1)
		}
		return
	}
	background := startup.Background(os.Args[1:])
	mutex, _, err := kernel.NewProc("CreateMutexW").Call(0, 0, uintptr(unsafe.Pointer(str(`Local\Xinhu.Clipboard.Owner.1`))))
	if mutex == 0 {
		dialog(0, "无法初始化心狐互联。", 0x10)
		return
	}
	defer syscall.CloseHandle(syscall.Handle(mutex))
	if err == syscall.ERROR_ALREADY_EXISTS {
		if background {
			return
		}
		h, _, _ := user.NewProc("FindWindowW").Call(uintptr(unsafe.Pointer(str(className))), 0)
		if h != 0 {
			post.Call(h, wmCommand, idOpen, 0)
		}
		return
	}
	run(background)
}
