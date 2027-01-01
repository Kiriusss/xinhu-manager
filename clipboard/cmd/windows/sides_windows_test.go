package main

import (
	"strings"
	"testing"
	"time"
	"unsafe"
	"xinhu/clipboard/cmd/windows/internal/desk"
)

func TestSideButtonABIAndSettings(t *testing.T) {
	if unsafe.Sizeof(mouseHookPacket{}) != 32 || unsafe.Offsetof(mouseHookPacket{}.data) != 8 || unsafe.Sizeof(sideMouseInput{}) != 40 || unsafe.Offsetof(sideMouseInput{}.flags) != 20 {
		t.Fatal("unexpected mouse packet ABI")
	}
	a := &app{}
	h := &a.hub
	h.quick = lookupShortcut("")
	if strings.Contains(h.switchHint(), "双侧键") {
		t.Fatal("advertised a missing binding")
	}
	h.sides.hook = 1
	if !strings.Contains(h.switchHint(), "双侧键") || !strings.Contains(h.switchHint(), "F8") {
		t.Fatal("lost F8 or side chord")
	}
	h.sides.hook = 0
	h.sides.observe(time.Now(), 1, true, sideTarget{window: 1})
	h.sides.queue = []sideAction{{action: desk.SideSwitch}}
	a.prefs.SideChord = false
	a.syncSides(true)
	if h.sides.hook != 0 || len(h.sides.queue) > 0 || h.sides.chord.Busy() {
		t.Fatal("retained input after disabling")
	}
}
func TestSideButtonsStayWithOriginalDesktop(t *testing.T) {
	now := time.Now()
	for _, start := range []sideTarget{{10, padOff, 0}, {11, padLive, 7}} {
		var s sideButtons
		if s.observe(now, 1, true, start) != desk.SideEat || s.observe(now, 2, true, start) != desk.SideSwitch || !s.chord.Paired() {
			t.Fatal("missed combined switch")
		}
		other := sideTarget{30, padOff, 9}
		if s.observe(now, 1, false, other) != desk.SideEat || s.observe(now, 2, false, other) != desk.SideEat || s.chord.Paired() {
			t.Fatal("release leaked to next desktop")
		}
		if s.observe(now, 2, true, start) != desk.SideEat || s.observe(now, 2, false, start) != desk.SideClick {
			t.Fatal("lost single click")
		}
		if s.observe(now, 1, true, start) != desk.SideEat || s.observe(now, 2, true, other) != desk.SidePass {
			t.Fatal("chord crossed foreground change")
		}
	}
}
func TestSideSwitchUnavailableDoesNotArm(t *testing.T) {
	a := &app{}
	if a.routeSide(time.Now(), 1, true) || a.routeSide(time.Now(), 2, true) || a.routeSide(time.Now(), 1, false) || a.routeSide(time.Now(), 2, false) || len(a.hub.sides.queue) != 0 {
		t.Fatal("captured an unpaired button")
	}
}
