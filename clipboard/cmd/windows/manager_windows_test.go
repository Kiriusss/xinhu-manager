package main

import (
	"runtime"
	"slices"
	"testing"
	"time"
)

func TestManagerLabelsAndNavigation(t *testing.T) {
	a := &app{hasPair: true}
	a.state.Status, a.state.Address = "connected", "100.64.1.45"
	a.state.Code = "000123"
	a.clipStatus = "private"
	v := a.managerView()
	if v.status != "已连接 Mac · Tailscale" || !v.canPause || v.canSwitch || v.enabled(managerSync) || v.enabled(managerIME) {
		t.Fatal("unavailable controls or connection label", v)
	}
	if v.step(0, true) != managerClose || v.step(0, false) != managerLink || v.step(managerLink, false) != idPause ||
		v.step(idLocalMedia, false) != managerClose || v.step(managerClose, false) != managerLink {
		t.Fatal("navigation should skip disabled actions")
	}
	a.prefs.Paused = true
	v = a.managerView()
	if v.status != "已暂停" || v.pause != "恢复同步" {
		t.Fatal(v)
	}
	a.prefs.Paused = false
	a.state.Status = "confirm"
	if a.managerView().canPause {
		t.Fatal("must not cancel a pairing attempt from the popup")
	}
	a.manager.loaded = true
	a.manager.apps.IME.Installed = true
	v = a.managerView()
	if v.step(idLocalMedia, false) != managerIME || v.enabled(managerSync) || v.enabled(0xdead) {
		t.Fatal("missing app or unknown command")
	}
}

func TestManagerLocationAndHits(t *testing.T) {
	v := managerView{canSwitch: true, canPause: true, loaded: true}
	v.apps.Sync.Installed, v.apps.IME.Installed = true, true
	v.apps.syncOK, v.apps.Sync.Running, v.apps.imeOK, v.apps.flags.Enabled = true, true, true, true
	v.model = modelStatus{Backend: "Strata", Stopped: true}
	for _, work := range []rect{{-2560, -36, 0, 1340}, {0, 0, 3840, 2088}, {32, -768, 1400, -70}, {0, 0, 800, 520}} {
		for _, dpi := range []int{96, 120, 144, 192, 288, 384} {
			for _, p := range [][2]int32{{work.left - 10, work.top}, {work.right - 22, work.bottom + 28}} {
				point, w, h, s := managerPlacement(work, int(p[0]), int(p[1]), dpi)
				if s == 0 || point[0] < work.left || point[1] < work.top || point[0]+int32(w) > work.right || point[1]+int32(h) > work.bottom {
					t.Fatalf("bad placement %v %v %v", work, point, s)
				}
				c := cardSurface{scale: s}
				if v.hit(&c, 0, 0) != 0 {
					t.Fatal("shadow is clickable")
				}
				for _, b := range managerButtons {
					v.target = ""
					if b.id >= managerChoice && b.id < managerChoice+uintptr(len(managerBackends)) {
						v.target = v.model.Backend
					}
					if id := v.hit(&c, c.coord(b.x+b.w/2), c.coord(b.y+b.h/2)); id != b.id {
						t.Fatalf("dpi=%d click=%d want=%d", dpi, id, b.id)
					}
				}
			}
		}
	}
}

