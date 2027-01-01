package winmedia

import (
	"math"
	"slices"
	"testing"
	"unsafe"
)

type testDesktop struct {
	x, y               int
	status             error
	noMotion, failSend bool
	actions            []inputEvent
	last               target
}

func (d *testDesktop) check(x, y int, t target) error {
	d.last = t
	if t != initial && (d.x != x || d.y != y) {
		return errTakeover
	}
	return d.status
}
func (d *testDesktop) position(x, y int) bool {
	d.x, d.y = x, y
	return !d.noMotion
}
func (d *testDesktop) send(actions []inputEvent) bool {
	if d.failSend {
		d.failSend = false
		return false
	}
	d.actions = append(d.actions, actions...)
	return true
}
func startVisit(t *testing.T) (*Input, *testDesktop) {
	t.Helper()
	d := &testDesktop{}
	visit, err := startInput(d, [4]int{-2560, 140, 0, 1580}, "left", 0.5)
	if err != nil {
		t.Fatal(err)
	}
	return visit, d
}
func TestInputCrossAndReturn(t *testing.T) {
	for _, m := range []struct {
		edge   string
		dx, dy int
	}{{"top", 0, -13}, {"bottom", 0, 13}, {"left", -13, 0}, {"right", 13, 0}} {
		for i := 0; i < 250; i++ {
			d := &testDesktop{}
			pos := float64(i) / 249
			visit, err := startInput(d, [4]int{-2560, 140, 0, 1580}, m.edge, pos)
			if err != nil {
				t.Fatal(err)
			}
			visit.SetEdgeReturn(true)
			if _, exit, err := visit.Move(-m.dx, -m.dy); exit || err != nil {
				t.Fatal("instant bounce")
			}
			if err := visit.Button(0, true); err != nil {
				t.Fatal(err)
			}
			returned, exit, err := visit.Move(2*m.dx, 2*m.dy)
			if err != nil || !exit || math.Abs(returned-pos) > .0005 || visit.Check() == nil {
				t.Fatalf("did not return %v", m)
			}
			want := []inputEvent{mouseButton(0, true), mouseButton(0, false)}
			if !slices.Equal(want, d.actions) {
				t.Fatal("buttons still held")
			}
		}
	}
}

func TestManualVisitKeepsEdgeAndEscape(t *testing.T) {
	v, d := startVisit(t)
	v.SetEdgeReturn(false)
	for range 3 {
		if _, back, err := v.Move(-200, 0); err != nil || back || d.x != v.bounds[0] {
			t.Fatal("manual visit returned at edge")
		}
	}
	want := []inputEvent{keyEvent(0x1b, true), keyEvent(0x1b, false)}
	if v.Key(0x1b, true) != nil || v.Key(0x1b, false) != nil || !slices.Equal(d.actions, want) || v.Check() != nil {
		t.Fatal("Escape was not delivered as an ordinary key pair")
	}
	if _, back, err := v.Move(50, 0); err != nil || back || d.x != v.bounds[0]+50 {
		t.Fatal("visit lost after Escape")
	}
}

func TestInputValidation(t *testing.T) {
	good := [4]int{0, 0, 1920, 1080}
	for _, tc := range []struct {
		r    [4]int
		edge string
		pos  float64
	}{{good, "", 0}, {good, "right", math.NaN()}, {good, "right", 1.01}, {good, "left", -1}, {[4]int{0, 0, 1, 63}, "top", 0}, {[4]int{0, 0, 1 << 30, 128}, "top", 1}} {
		if s, err := startInput(&testDesktop{}, tc.r, tc.edge, tc.pos); s != nil || err == nil {
			t.Fatal("accepted invalid entry")
		}
	}
	d := &testDesktop{status: errForeground}
	if s, err := startInput(d, good, "right", .2); s != nil || err != errForeground || d.x != 0 || d.y != 0 {
		t.Fatal("opened on forbidden desktop")
	}
	for _, key := range []int{-2, 0, 1, 0x5b, 0x5c, 0xe5, 0xe7, 0xff, 0x100} {
		v, d := startVisit(t)
		if v.Key(key, true) == nil || v.Check() == nil || len(d.actions) > 0 {
			t.Fatalf("accepted invalid key %d", key)
		}
	}
	for _, button := range []int{-1, 5, 999} {
		v, d := startVisit(t)
		if v.Button(button, true) == nil || v.Check() == nil || len(d.actions) > 0 {
			t.Fatal("accepted invalid button")
		}
	}
	v, _ := startVisit(t)
	if _, _, err := v.Move(9000, 0); err == nil {
		t.Fatal("accepted invalid movement")
	}
	v, _ = startVisit(t)
	if err := v.Scroll(-20000, 0); err == nil {
		t.Fatal("accepted invalid scroll")
	}
}

