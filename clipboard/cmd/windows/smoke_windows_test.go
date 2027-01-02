//go:build xhsmoke

package main

import (
	"context"
	"runtime"
	"testing"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/link"
)

// Create the real Win32 controls hidden. Never register global hotkeys,
// read a live clipboard, inject input, communicate with a peer or start
// capture. Does not launch the tray program or take window focus.
func TestNativeHubUI(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	root, cancel := context.WithCancel(context.Background())
	defer cancel()
	a := &app{files: store(t.TempDir()), root: root, cancel: cancel, commands: make(chan link.Command, 8),
		events: make(chan link.Event, 8), prefs: preferences{Text: true, Files: true, Images: true}}
	if !a.create() {
		t.Fatal("cannot create native window")
	}
	defer func() {
		a.board = nil
		for _, hwnd := range []uintptr{a.hub.pad, a.hwnd} {
			if hwnd != 0 {
				user.NewProc("DestroyWindow").Call(hwnd)
			}
		}
		for _, name := range []string{"Xinhu.Control.Pad", className} {
			user.NewProc("UnregisterClassW").Call(uintptr(unsafe.Pointer(str(name))), a.instance)
		}
		var m msg
		user.NewProc("PeekMessageW").Call(uintptr(unsafe.Pointer(&m)), 0, 0x12, 0x12, 1)
	}()
	h := &a.hub
	if h.caps.Any() || h.historyOn || h.hotkey || h.receiver.Running() {
		t.Fatal("shared state before consent")
	}
	if len(h.screens) < 1 || len(h.layout) != len(h.screens) {
		t.Fatal("display enumeration")
	}
	for _, window := range []uintptr{a.hwnd, h.pad, h.enable, h.now, h.rateButton, h.wheelButton, h.shortcutButton, h.shot, h.monitor, h.audio, h.screen, h.where, h.historyButton, h.cancelFile, h.action} {
		exists, _, _ := user.NewProc("IsWindow").Call(window)
		visible, _, _ := user.NewProc("IsWindowVisible").Call(window)
		if exists == 0 || visible != 0 {
			t.Fatal("missing or prematurely visible control")
		}
	}
	// Verify the real pad before it is ever shown, without claiming focus.
	var alpha byte
	var flags uint32
	ok, _, err := user.NewProc("GetLayeredWindowAttributes").Call(h.pad, 0, uintptr(unsafe.Pointer(&alpha)), uintptr(unsafe.Pointer(&flags)))
	if ok == 0 {
		t.Fatalf("cannot read pad opacity: %v", err)
	}
	if flags != lwaAlpha || alpha != 1 {
		t.Fatalf("unexpected pad opacity: flags=%#x alpha=%d", flags, alpha)
	}
	const wsExTransparent, wsExNoActivate = 0x20, 0x08000000
	style, _, _ := user.NewProc("GetWindowLongW").Call(h.pad, ^uintptr(19)) // GWL_EXSTYLE
	if style&(wsExLayered|wsExTransparent|wsExNoActivate) != wsExLayered {
		t.Fatalf("pad must support activation and mouse hit testing: style=%#x", style)
	}
	a.renderHub(false)
	for _, window := range []uintptr{h.enable, h.now, h.shot, h.monitor, h.audio, h.historyButton, h.action} {
		enabled, _, _ := user.NewProc("IsWindowEnabled").Call(window)
		if enabled != 0 || checked(window) {
			t.Fatal("enabled while offline")
		}
	}
	t.Logf("displays=%d, session notification available=%v", len(h.layout), h.sessionsOK)
	a.state = link.Event{Status: "connected", Bridge: true, Session: "fixture", PairID: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}
	a.board = &relay.Board{}
	a.hub.sessionsOK = true // exercise controls even on a noninteractive test station
	a.renderHub(false)
	if input(h.rateButton) != "上限 125 Hz" {
		t.Fatal("legacy peer limit")
	}
	a.state.FastMotion = true
	a.renderHub(false)
	if input(h.rateButton) != "上限 1000 Hz" {
		t.Fatal("current peer default")
	}
	a.prefs.MotionHz = 500
	a.renderHub(false)
	if input(h.rateButton) != "上限 500 Hz" {
		t.Fatal("explicit rate was not preserved")
	}
	if a.canControl() || checked(h.enable) || h.caps.Any() {
		t.Fatal("implicit permission")
	}
	for _, window := range []uintptr{h.enable, h.shot, h.monitor, h.audio, h.historyButton, h.action} {
		enabled, _, _ := user.NewProc("IsWindowEnabled").Call(window)
		if enabled == 0 {
			t.Fatal("permission control missing")
		}
	}
	// Direct calls to the hidden window procedure, never OS injection.
	for _, message := range []uintptr{0x100, 0x101, 0x201, 0x202} {
		send.Call(h.pad, message, 'A', 0)
	}
	for _, message := range []uintptr{0x20a, 0x20e} {
		send.Call(h.pad, message, 120<<16, 0) // one vertical or horizontal wheel tick
	}
	if visible, _, _ := user.NewProc("IsWindowVisible").Call(h.pad); visible != 0 {
		t.Fatal("idle pad became visible")
	}
	if len(a.commands) != 0 || h.phase != padOff || h.pressed['A'] {
		t.Fatal("hidden pad forwarded input")
	}
	t.Log("native controls hidden, permissions off, offline state disabled, hidden input ignored")
}
