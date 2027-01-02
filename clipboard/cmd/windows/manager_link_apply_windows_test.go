package main

import (
	"encoding/json"
	"strings"
	"testing"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/link"
)

// No window, connection loop, clipboard listener or input hook. Commands go
// only to an in-memory channel and the preference store is private to the test.
func newLinkApplyTest(t *testing.T) *app {
	t.Helper()
	p := preferences{Paused: true, Text: true, Images: true, Files: true, Edge: "left", Shortcut: "ctrl-alt-f9"}
	a := &app{files: store(t.TempDir()), prefs: p, commands: make(chan link.Command, 12)}
	if err := a.files.writePrefs(p); err != nil {
		t.Fatal(err)
	}
	return a
}

func checkLinkPrefs(t *testing.T, a *app, want preferences) {
	t.Helper()
	p, err := a.files.readPrefs()
	if err != nil || p != want || a.prefs != want {
		t.Fatalf("settings mismatch: file=%+v memory=%+v expected=%+v err=%v", p, a.prefs, want, err)
	}
	if a.hub.quick.id != 0 || a.hub.hotkey || a.hub.sides.hook != 0 || a.local.keyHook != 0 {
		t.Fatal("registered an input hook or hotkey without an active peer")
	}
}

func TestManagerLinkApplyOfflinePreferences(t *testing.T) {
	a := newLinkApplyTest(t)
	want := a.prefs
	if a.applyClipboard(preferences{}) || len(a.commands) != 0 {
		t.Fatal("accepted an empty clipboard selection")
	}
	// Only the three clipboard switches may change, even with stale preferences.
	if !a.applyClipboard(preferences{Text: true, MediaKey: true, Shortcut: "f13"}) || len(a.commands) != 1 || a.board != nil {
		t.Fatal("paused clipboard configuration")
	}
	if cmd := <-a.commands; cmd.Op != "options" || !cmd.DisableFiles {
		t.Fatal("incorrect options command")
	}
	want.Images, want.Files = false, false
	checkLinkPrefs(t, a, want)

	a.hub.screens = []display{{key: "first"}, {key: "second"}}
	if !a.applyEdgeSwitch(true) || !a.applyLayout(idScreen, 1) || a.hub.selected != 1 {
		t.Fatal("offline layout selection failed")
	}
	want.EdgeSwitch, want.Display = true, "second"
	for idx, side := range []desk.Side{desk.Left, desk.Right, desk.Top, desk.Bottom} {
		if !a.applyLayout(idSide, idx) {
			t.Fatal("side", idx)
		}
		want.Edge = string(side)
		checkLinkPrefs(t, a, want)
	}
	for idx, rate := range desk.MotionRates {
		a.applyMotionRate(idx)
		want.MotionHz = rate
		checkLinkPrefs(t, a, want)
	}
	for idx, percent := range desk.WheelSteps {
		a.applyWheel(idx)
		want.WheelPercent = percent
		checkLinkPrefs(t, a, want)
	}
	for idx, key := range quickKeys {
		a.applyShortcut(idx)
		want.Shortcut = key.name
		checkLinkPrefs(t, a, want)
	}
	a.applyShortcut(len(quickKeys))
	want.SideChord = true
	checkLinkPrefs(t, a, want)
	if len(a.commands) != 0 || a.board != nil {
		t.Fatal("offline changes started a session")
	}
}

func TestManagerLinkApplyRefusesInvalidOrBusyChoices(t *testing.T) {
	a := newLinkApplyTest(t)
	want := a.prefs
	a.hub.screens = []display{{key: "first"}}
	for _, bad := range []int{-1, 999} {
		a.applyMotionRate(bad)
		a.applyWheel(bad)
		a.applyShortcut(bad)
		if a.applyLayout(idScreen, bad) || a.applyLayout(idSide, bad) || a.applyLayout(idPause, 0) {
			t.Fatal("accepted invalid layout")
		}
	}
	a.hub.choosing = true
	a.applyShortcut(0)
	a.applyMotionRate(0)
	a.applyWheel(0)
	if a.applyEdgeSwitch(true) {
		t.Fatal("changed settings during another choice")
	}
	checkLinkPrefs(t, a, want)
}

