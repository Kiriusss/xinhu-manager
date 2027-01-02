package main

import "math"

// Geometry is in logical pixels, relative to the opaque card. Painting,
// mouse hit tests and Tab navigation use the same ordered controls.
const (
	managerW          = 372
	managerH          = 632
	managerSync       = 501
	managerIME        = 502
	managerClose      = 503
	managerCheck      = 504
	managerSchedule   = 505
	managerPredict    = 506
	managerAuto       = 507
	managerBar        = 508
	managerCorrection = 509
	managerModel      = 510
	managerPick       = 511
	managerChoice     = 512
)

var managerBackends = [...]string{"LlamaCpp", "Strata", "StrataAbliterated", "Glimmer", "GlimmerUncensored"}

type managerButton struct {
	id         uintptr
	x, y, w, h int
}

var managerButtons = [...]managerButton{
	{managerLink, 24, 76, 324, 54},
	{idControl, 28, 138, 100, 36},
	{idPause, 136, 138, 100, 36},
	{idInbox, 244, 138, 100, 36},
	{idLocalMedia, 24, 184, 324, 38},
	{managerSync, 24, 246, 324, 54},
	{managerCheck, 28, 306, 154, 34},
	{managerSchedule, 190, 306, 154, 34},
	{managerIME, 24, 368, 324, 54},
	{managerPredict, 28, 426, 154, 36},
	{managerAuto, 190, 426, 154, 36},
	{managerBar, 28, 468, 154, 36},
	{managerCorrection, 190, 468, 154, 36},
	{managerChoice, 26, 249, 320, 48},
	{managerChoice + 1, 26, 301, 320, 48},
	{managerChoice + 2, 26, 353, 320, 48},
	{managerChoice + 3, 26, 405, 320, 48},
	{managerChoice + 4, 26, 457, 320, 48},
	{managerPick, 24, 532, 232, 58},
	{managerModel, 264, 543, 80, 36},
	{managerClose, 316, 16, 40, 40},
}

type managerView struct {
	status, pause                                        string
	connected, canSwitch, canPause, media, retry, loaded bool
	apps                                                 companionApps
	busy                                                 uintptr
	model                                                modelStatus
	modelAction, modelError, notice                      string
	target                                               string
	link                                                 linkMenuView
}

func (a *app) managerView() managerView {
	// Never surface an address, pairing code or clipboard data in the popup.
	summary := "已连接 Mac · " + a.connectionRoute()
	if a.state.Status != "connected" || a.locked || a.suspended || a.prefs.Paused || a.forgetting {
		summary = a.summary()
	}
	if a.manager.link.active {
		return managerView{status: summary, connected: a.connected(), link: a.linkMenuView()}
	}
	return managerView{
		status: summary, connected: a.connected(), canSwitch: a.canControl(),
		canPause: a.hasPair && !a.forgetting && a.state.Status != "pairing" && a.state.Status != "confirm",
		pause:    a.pauseTitle(), media: a.local.keyHook != 0, retry: a.local.keyHook == 0 && a.prefs.MediaKey,
		loaded: a.manager.loaded, apps: a.manager.apps,
		busy: a.quick.busy, model: a.quick.model, modelAction: a.quick.modelAction, modelError: a.quick.modelError, notice: a.manager.notice,
		target: a.manager.target,
	}
}

func (v managerView) enabled(id uintptr) bool {
	if v.link.active {
		return v.link.enabled(id)
	}
	if id >= managerChoice && id < managerChoice+uintptr(len(managerBackends)) {
		return v.target != ""
	}
	if v.target != "" && id != managerModel && id != managerPick && id != managerClose && id != managerLink {
		return false
	}
	switch id {
	case idControl:
		return v.canSwitch
	case idPause:
		return v.canPause
	case managerSync:
		return v.loaded && v.apps.Sync.Installed
	case managerIME:
		return v.loaded && v.apps.IME.Installed
	case managerCheck, managerSchedule:
		return v.busy == 0 && v.loaded && v.apps.syncOK && v.apps.Sync.Running &&
			(!v.apps.schedule.Busy || id == managerSchedule && v.apps.schedule.Enabled)
	case managerPredict, managerAuto, managerBar, managerCorrection:
		return v.busy == 0 && v.loaded && v.apps.IME.Installed && v.apps.imeOK &&
			(id != managerAuto || v.apps.flags.Enabled)
	case managerModel, managerPick:
		if id == managerModel && v.target != "" && v.target == v.model.Backend {
			return false
		}
		return v.modelAction == "" && v.modelError == "" && !v.model.Conflict && v.model.Ready != v.model.Stopped
	case managerLink, idInbox, idLocalMedia, managerClose:
		return true
	}
	return false
}

