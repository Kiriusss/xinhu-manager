package main

import (
	"encoding/json"
	"testing"
	"time"

	"xinhu/clipboard/cmd/windows/internal/desk"
)

// No live desktop, keyboard or clipboard access.
func TestSecurePauseFlushAndBarrier(t *testing.T) {
	a := motionFixture()
	h := &a.hub
	now := time.Now()
	h.lease.Confirm(h.lease.ID(), now, true)
	h.pressed[0xa4], h.buttons[0] = true, true
	h.pasteSeq, h.pasteDeadline = 1, now.Add(time.Second)
	h.wheel.Apply(1, 1, 50)
	h.pointer.motion.Add(0, 99, 10, desk.Bounds{}, desk.Bounds{})
	h.sides.queue = []sideAction{{action: desk.SideClick}}
	a.controlReply("alive", []byte(`{"id":2,"gate":1}`))
	if h.pause.Paused() || !a.receiveGate(1) || a.receiveGate(1) || !h.pause.Paused() {
		t.Fatal("wrong visit or duplicate pause")
	}
	if h.pointer.wakePending || h.pointer.motion != (desk.Motion{}) || h.wheel != (desk.WheelScale{}) ||
		h.pasteSeq != 0 || !h.pasteDeadline.IsZero() || h.pressed != [256]bool{} ||
		h.buttons != [5]bool{} || len(h.sides.queue) != 0 {
		t.Fatal("stale input survived pause")
	}
	checkHold := func(gate uint64) {
		t.Helper()
		if len(a.commands) != 1 {
			t.Fatal("expected one barrier")
		}
		c := <-a.commands
		var msg map[string]uint64
		if c.Kind != "hold" || json.Unmarshal(c.Data, &msg) != nil || len(msg) != 2 ||
			msg["id"] != h.lease.ID() || msg["gate"] != gate {
			t.Fatal("invalid ACK")
		}
	}
	checkHold(1)
	a.motionDue(h.lease.ID())
	if a.pointerMotion(now, true) || !a.receiveGate(2) || a.receiveGate(2) || len(a.commands) != 0 {
		t.Fatal("input or ACK sent before idle")
	}
	h.pause.TryResume(now, true, a.gateHold)
	h.pause.TryResume(now.Add(time.Second), true, a.gateHold)
	checkHold(2)
	h.pointer.motion.Add(0, 2, 0, desk.Bounds{}, desk.Bounds{})
	if !a.pointerMotion(now.Add(time.Second), true) || takeMovement(t, a) != (desk.Point{X: 2}) {
		t.Fatal("stale motion after resume")
	}
}