func TestManagerLinkNavigationAndHits(t *testing.T) {
	a := &app{}
	a.hub.screens = make([]display, linkPageSize+2)
	for _, sub := range []uintptr{0, idScreen, idSide, idWheel, idMotionRate, idShortcut, idInput, idShot} {
		a.manager.link = linkMenu{active: true, sub: sub}
		v := a.managerView()
		if v.enabled(idOpen) || v.enabled(managerLink) || v.enabled(managerChoice) || v.enabled(managerModel) ||
			v.step(0, false) != managerBack || v.step(0, true) != managerClose {
			t.Fatal("page boundaries", sub)
		}
		if sub == idScreen {
			if !v.enabled(managerNextPage) || v.enabled(managerPrevPage) {
				t.Fatal("first screen page")
			}
			a.manager.link.first = linkPageSize
			v = a.managerView()
			if !v.enabled(managerPrevPage) || v.enabled(managerNextPage) || v.enabled(managerOption+2) {
				t.Fatal("last screen page")
			}
		}
		for _, scale := range []float64{.75, 1, 1.25, 1.5, 2, 3, 4} {
			c := cardSurface{scale: scale}
			for _, b := range v.buttons() {
				got := v.hit(&c, c.coord(b.x+b.w/2), c.coord(b.y+b.h/2))
				if (v.enabled(b.id) && got != b.id) || (!v.enabled(b.id) && got != 0) {
					t.Fatalf("menu=%d scale=%g hit=%d button=%d", sub, scale, got, b.id)
				}
			}
		}
	}
}

func TestManagerDirectControls(t *testing.T) {
	v := managerView{loaded: true}
	v.apps.Sync.Running, v.apps.syncOK, v.apps.IME.Installed, v.apps.imeOK = true, true, true, true
	if !v.enabled(managerCheck) || !v.enabled(managerPredict) || v.enabled(managerAuto) {
		t.Fatal("switch dependencies")
	}
	call := ""
	mock := func(s string) (syncStatus, error) { call += s; return syncStatus{}, nil }
	for _, tc := range []struct {
		id      uintptr
		enabled bool
		want    string
	}{{managerCheck, false, "check"}, {managerSchedule, true, "pause"}, {managerSchedule, false, "resume"}} {
		call = ""
		v.apps.schedule.Enabled = tc.enabled
		managerChangeRequest(tc.id, v.apps, mock, nil)
		if call != tc.want {
			t.Fatalf("got %q want %q", call, tc.want)
		}
	}
	v.apps.schedule = syncStatus{Enabled: true, Busy: true}
	if v.enabled(managerCheck) || !v.enabled(managerSchedule) {
		t.Fatal("permit pause but no duplicate check")
	}
	v.busy = managerSchedule
	if v.enabled(managerSchedule) {
		t.Fatal("already pending")
	}
	v.busy = 0
	v.apps.flags.Enabled = true
	for id := uintptr(managerPredict); id <= managerCorrection; id++ {
		fired := 0
		managerChangeRequest(id, v.apps, nil, func(i int, old, next bool) error {
			if i != int(id-managerPredict) || next == old || old != (id == managerPredict) {
				t.Fatal("wrong IME switch")
			}
			fired++
			return nil
		})
		if fired != 1 {
			t.Fatal("expected one edit")
		}
	}
	v.model = modelStatus{Backend: "LlamaCpp", Ready: true}
	if !v.enabled(managerPick) || !v.enabled(managerModel) {
		t.Fatal("expected start/stop and chooser")
	}
	v.target = v.model.Backend
	if v.enabled(managerCheck) || v.enabled(managerModel) || !v.enabled(managerChoice+4) {
		t.Fatal("picker leaked a click")
	}
	v.target = "Strata"
	if !v.enabled(managerModel) {
		t.Fatal("cannot confirm new target")
	}
	v.modelAction = "switch"
	if v.enabled(managerModel) {
		t.Fatal("replayed switch")
	}
}

