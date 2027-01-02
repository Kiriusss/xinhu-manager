package main

import (
	"fmt"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

func (a *app) chooseMotionRate() {
	h := &a.hub
	if !h.canChangeSwitch() {
		return
	}
	labels := make([]string, len(desk.MotionRates))
	for i, hz := range desk.MotionRates {
		label := fmt.Sprintf("指针发送上限　%d Hz", hz)
		if hz == desk.DefaultMotionRate {
			label += "　默认"
		}
		if hz == desk.MotionRate(a.prefs.MotionHz, true) {
			label = "✓  " + label
		}
		labels[i] = label
	}
	h.choosing = true
	idx := a.popup(h.rateButton, labels)
	h.choosing = false
	a.applyMotionRate(idx)
	a.render()
}

func (a *app) applyMotionRate(idx int) {
	h := &a.hub
	if !h.canChangeSwitch() || idx < 0 || idx >= len(desk.MotionRates) {
		return
	}
	next := a.prefs
	next.MotionHz = desk.MotionRates[idx]
	if !a.persist(next) {
		return
	}
	h.inputStatus = ""
	if a.sharingAllowed() && !a.state.FastMotion && next.MotionHz > 125 {
		h.inputStatus = "已保存选择。当前连接的指针发送上限为 125 Hz。"
	}
}
