package desk

import (
	"testing"
	"time"
)

func TestSecurePauseOrdering(t *testing.T) {
	var p SecurePause
	for _, gate := range []uint64{0, 2, 12} {
		if p.Observe(gate) || p.Paused() || p.Resuming() {
			t.Fatal("unsolicited resume")
		}
	}
	if !p.Observe(3) || !p.Paused() || p.Resuming() {
		t.Fatal("missing pause")
	}
	for _, gate := range []uint64{0, 1, 2, 3, 6} {
		if p.Observe(gate) || !p.Paused() || p.Resuming() {
			t.Fatal("stale, duplicate or unmatched gate", gate)
		}
	}
	if p.Observe(4) || !p.Paused() || !p.Resuming() {
		t.Fatal("early resume")
	}
	if !p.Observe(7) || p.Resuming() || !p.Paused() || p.Observe(4) || p.Resuming() {
		t.Fatal("new prompt did not supersede resume")
	}
	now := time.Now()
	unexpected := func(uint64) bool { t.Fatal("unrequested ACK"); return true }
	p.TryResume(now, true, unexpected)
	p.TryResume(now.Add(time.Second), true, unexpected)
	p.Observe(8)
	p.TryResume(now.Add(time.Second), true, unexpected)
	if !p.Paused() {
		t.Fatal("released before quiet interval")
	}
}

func TestSecurePauseQuietAndACK(t *testing.T) {
	var p SecurePause
	p.Observe(1)
	p.Observe(2)
	now := time.Now()
	calls := 0
	ack := func(gate uint64) bool {
		if gate != 2 || !p.Paused() {
			t.Fatal("ACK must precede release")
		}
		calls++
		return calls == 2
	}
	tick := func(ms int, idle bool) bool {
		return p.TryResume(now.Add(time.Duration(ms)*time.Millisecond), idle, ack)
	}
	tick(0, true)
	tick(200, false) // held key or queued input
	tick(500, true)
	p.Activity() // even a press and release between ticks breaks the quiet interval
	tick(800, true)
	tick(959, true)
	p.Observe(2)
	if calls != 0 || !p.Paused() || tick(960, true) || !p.Paused() || calls != 1 {
		t.Fatal("premature release or ignored queue failure")
	}
	if !tick(970, true) || p.Paused() || p.Resuming() || calls != 2 {
		t.Fatal("no release after ACK")
	}
	if p.Observe(1) || p.Observe(2) || p.Paused() || !p.Observe(3) || !p.Paused() {
		t.Fatal("lost monotonic gate")
	}
}