// Exercise only our own hidden window. No app is opened and no real input,
// clipboard, connection or media state is changed.
func TestManagerHiddenWindow(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	instance, _, _ := kernel.NewProc("GetModuleHandleW").Call(0)
	a := &app{instance: instance, dpi: 120}
	m := &a.manager
	pos, w, h, s := managerPlacement(rect{-1920, 0, 0, 1050}, -40, 1075, a.dpi)
	m.point = pos
	m.frame = newSurface(w, h, s)
	m.hwnd = a.newManagerWindow()
	defer user.NewProc("UnregisterClassW").Call(m.class, instance)
	defer a.closeManager()
	if m.frame == nil || m.hwnd == 0 || !a.paintManager() {
		t.Fatal("hidden frame")
	}
	if shown, _, _ := padVisible.Call(m.hwnd); shown != 0 {
		t.Fatal("test window became visible")
	}
	if m.view.enabled(managerSync) {
		t.Fatal("premature launch")
	}
	m.pending = make(chan companionApps, 1)
	m.pending <- companionApps{Sync: companionStatus{Installed: true, Running: true, Detail: "自动检查已启用"}}
	a.finishManagerRead()
	if !m.view.enabled(managerSync) || m.view.enabled(managerIME) || !slices.Equal(m.base, m.frame.pixels) {
		t.Fatal("status refresh")
	}
	send.Call(m.hwnd, 0x100, 40, 0)
	if m.hot != managerLink || slices.Equal(m.base, m.frame.pixels) {
		t.Fatal("keyboard highlight")
	}
	send.Call(m.hwnd, 0x100, 38, 0)
	if m.hot != managerClose {
		t.Fatal("backward navigation")
	}
	// Click the title and the right-hand affordance. Each must navigate
	// inside this exact popup, with no native settings window or timer reset.
	popup, frame := m.hwnd, m.frame
	m.pending = make(chan companionApps, 1)
	a.quick.nextModel = time.Now().Add(time.Hour)
	a.prefs.Text = true
	click := func(x, y int) {
		xy := uintptr(frame.coord(x)) | uintptr(frame.coord(y))<<16
		send.Call(popup, 0x201, 1, xy)
		send.Call(popup, 0x202, 0, xy)
	}
	for _, x := range []int{105, 332} {
		click(x, 102)
		if m.hwnd != popup || m.frame != frame || !m.view.link.active || m.view.enabled(idOpen) || m.view.enabled(managerSync) || m.pressed != 0 {
			t.Fatal("title did not navigate in place")
		}
		click(70, 424)
		if m.view.link.note == "" || !a.prefs.Text {
			t.Fatal("must keep at least one clipboard type without a dialog")
		}
		click(200, 126)
		if m.view.link.sub != idShortcut || m.view.enabled(idFiles) || !m.view.enabled(managerOption) {
			t.Fatal("shortcut list leaked a click")
		}
		send.Call(popup, 0x100, 27, 0)
		if m.view.link.sub != 0 || !m.view.link.active || m.hot != idShortcut {
			t.Fatal("escape must pop just one level")
		}
		if x == 105 {
			click(36, 36)
		} else {
			send.Call(popup, 0x100, 27, 0)
		}
		if m.hwnd != popup || m.frame != frame || m.view.link.active || m.hot != managerLink || !m.view.enabled(managerSync) {
			t.Fatal("back did not restore the original panel")
		}
	}
	if shown, _, _ := padVisible.Call(popup); shown != 0 {
		t.Fatal("navigation changed window visibility")
	}
	closeXY := uintptr(m.frame.coord(336)) | uintptr(m.frame.coord(36))<<16
	send.Call(m.hwnd, 0x201, 1, closeXY)
	send.Call(m.hwnd, 0x200, 1, 0)
	send.Call(m.hwnd, 0x202, 0, closeXY)
	if m.hwnd == 0 || m.pressed != 0 {
		t.Fatal("drag fired close")
	}
	stale := make(chan companionApps, 1)
	m.pending = stale
	send.Call(m.hwnd, 0x201, 1, closeXY)
	send.Call(m.hwnd, 0x202, 0, closeXY)
	stale <- companionApps{IME: companionStatus{Installed: true}}
	a.finishManagerRead()
	if m.hwnd != 0 || m.base != nil || m.frame != nil || m.pending != nil || m.loaded {
		t.Fatal("closed popup retained state")
	}
	// Reopening reuses the registered class, with no stale app status.
	m.hwnd = a.newManagerWindow()
	if m.hwnd == 0 {
		t.Fatal("reopen")
	}
	send.Call(m.hwnd, 0x100, 27, 0)
	if m.hwnd != 0 {
		t.Fatal("escape")
	}
}
