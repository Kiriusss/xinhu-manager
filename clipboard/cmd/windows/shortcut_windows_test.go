package main

import (
	"strings"
	"testing"
	"time"
	"xinhu/clipboard/cmd/windows/internal/desk"
)

func TestSwitchKeysPreserveCommandQ(t *testing.T) {
	k := lookupShortcut("")
	if k.vk != 0x77 || k.modifiers != 0x4000 || k.name != "f8" {
		t.Fatal("wrong default")
	}
	h := padControl{quick: k, hotkey: true}
	if !h.switchKey(k.id) || !h.switchKey(switchHotkey) || h.switchKey(0) || !strings.Contains(h.switchHint(), "F8") {
		t.Fatal("hotkey registration state")
	}
	for _, key := range quickKeys {
		if key.vk == 'Q' || key.id != 0 && key.modifiers&0x4000 == 0 {
			t.Fatal("reserved or repeating chord")
		}
		if key.id != k.id && h.switchKey(key.id) {
			t.Fatal("inactive binding")
		}
	}
	if lookupShortcut("alt-q").id != 0 || lookupShortcut("off").id != 0 || desk.VirtualKey('Q', 1<<29) != 'Q' || desk.VirtualKey(0x12, 0) != 0xa4 {
		t.Fatal("Command-Q unavailable")
	}
	if lookupShortcut("alt-f3").vk != 0x72 || lookupShortcut("alt-f2").vk != 0x71 {
		t.Fatal("hotkey options")
	}
}

func TestEdgeFocusRetry(t *testing.T) {
	start := time.Now()
	h := padControl{phase: padOffer, fromEdge: true, prior: 82, offered: start}
	attempt := func(ms int, current uintptr) bool {
		return h.retryHover(start.Add(time.Duration(ms)*time.Millisecond), current)
	}
	if attempt(50, 82) {
		t.Fatal("no local mouse event")
	}
	h.hoverRetry = true
	if attempt(17, 82) || attempt(40, 0) || attempt(41, 83) || !attempt(42, 82) || attempt(151, 82) {
		t.Fatal("foreground or one-shot check")
	}
	h.hoverRetry = true
	if attempt(100, 82) || !attempt(160, 82) {
		t.Fatal("rate limit")
	}
	h.hoverRetry = true
	h.fromEdge = false
	if attempt(260, 82) {
		t.Fatal("shortcut treated as edge")
	}
	h.fromEdge = true
	h.phase = padLive
	if attempt(300, 82) {
		t.Fatal("retry after success")
	}
	h.phase = padOffer
	if attempt(1200, 82) {
		t.Fatal("expired attempt")
	}
}

func TestSwitchLandingPacket(t *testing.T) {
	for _, edge := range []bool{true, false} {
		h := padControl{pos: 0.28, fromEdge: edge}
		packet := h.entryPacket(31, "right", true)
		if packet["id"] != uint64(31) || packet["edge"] != "right" || packet["pos"] != 0.28 || packet["center"] != !edge {
			t.Fatalf("unexpected landing %+v", packet)
		}
	}
}

func TestShortcutSupersedesUnfinishedEdgeOnly(t *testing.T) {
	now := time.Now()
	for _, phase := range []int{padOff, padOffer, padPending, padLive} {
		h := padControl{phase: phase, offered: now.Add(-1190 * time.Millisecond), fromEdge: true, hoverRetry: true, focusRetried: true}
		if phase >= padPending {
			h.lease.Open(now)
		}
		if phase == padOff || phase == padLive {
			if h.canPromote() || h.promote(now) != 0 || h.phase != phase {
				t.Fatal("changed active or idle phase")
			}
			continue
		}
		if !h.canPromote() {
			t.Fatal("unexpected return during entry")
		}
		id := h.promote(now)
		if h.phase != padOffer || h.offered != now || h.fromEdge || h.hoverRetry || h.focusRetried || h.lease.Live(now) {
			t.Fatal("stale offer")
		}
		if (phase == padPending) != (id != 0) {
			t.Fatal("wrong cancelled lease")
		}
		fresh := h.lease.Open(now)
		if h.lease.Confirm(id, now, true) || !h.lease.Confirm(fresh, now, true) || h.entryPacket(fresh, "right", true)["center"] != true {
			t.Fatal("stale confirmation won")
		}
		h.phase = padPending
		if h.canPromote() {
			t.Fatal("second explicit switch must cancel")
		}
	}
}