func TestManagerLinkApplyDuplexBinding(t *testing.T) {
	a := newLinkApplyTest(t)
	a.prefs.Paused = false
	a.state = link.Event{Status: "connected", Session: "test", Bridge: true}
	a.board = &relay.Board{}
	a.hub.sessionsOK, a.hub.pad = true, 1
	a.hub.layout = []desk.Bounds{{Right: 1280, Bottom: 720}}
	a.manager.link = linkMenu{active: true, sub: idInput, session: "test"}
	if a.linkMenuView().enabled(managerGrant) || a.applyDuplex(true) {
		t.Fatal("missing pair identity")
	}
	a.state.PairID = strings.Repeat("a", 64)
	a.manager.link.pair = a.state.PairID
	// The simulated peer never acknowledges the grant. No pad, keyboard
	// shortcut or mouse hook can become active before that handshake.
	if !a.linkMenuView().enabled(managerGrant) || !a.applyDuplex(true) || a.canControl() || a.hub.allowed {
		t.Fatal("grant must remember the pair and wait for the peer")
	}
	want := a.prefs
	want.DuplexPair = a.state.PairID
	checkLinkPrefs(t, a, want)
	if len(a.commands) != 1 || (<-a.commands).Session != "test" {
		t.Fatal("grant not sent to the current session")
	}
	a.board = nil
	if !a.applyDuplex(false) || a.hub.caps.Any() || len(a.commands) != 0 {
		t.Fatal("revocation should work offline")
	}
	want.DuplexPair = ""
	checkLinkPrefs(t, a, want)
}

func TestManagerLinkApplyGrantScope(t *testing.T) {
	a := newLinkApplyTest(t)
	// The zero Board is just a marker for connected(). No relay is started.
	// No pad or display is available, so a duplex handshake cannot start.
	a.board = &relay.Board{}
	a.state = link.Event{Status: "connected", Session: "session", PairID: strings.Repeat("a", 64), Bridge: true}
	a.hub.sessionsOK = true
	a.manager.link = linkMenu{active: true, sub: idAudio, session: a.state.Session, pair: a.state.PairID}
	grant := desk.Caps{Audio: true, Input: true, Receive: true, SecurePause: true, EscapeKey: true}
	for _, block := range []func(*app){
		func(b *app) { b.prefs.Paused = true },
		func(b *app) { b.suspended = true },
		func(b *app) { b.locked = true },
		func(b *app) { b.forgetting = true },
		func(b *app) { b.hub.sessionsOK = false },
		func(b *app) { b.state.Bridge = false },
		func(b *app) { b.state.Session = "" },
		func(b *app) { b.board = nil },
	} {
		b := *a
		b.prefs.Paused = false
		block(&b)
		b.applySharing(grant)
		if b.linkMenuView().enabled(managerGrant) || b.applyDuplex(true) || b.hub.caps.Any() || len(b.commands) != 0 {
			t.Fatal("inactive session accepted permissions")
		}
	}
	a.prefs.Paused = false
	if !a.linkMenuView().enabled(managerGrant) || a.applyDuplex(true) {
		t.Fatal("wrong availability for temporary sharing or missing input pad")
	}
	for _, stale := range []func(*app){
		func(b *app) { b.state.Session = "new" },
		func(b *app) { b.state.PairID = strings.Repeat("b", 64) },
		func(b *app) { b.manager.link.session = "" },
	} {
		b := *a
		stale(&b)
		if b.linkMenuView().enabled(managerGrant) {
			t.Fatal("accepted a confirmation for a different connection")
		}
	}
	a.applySharing(grant)
	if !a.hub.caps.Audio || a.hub.caps.Input || a.hub.caps.Receive || a.hub.caps.SecurePause || a.hub.caps.EscapeKey || len(a.commands) != 1 {
		t.Fatal("a temporary grant must not change input authorization")
	}
	cmd := <-a.commands
	var caps desk.Caps
	if cmd.Session != a.state.Session || cmd.Op != "bridge" || cmd.Kind != "caps" || json.Unmarshal(cmd.Data, &caps) != nil || caps != a.hub.caps {
		t.Fatal("wrong session or advertised capabilities")
	}
	if a.linkMenuView().enabled(managerGrant) {
		t.Fatal("duplicate confirmation")
	}
	// If the peer cannot be notified, temporary sharing must be withdrawn.
	a.commands = nil
	a.applySharing(desk.Caps{Shot: true})
	if a.hub.caps.Any() || a.clipStatus == "" {
		t.Fatal("temporary permissions survived an unsuccessful announcement")
	}
}