func (v managerView) buttons() []managerButton {
	if v.link.active {
		return v.link.buttons()
	}
	return managerButtons[:]
}

func (v managerView) hit(c *cardSurface, x, y int) uintptr {
	px, py := (float64(x)+.5)/c.scale-cardMargin, (float64(y)+.5)/c.scale-cardMargin
	for _, b := range v.buttons() {
		if px >= float64(b.x) && px < float64(b.x+b.w) && py >= float64(b.y) && py < float64(b.y+b.h) && v.enabled(b.id) {
			return b.id
		}
	}
	return 0
}

func (v managerView) step(id uintptr, back bool) uintptr {
	buttons := v.buttons()
	n := len(buttons)
	at, delta := -1, 1
	if back {
		at, delta = 0, -1
	}
	for i, b := range buttons {
		if b.id == id {
			at = i
			break
		}
	}
	for range n {
		at = (at + delta + n) % n
		if b := buttons[at]; v.enabled(b.id) {
			return b.id
		}
	}
	return 0
}

func (c *cardSurface) managerLine(x, y, a, b, width float64, ink uint32) {
	dx, dy, r := a-x, b-y, width/2
	for j := c.coord(int(min(y, b)-r) - 1); j < c.coord(int(max(y, b)+r)+2); j++ {
		for i := c.coord(int(min(x, a)-r) - 1); i < c.coord(int(max(x, a)+r)+2); i++ {
			u, v := (float64(i)+.5)/c.scale-cardMargin-x, (float64(j)+.5)/c.scale-cardMargin-y
			t := min(1.0, max(0.0, (u*dx+v*dy)/(dx*dx+dy*dy)))
			alpha := .5 + (r-math.Hypot(u-t*dx, v-t*dy))*c.scale
			if alpha > 0 {
				k := j*c.width + i
				c.pixels[k] = tint(c.pixels[k], ink, alpha)
			}
		}
	}
}

func (c *cardSurface) managerArrow(y float64, ink uint32) {
	c.managerLine(330, y-4, 334, y, 1.8, ink)
	c.managerLine(330, y+4, 334, y, 1.8, ink)
}

func (c *cardSurface) managerCompanion(y int, status companionStatus, loaded, ime bool) {
	name, action, detail := "心狐同步", "打开", status.Detail
	cy := float64(y + 34)
	height := 112.
	if ime {
		height = 154
	}
	c.shape(16, float64(y), 340, height, 16, 0x302e41)
	if ime {
		name, action, detail = "心狐输入法", "设置", "输入引擎运行中"
		c.shape(30, cy-19, 38, 38, 12, 0x254849)
		c.label("中", 30, y+15, 38, 38, 21, 600, 0x92e7d7, 1)
	} else {
		c.shape(30, cy-19, 38, 38, 12, 0x463d66)
		for _, d := range []float64{-1, 1} {
			c.managerLine(49-8*d, cy-4*d, 49+8*d, cy-4*d, 2, 0xc9b7ff)
			c.managerLine(49+8*d, cy-4*d, 49+4*d, cy-8*d, 2, 0xc9b7ff)
		}
		if detail != "" {
			detail = "运行中 · " + detail
		} else {
			detail = "运行中"
		}
	}
	dot, ink := uint32(0x76d5b8), uint32(0xd9d5e8)
	switch {
	case !loaded:
		detail = "读取中…"
	case !status.Installed:
		detail = "未找到应用"
	case !status.Running:
		detail = "未运行"
		if ime {
			detail = "输入引擎未运行"
		} else {
			action = "启动"
		}
	}
	if !loaded || !status.Installed {
		action = ""
		ink = 0x77758c
	}
	if !loaded || !status.Installed || !status.Running {
		dot = 0x888398
	}
	c.label(name, 81, y+10, 192, 25, 16, 600, 0xf8f6ff, 0)
	c.shape(82, cy+9, 6, 6, 3, dot)
	c.label(detail, 95, y+34, 184, 24, 12, 400, 0xc3bdcf, 0)
	if action != "" {
		c.label(action, 278, y+17, 43, 34, 13, 500, ink, 2)
		c.managerArrow(cy, ink)
	}
}