func TestInputStopsAndReleases(t *testing.T) {
	for _, cause := range []string{"cursor", "desktop", "partial", "cancel", "warp"} {
		v, d := startVisit(t)
		if v.Key(0xa2, true) != nil || v.Key(0xa2, true) != nil || d.last != keyboard ||
			v.Key('Z', false) != nil || v.Key('A', true) != nil || v.Button(1, true) != nil ||
			v.Button(1, true) != nil || d.last != pointer {
			t.Fatal("input rejected")
		}
		switch cause {
		case "cursor":
			d.x++
			if v.Check() != errTakeover {
				t.Fatal("missed local input")
			}
		case "desktop":
			d.status = errForeground
			if v.Button(0, true) != errForeground {
				t.Fatal("missed window switch")
			}
		case "partial":
			d.failSend = true
			if v.Key('B', true) == nil {
				t.Fatal("send failure")
			}
		case "cancel":
			v.Close()
		case "warp":
			d.noMotion = true
			if _, _, err := v.Move(3, 5); err == nil {
				t.Fatal("move failure")
			}
		}
		v.Close()
		if v.Key('Q', true) == nil || v.Scroll(0, 120) == nil {
			t.Fatal("closed session accepted input")
		}
		want := []inputEvent{keyEvent(0xa2, true), keyEvent('A', true), mouseButton(1, true), mouseButton(1, false), keyEvent('A', false), keyEvent(0xa2, false)}
		if !slices.Equal(want, d.actions) {
			t.Fatalf("%s: bad event sequence %v", cause, d.actions)
		}
	}
}
func TestWindowsInputLayout(t *testing.T) {
	if unsafe.Sizeof(inputEvent{}) != 40 || unsafe.Offsetof(inputEvent{}.words) != 8 {
		t.Fatal("wrong 64-bit INPUT layout")
	}
	for _, vk := range []int{0xa3, 0xa5, 0x2e, 0x21, 0x25, 0x6f} {
		e := keyEvent(vk, false)
		if e.kind != 1 || e.words[0] != uint32(vk) || e.words[1] != 3 || e.words[4] != inputTag {
			t.Fatal("incorrect extended key flags")
		}
	}
	for i, f := range []uint32{2, 8, 32, 128, 128} {
		down, up := mouseButton(i, true), mouseButton(i, false)
		if down.words[3] != f || up.words[3] != f*2 || down.words[2] != uint32(max(0, i-2)) || down.words[6] != inputTag {
			t.Fatalf("button %d flags", i)
		}
	}
	v, d := startVisit(t)
	if v.Scroll(-120, 240) != nil || len(d.actions) != 2 || d.actions[0].words[2] != 240 || d.actions[0].words[3] != 0x800 || int32(d.actions[1].words[2]) != -120 || d.actions[1].words[3] != 0x1000 {
		t.Fatal("wheel orientation")
	}
}

func TestSettingsCanStayInForegroundDuringTransit(t *testing.T) {
	const main, dialog = uintptr(40), uintptr(41)
	if !allowOwnWindow(main, main, foregroundMotion) {
		t.Fatal("settings prevented crossing")
	}
	for _, r := range []windowRole{foregroundMotion, keyboardFocus, pointerHit} {
		if allowOwnWindow(0, 0, r) || allowOwnWindow(main, dialog, r) || r != foregroundMotion && allowOwnWindow(main, main, r) {
			t.Fatalf("own window could receive input in role %d", r)
		}
	}
}