func TestMouseDriverShortcuts(t *testing.T) {
	for _, k := range []quickKey{
		{"ctrl-alt-f9", "Ctrl+Alt+F9", 21, 0x4003, 0x78},
		{"ctrl-alt-shift-f9", "Ctrl+Alt+Shift+F9", 20, 0x4007, 0x78},
		{"f13", "F13", 19, 0x4000, 0x7c},
	} {
		h := padControl{quick: lookupShortcut(k.name), hotkey: true}
		if h.quick != k || !h.switchKey(k.id) || !h.switchKey(switchHotkey) || h.switchKey(lookupShortcut("f8").id) || !strings.Contains(h.switchHint(), k.label) {
			t.Fatal(k)
		}
	}
	seen := map[uintptr]bool{switchHotkey: true}
	for _, k := range quickKeys {
		if seen[k.id] || k.vk == 0xae || k.vk == 0xaf {
			t.Fatal("duplicate or volume key", k)
		}
		seen[k.id] = true
	}
}

func TestCtrlAltF9RequiresExactModifiers(t *testing.T) {
	h := padControl{phase: padLive, quick: lookupShortcut("ctrl-alt-f9")}
	h.pressed[0xa4], h.pressed[0xa2] = true, true
	if !h.returnChord(0x78) || !h.matchesSwitch(0x78, 3) {
		t.Fatal("Ctrl+Alt+F9 was not recognized on return")
	}
	h.pressed[0xa0] = true
	if h.returnChord(0x78) || h.matchesSwitch(0x78, 7) {
		t.Fatal("Shift must distinguish the legacy shortcut")
	}
}

func TestManualSwitchKeepsSafetyTimerOnlyWhileActive(t *testing.T) {
	a := &app{}
	h := &a.hub
	for _, edge := range []bool{false, true} {
		a.prefs.EdgeSwitch = edge
		for _, sides := range []bool{false, true} {
			a.prefs.SideChord = sides
			for _, phase := range []int{padOff, padOffer, padPending, padLive} {
				h.phase = phase
				if a.needsControlTimer() != (phase != padOff || edge || sides) {
					t.Fatal("idle / watchdog timer")
				}
				if h.canChangeSwitch() != (phase == padOff) {
					t.Fatal("gesture change during visit")
				}
			}
		}
		h.fromEdge = false
		packet := h.entryPacket(1, "right", edge)
		if packet["edgeReturn"] != edge || packet["center"] != true || packet["motion"] != true {
			t.Fatal(packet)
		}
	}
}

func TestEscapeAndAltF4StayOnPeer(t *testing.T) {
	h := padControl{phase: padLive, hotkey: true, quick: lookupShortcut("ctrl-alt-shift-f9")}
	const alt = 1 << 29
	if h.forwardKey(0x1b, 0, true) != 0 || h.forwardKey(0x73, alt, true) != 0 || h.forwardKey(0x73, 0, true) != 0x73 {
		t.Fatal("legacy peer or plain F4")
	}
	h.pressed[0xa4] = true
	if h.forwardKey(0x73, 0, true) != 0 {
		t.Fatal("missed held Alt on legacy peer")
	}
	h.escapeKey = true
	for _, down := range []bool{true, false} {
		if h.forwardKey(0x1b, 0, down) != 0x1b || h.forwardKey(0x73, alt, down) != 0x73 {
			t.Fatal("lost Escape or Alt+F4")
		}
	}
	h.pause.Observe(1)
	for _, key := range []uintptr{0x1b, 0x73} {
		if h.forwardKey(key, alt, true) != 0 || h.pausedReturn(key) {
			t.Fatal("pause leaked input or returned on an ordinary key")
		}
	}
	if !h.matchesSwitch(0x78, 7) || !h.matchesSwitch(0xc0, 2) || strings.Contains(h.switchHint(), "Esc") {
		t.Fatal("wrong return gesture")
	}
}

func TestForegroundReturnChords(t *testing.T) {
	for _, quick := range quickKeys {
		for _, phase := range []int{padOff, padOffer, padPending, padLive} {
			for mask := 0; mask < 16; mask++ {
				for side := 0; side <= 1; side++ {
					h := padControl{phase: phase, quick: quick, hotkey: true}
					for bit, k := range []int{0xa4, 0xa2, 0xa0, 0x5b} {
						h.pressed[k+side] = mask&(1<<bit) != 0
					}
					for _, key := range []int{0x1b, 0x20, 'Q', 'C', 'V', 'S', 0xc0, 0x71, 0x72, 0x73, 0x77, 0x78, 0x7c} {
						want := phase == padLive && ((key == 0xc0 && mask == 2) || (quick.id != 0 && key == int(quick.vk) && mask == int(quick.modifiers&15)))
						if h.returnChord(key) != want {
							t.Fatalf("phase=%d %s mask=%d side=%d key=%d", phase, quick.name, mask, side, key)
						}
						h.pressed[key] = true
						if h.returnChord(key) {
							t.Fatal("key repeat triggered return")
						}
						h.pressed[key] = false
					}
				}
			}
		}
	}
	h := padControl{phase: padLive}
	h.pressed[0xa2] = true
	if h.returnChord(0xc0) || h.returnChord(0) || h.returnChord(256) {
		t.Fatal("unregistered switch")
	}
}
