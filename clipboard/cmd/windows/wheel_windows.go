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
	if h.choosing || h.requesting || h.phase != padOff || h.receiver.Running() {
		return
	}
	h.choosing = true
	defer func() { h.choosing = false; a.render() }()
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
	i := a.popup(h.wheelButton, steps)
	if i < 0 || i >= len(steps) {
		return
	}
	next := a.prefs
	next.WheelPercent = desk.WheelSteps[i]
	a.persist(next)
}
