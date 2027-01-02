package main

import (
	"encoding/json"
	"testing"
	"time"

	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/link"
)

// Simulated GUI queue only. No raw-device registration or desktop input.
func motionFixture() *app {
	a := &app{dpi: 96, board: &relay.Board{}, commands: make(chan link.Command, 96),
		state: link.Event{Session: "fixture", Status: "connected", Bridge: true, FastMotion: true}}
	a.hub.sessionsOK = true
	a.hub.phase = padLive
	a.hub.lease.Open(time.Now())
	a.hub.pointer.wakePending = true // stand-in for a pending timer, never post to a real window
	return a
}

func takeMovement(t *testing.T, a *app) desk.Point {
	t.Helper()
	var wire struct {
		ID   uint64
		X, Y int
	}
	select {
	case c := <-a.commands:
		if c.Op != "bridge" || c.Kind != "move" || c.Session != "fixture" || json.Unmarshal(c.Data, &wire) != nil || wire.ID != a.hub.lease.ID() {
			t.Fatalf("invalid pointer command %+v", c)
		}
	default:
		t.Fatal("missing pointer command")
	}
	return desk.Point{X: wire.X, Y: wire.Y}
}

func TestPacedRawMotion(t *testing.T) {
	for _, tc := range []struct {
		hz   int
		fast bool
		want int
	}{
		{0, true, 1000}, {125, true, 125}, {250, true, 250}, {500, true, 500}, {1000, true, 1000}, {1000, false, 125},
	} {
		a := motionFixture()
		a.prefs.MotionHz = tc.hz
		a.state.FastMotion = tc.fast
		p := &a.hub.pointer
		start := time.Now()
		sent, sum := 0, 0
		// Simulate one second of 8 kHz raw reports delivered to the app.
		for i := range 8000 {
			p.motion.Add(0, 1, 0, desk.Bounds{}, desk.Bounds{})
			if !a.pointerMotion(start.Add(time.Duration(i)*125*time.Microsecond), false) {
				t.Fatal("visit cancelled")
			}
			if len(a.commands) > 0 {
				sum += takeMovement(t, a).X
				sent++
			}
		}
		if sent != tc.want {
			t.Fatal(tc, sent)
		}
		a.pointerMotion(start.Add(time.Second), false)
		if sum+takeMovement(t, a).X != 8000 || p.motion.Ready(96) {
			t.Fatal("lost motion", tc, sum)
		}
	}
}

func TestBurstAndOrderedMovement(t *testing.T) {
	a := motionFixture()
	a.prefs.MotionHz = 500
	p := &a.hub.pointer
	now := time.Now()
	p.lastSent = now
	p.motion.Add(0, 9, -2, desk.Bounds{}, desk.Bounds{})
	a.pointerMotion(now.Add(time.Millisecond), false)
	a.motionDue(a.hub.lease.ID() + 1)
	if !p.wakePending || len(a.commands) != 0 {
		t.Fatal("stale wake or premature packet")
	}
	p.motion.Add(0, 5000, -2, desk.Bounds{}, desk.Bounds{})
	if !a.pointerMotion(now.Add(time.Millisecond), true) || len(a.commands) != 3 {
		t.Fatal("incomplete pre-click flush")
	}
	var sum desk.Point
	for len(a.commands) > 0 {
		d := takeMovement(t, a)
		sum.X += d.X
		sum.Y += d.Y
	}
	if sum != (desk.Point{X: 5009, Y: -4}) || p.motion.Ready(96) {
		t.Fatal("truncated movement", sum)
	}
	for range 4 {
		a.commands <- link.Command{Kind: "hold"}
	}
	p.motion.Add(0, 18, 0, desk.Bounds{}, desk.Bounds{})
	a.pointerMotion(now.Add(5*time.Millisecond), false)
	if len(a.commands) != 4 || !p.motion.Ready(96) {
		t.Fatal("backpressure dropped movement or grew backlog")
	}
	for range 4 {
		<-a.commands
	}
	p.motion.Add(0, -7, 0, desk.Bounds{}, desk.Bounds{})
	a.pointerMotion(now.Add(7*time.Millisecond), false)
	if takeMovement(t, a).X != 11 || len(a.commands) != 0 {
		t.Fatal("catch-up burst")
	}
	a.hub.phase = padOff
	p.motion.Add(0, 1, 0, desk.Bounds{}, desk.Bounds{})
	if a.pointerMotion(now.Add(time.Second), true) || len(a.commands) != 0 {
		t.Fatal("inactive leak")
	}
}
