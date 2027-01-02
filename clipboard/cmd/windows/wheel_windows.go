package main

import (
	"strconv"
	"xinhu/clipboard/cmd/windows/internal/desk"
)

func wheelLabel(rate int) string {
	return strconv.FormatFloat(float64(desk.WheelRate(rate))/100, 'f', -1, 64) + "×"
}

func (a *app) chooseWheel() {
	h := &a.hub
	if !h.canChangeSwitch() {
		return
	}
	steps := make([]string, len(desk.WheelSteps))
	for i, rate := range desk.WheelSteps {
		label := wheelLabel(rate)
		switch rate {
		case 100:
			label += "　原速"
		case 200:
			label += "　默认"
		}
		if rate == desk.WheelRate(a.prefs.WheelPercent) {
			label = "✓  " + label
		}
		steps[i] = label
	}
	h.choosing = true
	idx := a.popup(h.wheelButton, steps)
	h.choosing = false
	a.applyWheel(idx)
	a.render()
}

func (a *app) applyWheel(idx int) {
	if !a.hub.canChangeSwitch() || idx < 0 || idx >= len(desk.WheelSteps) {
		return
	}
	next := a.prefs
	next.WheelPercent = desk.WheelSteps[idx]
	a.persist(next)
}
