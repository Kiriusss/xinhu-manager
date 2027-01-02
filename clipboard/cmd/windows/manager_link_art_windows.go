package main

var (
	linkBack    = managerButton{managerBack, 16, 16, 40, 40}
	linkClose   = managerButton{managerClose, 316, 16, 40, 40}
	linkButtons = []managerButton{
		linkBack,
		{idShortcut, 24, 108, 324, 38},
		{idScreen, 24, 146, 324, 38},
		{idSide, 24, 184, 324, 38},
		{idMotionRate, 24, 222, 324, 38},
		{idWheel, 24, 260, 324, 38},
		{idInput, 28, 304, 154, 38},
		{idEdgeSwitch, 190, 304, 154, 38},
		{idText, 28, 405, 100, 38},
		{idImages, 136, 405, 100, 38},
		{idFiles, 244, 405, 100, 38},
		{idMonitor, 28, 506, 154, 36},
		{idAudio, 190, 506, 154, 36},
		{idShot, 28, 548, 154, 36},
		{idAction, 190, 548, 154, 36},
		linkClose,
	}
	linkOptions = func() []managerButton {
		items := []managerButton{linkBack}
		for i := range linkPageSize {
			items = append(items, managerButton{managerOption + uintptr(i), 28, 118 + 58*i, 316, 52})
		}
		return append(items, managerButton{managerPrevPage, 28, 536, 154, 38},
			managerButton{managerNextPage, 190, 536, 154, 38}, linkClose)
	}()
	linkGrant = []managerButton{linkBack, {managerGrant, 36, 312, 300, 44}, linkClose}
)

func (v linkMenuView) buttons() []managerButton {
	if v.sub == 0 {
		return linkButtons
	}
	if v.total != 0 || v.sub == idScreen {
		return linkOptions
	}
	return linkGrant
}

var linkLabels = map[uintptr]string{
	idShortcut: "切屏快捷键", idScreen: "Windows 屏幕", idSide: "Mac 位置",
	idMotionRate: "指针发送上限", idWheel: "滚轮灵敏度",
	idInput: "双向跨屏", idEdgeSwitch: "边缘切换",
	idText: "文字", idImages: "图片", idFiles: "文件",
	idMonitor: "硬件监控", idAudio: "系统声音", idShot: "主屏截图", idAction: "快捷操作",
}

func (c *cardSurface) drawLinkMenu(view managerView) {
	v := view.link
	const peach = 0xffb99c
	c.shape(16, 16, 40, 40, 13, 0x493c4b)
	c.managerLine(39, 29, 32, 36, 2, peach)
	c.managerLine(39, 43, 32, 36, 2, peach)
	title := "心狐互联"
	if v.sub != 0 {
		title = linkLabels[v.sub]
	}
	c.label(title, 68, 14, 238, 44, 20, 650, 0xfff8f5, 0)

	if v.sub != 0 {
		if v.total != 0 || v.sub == idScreen {
			c.drawLinkOptions(v)
		} else {
			c.drawLinkGrant(v)
		}
		return
	}
	c.shape(16, 68, 340, 286, 17, 0x393443)
	c.label("键鼠跨屏", 32, 73, 108, 34, 16, 600, 0xfff6f2, 0)
	ink := uint32(0xd8b7a8)
	if view.connected {
		ink = 0x8ee2cb
	}
	c.label(view.status, 145, 73, 193, 34, 12, 500, ink, 2)
	c.shape(16, 364, 340, 91, 17, 0x302e41)
	c.label("剪贴板与文件", 32, 369, 172, 34, 16, 600, 0xf6f1fd, 0)
	c.label("同步内容", 198, 369, 140, 34, 12, 400, 0xc8b8e9, 2)
	c.shape(16, 465, 340, 131, 17, 0x302e41)
	c.label("临时共享", 32, 470, 125, 34, 16, 600, 0xf6f1fd, 0)
	detail := "仅本次连接"
	if !v.canShare {
		detail = "需局域网连接"
	}
	c.label(detail, 166, 470, 172, 34, 12, 400, 0xb3cfcf, 2)
	for _, b := range linkButtons {
		var value string
		switch b.id {
		case managerBack, managerClose:
			continue
		case idShortcut:
			value = v.shortcut
		case idScreen:
			value = v.screen
		case idSide:
			value = v.side
		case idMotionRate:
			value = v.rate
		case idWheel:
			value = v.wheel
		default:
			c.linkSwitch(b, v)
			continue
		}
		fg, accent := uint32(0xeee6f1), uint32(0xffc4af)
		arrow := 17
		if !v.enabled(b.id) {
			fg, accent, arrow = 0xb6afc1, 0xb6afc1, 0
		} else {
			c.managerArrow(float64(b.y+b.h/2), accent)
		}
		c.label(linkLabels[b.id], 34, b.y, 115, b.h, 14, 500, fg, 0)
		c.label(value, 150, b.y, 187-arrow, b.h, 13, 500, accent, 2)
		if b.id != idWheel {
			c.shape(34, float64(b.y+b.h)-.5, 304, 1, .5, 0x484252)
		}
	}
	notice := v.note
	if notice == "" {
		notice = "设置自动保存  ·  Esc 返回"
		if v.duplex && !v.ready {
			notice = "双向跨屏尚未就绪，请检查两端连接和授权"
		}
		if !v.canEdit {
			notice = "请先结束跨屏，再调整键鼠设置"
		}
	}
	c.label(notice, 16, 598, 340, 30, 12, 400, 0xcfc6d9, 1)
}

