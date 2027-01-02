package main

import (
	"context"
	"fmt"
	"os"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

func TestLocalMediaOptIn(t *testing.T) {
	s := store(t.TempDir())
	for _, old := range []string{"{}", "{\"sideChord\":true,\"shortcut\":\"f13\",\"wheelPercent\":200}"} {
		if err := s.write(prefsFile, []byte(old)); err != nil {
			t.Fatal(err)
		}
		p, err := s.readPrefs()
		if err != nil || p.MediaKey {
			t.Fatal("implicit activation", p, err)
		}
		p.MediaKey = true
		if err = s.writePrefs(p); err != nil {
			t.Fatal(err)
		}
		if got, err := s.readPrefs(); err != nil || p != got {
			t.Fatal("changed other settings", got, err)
		}
	}
	if unsafe.Sizeof(mediaKeyPacket{}) != 24 {
		t.Fatal("unexpected KBDLLHOOKSTRUCT")
	}
	for n, want := range []uintptr{0, 14, 11, 12, 0} {
		if got := mediaTapCommand(n); got != want {
			t.Fatal("wrong media command", n, got)
		}
	}
}

func TestLocalMediaGameFilter(t *testing.T) {
	known := map[string]bool{"c:\\other\\special.exe": true}
	for _, path := range []string{
		"D:\\WeGameApps\\rail_apps\\DeltaForce(2001918)\\DeltaForce\\Binaries\\Win64\\DeltaForceClient-Win64-Shipping.exe",
		"C:\\bin\\DeltaForceClient-Win64-Shipping.exe", "C:\\Other\\SPECIAL.EXE", "D:\\Game\\Title\\run.exe",
		"E:\\Wuthering Waves Game\\Client\\Binaries\\Win64\\Client-Win64-Shipping.exe",
		"D:\\SteamLibrary\\steamapps\\common\\Demo\\demo.exe", "E:\\WeGameApps\\rail_apps\\Example\\demo.exe",
	} {
		if !gameExecutable(path, known) {
			t.Fatal("missed game", path)
		}
	}
	for _, path := range []string{"C:\\Windows\\explorer.exe", "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
		"C:\\Program Files\\NetEase\\CloudMusic\\cloudmusic.exe", "D:\\Game\\Wuthering Waves\\launcher.exe"} {
		if gameExecutable(path, known) {
			t.Fatal("desktop treated as game", path)
		}
	}
	if mediaDesktop(0) {
		t.Fatal("accepted missing foreground")
	}
}

func TestLocalMediaExclusiveOwner(t *testing.T) {
	name := fmt.Sprintf("Local\\Xinhu.MediaKey.Test.%d", os.Getpid())
	h := claimMediaKey(name)
	if h == 0 {
		t.Fatal("initial owner")
	}
	if other := claimMediaKey(name); other != 0 {
		syscall.CloseHandle(other)
		t.Fatal("duplicate binding")
	}
	syscall.CloseHandle(h)
	if h = claimMediaKey(name); h == 0 {
		t.Fatal("owner was not released")
	}
	syscall.CloseHandle(h)
}

func TestLocalMediaInterrupt(t *testing.T) {
	a := &app{}
	if a.mediaKeyReady() || a.startMediaKey() == "" {
		t.Fatal("enabled without session notifications")
	}
	a.local.keyHook = 1 // state only; no OS hook is installed by this test
	if !a.mediaKeyReady() {
		t.Fatal("local-only controls require no Mac connection")
	}
	for _, phase := range []int{padOffer, padPending, padLive} {
		a.hub.phase = phase
		if a.mediaKeyReady() {
			t.Fatal("enabled during cross-screen", phase)
		}
	}
	a.hub.phase = padOff
	a.locked = true
	if a.mediaKeyReady() {
		t.Fatal("enabled during lock")
	}
	a.locked = false
	a.suspended = true
	if a.mediaKeyReady() {
		t.Fatal("enabled during suspend")
	}
	a.local.key.Key(time.Now(), 1, true)
	a.local.steps = 3
	a.local.pending.Count = 2
	ctx, cancel := context.WithCancel(context.Background())
	a.local.route = &mediaRoute{cancel: cancel}
	a.cancelMediaKey()
	if a.local.key.Held() || a.local.steps != 0 || a.local.pending.Count != 0 || a.local.route != nil || ctx.Err() == nil {
		t.Fatal("pending input survived reset")
	}
}

func TestLocalMediaRouteResult(t *testing.T) {
	now := time.Now()
	for _, tt := range []struct {
		matched bool
		wait    time.Duration
		want    uintptr
	}{
		{true, 20 * time.Millisecond, 14},
		{false, 20 * time.Millisecond, 14},
		{false, time.Second, 0},
	} {
		r := &mediaRoute{cmd: 14, window: 42, at: now, cancel: func() {}, done: make(chan bool, 1)}
		m := localMedia{route: r}
		if cmd, _, _ := m.completedRoute(now); cmd != 0 || m.route != r {
			t.Fatal("did not wait for the session lookup")
		}
		r.done <- tt.matched
		cmd, window, cloud := m.completedRoute(now.Add(tt.wait))
		if cmd != tt.want || (cmd != 0 && (window != r.window || cloud != tt.matched)) || m.route != nil {
			t.Fatalf("unexpected fallback for %+v: %d, %d", tt, cmd, window)
		}
		if cmd, _, _ := m.completedRoute(now); cmd != 0 {
			t.Fatal("gesture was replayed")
		}
	}
}