func (c *cardSurface) drawManager(v managerView, icon uintptr) {
	c.drawBackdrop(managerW, managerH)
	c.managerLine(331, 31, 341, 41, 1.7, 0xd2c9db)
	c.managerLine(331, 41, 341, 31, 1.7, 0xd2c9db)
	if v.link.active {
		c.drawLinkMenu(v)
		return
	}
	if icon != 0 {
		sz := uintptr(c.coord(40) - c.coord(0))
		user.NewProc("DrawIconEx").Call(c.dc, uintptr(c.coord(18)), uintptr(c.coord(16)), icon, sz, sz, 0, 0, 3)
		gdi.NewProc("GdiFlush").Call()
		// GDI does not guarantee destination alpha for mask-based icons.
		for j := c.coord(16); j < c.coord(16)+int(sz); j++ {
			i := j*c.width + c.coord(18)
			for k := i; k < i+int(sz); k++ {
				c.pixels[k] |= 0xff000000
			}
		}
	}
	c.label("心狐管理", 67, 14, 200, 44, 21, 650, 0xfff8f5, 0)

	c.shape(16, 68, 340, 162, 17, 0x393443)
	c.shape(30, 84, 38, 38, 12, 0x5d4044)
	const peach = 0xffb99c
	c.shape(38, 94, 22, 15, 3, peach)
	c.shape(40, 96, 18, 11, 1, 0x5d4044)
	c.shape(48, 108, 2, 4, 0, peach)
	c.shape(43, 111, 12, 2, 1, peach)
	c.label("心狐互联", 81, 79, 176, 25, 16, 600, 0xfff6f2, 0)
	dot := uint32(0xf1b685)
	if v.connected {
		dot = 0x76d5b8
	}
	c.shape(82, 112, 6, 6, 3, dot)
	c.label(v.status, 95, 103, 182, 24, 12, 400, 0xd3c6d2, 0)
	c.label("更多", 278, 86, 43, 34, 13, 500, 0xffc4af, 2)
	c.managerArrow(103, 0xffc4af)
	for _, b := range managerButtons[1:4] {
		s, bg, ink := "收件区", uint32(0x4e475a), uint32(0xf6effb)
		if b.id == idControl {
			s, bg, ink = "切换屏幕", peach, 0x321e25
		}
		if b.id == idPause {
			s = v.pause
		}
		if !v.enabled(b.id) {
			bg, ink = 0x433d4c, 0xa49cad
		}
		c.shape(float64(b.x), float64(b.y), float64(b.w), float64(b.h), 10, bg)
		c.label(s, b.x, b.y, b.w, b.h, 13, 550, ink, 1)
	}
	c.label("媒体侧键", 32, 186, 66, 34, 14, 500, 0xeee6f1, 0)
	hint := "Scroll Lock"
	if v.retry {
		hint = "点此重试"
	}
	c.label(hint, 103, 186, 168, 34, 12, 400, 0xbfb4c9, 0)
	knob, bg, ink := 304., uint32(0x655e70), uint32(0xdcd4df)
	if v.media {
		knob, bg, ink = 322, peach, 0x402631
	}
	c.shape(301, 192, 40, 22, 11, bg)
	c.shape(knob, 195, 16, 16, 8, ink)
	if v.target == "" {
		c.managerCompanion(240, v.apps.Sync, v.loaded, false)
		c.managerCompanion(362, v.apps.IME, v.loaded, true)
	} else {
		c.drawModelChoices(v)
	}
	c.drawQuickControls(v)
}

// Reuse the rasterized panel during pointer motion. Only the target is tinted.
func (c *cardSurface) managerHighlight(v managerView, id uintptr, down bool) {
	for _, b := range v.buttons() {
		if b.id != id {
			continue
		}
		value, opacity := uint32(0xffffff), .105
		if down {
			value, opacity = 0x100c1a, .2
		}
		r := min(15., float64(b.h)/3)
		for j := c.coord(b.y); j < c.coord(b.y+b.h); j++ {
			for i := c.coord(b.x); i < c.coord(b.x+b.w); i++ {
				u := (float64(i)+.5)/c.scale - cardMargin - float64(b.x)
				v := (float64(j)+.5)/c.scale - cardMargin - float64(b.y)
				d := roundDistance(u, v, float64(b.w), float64(b.h), r)
				if d < 0 {
					k := j*c.width + i
					c.pixels[k] = tint(c.pixels[k], value, opacity*min(1., -d*c.scale))
				}
			}
		}
		return
	}
}