func (c *cardSurface) linkSwitch(b managerButton, v linkMenuView) {
	fg, bg, knob := uint32(0xf6f0fa), uint32(0x716c81), uint32(0xeeeaf4)
	x, y := float64(b.x+b.w-44), float64(b.y+b.h/2-9)
	if v.on(b.id) {
		x += 15
		bg, knob = 0x8aded0, 0x17463c
		switch b.id {
		case idInput, idEdgeSwitch:
			bg, knob = 0xffb99c, 0x402631
		case idText, idImages, idFiles:
			bg, knob = 0xcab6ff, 0x3d2f5b
		}
	}
	if !v.enabled(b.id) {
		fg, bg, knob = 0xafa6be, 0x504c60, 0xa29aad
	}
	c.shape(float64(b.x), float64(b.y), float64(b.w), float64(b.h), 10, 0x444054)
	c.label(linkLabels[b.id], b.x+11, b.y, b.w-55, b.h, 13, 500, fg, 0)
	c.shape(float64(b.x+b.w-44), y, 33, 18, 9, bg)
	c.shape(x+2.5, y+2.5, 13, 13, 6.5, knob)
}

func (c *cardSurface) drawLinkOptions(v linkMenuView) {
	hint := "选择后立即生效"
	switch v.sub {
	case idShortcut:
		hint = "关闭附加快捷键后仍可用 Ctrl + 反引号切屏"
	case idSide:
		hint = "选择 Mac 相对于这台电脑的方向"
	case idScreen:
		hint = "选择此电脑用于跨屏的显示器"
	case idWheel:
		hint = "仅调整跨屏时的滚轮速度"
	case idMotionRate:
		hint = "设置发送到 Mac 的指针更新频率上限"
		if v.limited {
			hint = "当前连接最高支持 125 Hz，更高设置会保留"
		}
	}
	if !v.available(v.sub) {
		hint = "当前无法更改，请返回重新选择"
	}
	h := float64(60 + min(v.total-v.first, linkPageSize)*58)
	if v.total > linkPageSize {
		h = 520
	}
	c.shape(16, 68, 340, h, 17, 0x363243)
	c.label(hint, 30, 74, 316, 36, 13, 400, 0xd6c9dc, 0)
	for _, b := range linkOptions {
		switch b.id {
		case managerBack, managerClose:
			continue
		case managerNextPage, managerPrevPage:
			if v.total > linkPageSize {
				s := "上一页"
				if b.id == managerNextPage {
					s = "下一页"
				}
				c.compactButton(b, s, 0x50485c, 0xffefea, v.enabled(b.id))
			}
			continue
		}
		i := int(b.id - managerOption)
		if v.items[i] == "" {
			continue
		}
		bg, fg := uint32(0x444054), uint32(0xf0eaf6)
		selected := v.first+i == v.selected
		if selected {
			bg, fg = 0x5c4146, 0xffc4af
		}
		if !v.enabled(b.id) {
			fg = 0xada5bc
		}
		c.shape(float64(b.x), float64(b.y), float64(b.w), float64(b.h), 12, bg)
		c.label(v.items[i], b.x+16, b.y, b.w-64, b.h, 15, 550, fg, 0)
		if selected {
			y := float64(b.y + b.h/2)
			c.managerLine(309, y, 314, y+5, 2, fg)
			c.managerLine(314, y+5, 324, y-5, 2, fg)
		}
	}
	c.label("选择后自动返回  ·  Esc 取消", 16, 598, 340, 30, 12, 400, 0xcfc6d9, 1)
}

func (c *cardSurface) drawLinkGrant(v linkMenuView) {
	description, detail := "", "仅对本次连接有效，断开后自动关闭。"
	switch v.sub {
	case idInput:
		description = "两台电脑都可以用自己的键鼠控制对方。"
		detail = "记住这对设备，重连或解锁后自动恢复。"
	case idMonitor:
		description = "允许 Mac 查看本机的硬件运行状态。"
	case idAudio:
		description = "允许 Mac 接收此电脑播放的系统声音。"
	case idShot:
		description = "允许 Mac 请求此电脑的主屏幕截图。"
	case idAction:
		description = "允许 Mac 发起快捷操作，执行前需本机确认。"
	}
	c.shape(16, 122, 340, 254, 17, 0x393443)
	c.label("开启"+linkLabels[v.sub]+"？", 36, 146, 300, 34, 19, 600, 0xfff6f2, 0)
	c.label(description, 36, 192, 300, 26, 13, 400, 0xf0eaf6, 0)
	c.label(detail, 36, 220, 300, 26, 13, 400, 0xf0eaf6, 0)
	hint := "点击左上角或按 Esc 取消"
	if !v.canGrant {
		hint = "连接或权限已变化，请返回重新选择"
	}
	c.label(hint, 36, 262, 300, 30, 13, 500, 0xffc4af, 0)
	c.compactButton(linkGrant[1], "确认开启", 0xffb99c, 0x321e25, v.canGrant)
}
