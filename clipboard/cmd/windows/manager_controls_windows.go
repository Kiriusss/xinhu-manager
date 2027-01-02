package main

import "strconv"

func (c *cardSurface) drawModelChoices(v managerView) {
	c.shape(16, 240, 340, 276, 16, 0x302e41)
	for _, b := range managerButtons {
		if b.id < managerChoice || b.id >= managerChoice+uintptr(len(managerBackends)) {
			continue
		}
		key := managerBackends[b.id-managerChoice]
		item := modelBackends[key]
		y := float64(b.y)
		color := uint32(0x79768a)
		if key == v.target {
			color = 0xffcb9b
			c.shape(26, y, 320, 48, 11, 0x53433c)
		}
		c.shape(37, y+17, 14, 14, 7, color)
		c.shape(39, y+19, 10, 10, 5, 0x302e41)
		if key == v.target {
			c.shape(41, y+21, 6, 6, 3, color)
		}
		c.label(item.name, 61, b.y, 178, b.h, 14, 550, 0xeeeaf4, 0)
		if key == v.model.Backend {
			c.label("当前", 238, b.y, 44, b.h, 12, 500, 0xffd4a6, 1)
		}
		c.label(strconv.Itoa(item.port), 285, b.y, 46, b.h, 12, 400, 0xc7bfce, 2)
	}
}

func (c *cardSurface) compactButton(b managerButton, s string, bg, ink uint32, enabled bool) {
	if !enabled {
		bg, ink = 0x3a374b, 0xa29bb3
	}
	c.shape(float64(b.x), float64(b.y), float64(b.w), float64(b.h), 10, bg)
	c.label(s, b.x, b.y, b.w, b.h, 13, 550, ink, 1)
}

func (c *cardSurface) imeSwitch(b managerButton, v managerView) {
	label := [...]string{"AI 联想", "自动联想", "悬浮状态栏", "拼写纠错"}[b.id-managerPredict]
	on, enabled := imeValue(v.apps.flags, b.id), v.enabled(b.id)
	ink, bg, knob := uint32(0xeeeaf4), uint32(0x6e677e), uint32(0xeeeaf4)
	x := float64(b.x + 110)
	if on {
		bg, knob = 0x8aded0, 0x17463c
	}
	if !enabled {
		ink, knob = 0xa59caf, 0xb5adc2
		if on {
			bg = 0x47615e
		} else {
			bg = 0x4a465b
		}
	}
	c.shape(float64(b.x), float64(b.y), float64(b.w), float64(b.h), 10, 0x3b394e)
	c.label(label, b.x+11, b.y, 94, b.h, 13, 500, ink, 0)
	y := float64(b.y + 9)
	if !v.apps.imeOK {
		c.shape(x+12, y+8, 10, 2, 1, ink)
		return
	}
	c.shape(x, y, 33, 18, 9, bg)
	if on {
		x += 15
	}
	c.shape(x+2.5, y+2.5, 13, 13, 6.5, knob)
}

func (c *cardSurface) drawQuickControls(v managerView) {
	c.shape(16, 526, 340, 70, 16, 0x302e41)
	c.shape(30, 542, 38, 38, 12, 0x534334)
	const gold = 0xffd09b
	for _, u := range []float64{44, 49, 54} {
		c.shape(u-1, 550, 2, 22, 1, gold)
		c.shape(38, 560+u-49, 22, 2, 1, gold)
	}
	c.shape(40, 552, 18, 18, 4, gold)
	c.shape(42, 554, 14, 14, 3, 0x534334)
	c.shape(45, 557, 8, 8, 2, gold)
	title, detail, action := "本地大模型", v.model.Name, "启动"
	state := v.model.State
	dot := uint32(0xaaa2bb)
	if v.model.Ready {
		action = "停止"
		dot = 0x8adeca
	}
	if v.modelError != "" {
		detail = v.modelError
		state = ""
	}
	if detail == "" {
		detail = "正在读取模型状态…"
	}
	switch v.modelAction {
	case "start":
		action, state = "启动中", "启动中"
	case "stop":
		action, state = "停止中", "停止中"
	case "switch":
		action, state = "切换中", "切换中"
	}
	if !v.model.Ready && !v.model.Stopped && v.model.State != "" {
		action = v.model.State
	}
	if v.target != "" {
		title, detail, state, action = "选择模型", modelBackends[v.target].name, "", "确认切换"
		if v.target == v.model.Backend {
			action = "当前模型"
		}
	}
	c.label(title, 81, 537, 118, 25, 16, 600, 0xfff6ed, 0)
	if v.enabled(managerPick) {
		hint := "选择  ▾"
		if v.target != "" {
			hint = "收起  ▴"
		}
		c.label(hint, 181, 537, 66, 25, 12, 500, gold, 2)
	}
	if state != "" {
		detail += " · " + state
	}
	c.shape(82, 570, 6, 6, 3, dot)
	c.label(detail, 95, 561, 165, 24, 12, 400, 0xd5ccda, 0)
	for _, b := range managerButtons {
		if v.target != "" && b.id != managerModel {
			continue
		}
		switch b.id {
		case managerCheck, managerSchedule:
			s := "立即检查"
			if b.id == managerSchedule {
				if v.apps.schedule.Enabled {
					s = "暂停自动检查"
				} else {
					s = "恢复自动检查"
				}
				if !v.apps.syncOK {
					s = "自动检查"
				}
			} else if v.apps.schedule.Busy {
				s = "检查中…"
			}
			if v.busy == b.id {
				s = "处理中…"
			}
			c.compactButton(b, s, 0x50466f, 0xeae1ff, v.enabled(b.id))
		case managerPredict, managerAuto, managerBar, managerCorrection:
			c.imeSwitch(b, v)
		case managerModel:
			c.compactButton(b, action, 0x594637, gold, v.enabled(b.id))
		}
	}
	notice := v.notice
	if v.target != "" {
		notice = "选择模型后点击确认切换  ·  Esc 返回"
		if v.target != v.model.Backend {
			notice = "将启动所选模型，保留各模型的上下文和 DSH 偏好"
			if v.model.Ready {
				notice = "将先停止 " + v.model.Name + "，再启动所选模型"
			}
		}
	}
	if notice == "" && v.loaded && v.apps.IME.Installed && !v.apps.imeOK {
		notice = "输入法配置不可用，请打开设置检查"
	}
	if notice == "" {
		notice = "点击应用名称打开详情  ·  Esc 收起"
	}
	c.label(notice, 16, 598, 340, 30, 12, 400, 0xc1b8cd, 1)
}
