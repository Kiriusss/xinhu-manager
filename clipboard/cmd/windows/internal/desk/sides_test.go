package desk

import (
	"testing"
	"time"
)

func TestChordEitherOrderOneSwitch(t *testing.T) {
	for _, first := range []uint8{1, 2} {
		for _, last := range []uint8{1, 2} {
			var c SideChord
			now := time.Now()
			for range 1000 {
				if c.Event(now, first, true, true) != SideEat || !c.Waiting() || c.Event(now.Add(SideWindow-time.Millisecond), 3-first, true, true) != SideSwitch {
					t.Fatal("missed chord")
				}
				if c.Expire(now.Add(time.Second)) != 0 || c.Event(now, first, true, true) != SideEat || c.Event(now, 3-first, true, true) != SideEat {
					t.Fatal("repeated switch")
				}
				if c.Event(now, last, false, false) != SideEat || c.Event(now, last, true, true) != SideEat || c.Event(now, 3-last, false, false) != SideEat || c.Event(now, last, false, false) != SideEat || c.Busy() {
					t.Fatal("chord leaked")
				}
				now = now.Add(2 * time.Second)
			}
		}
	}
}
func TestSideSingleHoldAndDrag(t *testing.T) {
	for _, b := range []uint8{1, 2} {
		var c SideChord
		now := time.Now()
		for _, button := range []uint8{b, 3 - b, b} {
			if c.Event(now, button, true, true) != SideEat || c.Event(now.Add(time.Millisecond), button, false, true) != SideClick || c.Busy() {
				t.Fatal("ordinary click")
			}
		}
		if c.Event(now, b, true, true) != SideEat || c.Expire(now.Add(SideWindow-time.Millisecond)) != 0 || c.Expire(now.Add(SideWindow)) != b || c.Expire(now.Add(time.Second)) != 0 {
			t.Fatal("hold")
		}
		if c.Event(now.Add(time.Second), 3-b, true, true) != SidePass || c.Event(now, b, false, true) != SidePass || c.Event(now, 3-b, false, true) != SidePass || c.Busy() {
			t.Fatal("late overlap")
		}
		if c.Event(now, b, true, false) != SidePass || c.Event(now, 3-b, true, true) != SidePass || c.Event(now, b, false, true) != SidePass || c.Event(now, 3-b, false, true) != SidePass || c.Busy() {
			t.Fatal("drag")
		}
		if c.Event(now, b, true, true) != SideEat || c.Event(now.Add(SideWindow), 3-b, true, true) != SidePass {
			t.Fatal("late timer")
		}
	}
}

func TestLostThumbReleaseDoesNotLatchEdge(t *testing.T) {
	now := time.Now()
	for _, paired := range []bool{false, true} {
		var c SideChord
		c.Event(now, 1, true, true)
		if paired {
			c.Event(now, 2, true, true)
		} else {
			c.Expire(now.Add(SideWindow))
		}
		if !c.BlocksEdge(now.Add(300*time.Millisecond)) || c.BlocksEdge(now.Add(2*time.Second)) || c.Busy() {
			t.Fatal("stale state after missing release")
		}
		if c.Event(now.Add(3*time.Second), 1, true, true) != SideEat {
			t.Fatal("not rearmed")
		}
	}
}
