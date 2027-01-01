package desk

import (
	"encoding/json"
	"errors"
	"testing"
	"time"
)

type mockInput struct {
	shift, pressed, local                             bool
	closeCount, keyCount, buttonCount, moves, scrolls int
}

func (m *mockInput) Check() error {
	if m.local {
		return errors.New("physical takeover")
	}
	return nil
}
func (m *mockInput) Close()                               { m.closeCount++; m.shift = false; m.pressed = false }
func (m *mockInput) Key(v int, d bool) error              { m.keyCount++; m.shift = d; return nil }
func (m *mockInput) Button(v int, d bool) error           { m.buttonCount++; m.pressed = d; return nil }
func (m *mockInput) Move(x, y int) (float64, bool, error) { m.moves++; return 0.75, x < 0, nil }
func (m *mockInput) Scroll(x, y int) error                { m.scrolls++; return nil }

func TestReceiverRoundTrip(t *testing.T) {
	var r Receiver
	d := &mockInput{}
	now := time.Now()
	parse := func(s string) Packet {
		p, ok := ParsePacket([]byte(s))
		if !ok {
			t.Fatal(s)
		}
		return p
	}
	p := parse(`{"id":1,"edge":"right","pos":0.5}`)
	if !r.ValidEntry(p, Left) || r.ValidEntry(p, Right) {
		t.Fatal("wrong entry side")
	}
	if r.Start(p, d, now).Kind != "raccept" || r.ValidEntry(p, Left) {
		t.Fatal("entry")
	}
	for _, msg := range []struct{ k, s string }{
		{"rkey", `{"id":1,"key":160,"down":true}`},
		{"rbutton", `{"id":1,"button":0,"down":true}`},
		{"rmove", `{"id":1,"x":4,"y":0}`},
		{"rscroll", `{"id":1,"x":0,"y":120}`},
	} {
		if rep := r.Apply(msg.k, parse(msg.s), now); rep.Kind != "" {
			t.Fatal("event rejected", msg.k)
		}
	}
	if !d.shift || !d.pressed || d.scrolls != 1 || d.moves != 1 {
		t.Fatal("input missing")
	}
	stale := parse(`{"id":2,"key":160,"down":false}`)
	r.Apply("rkey", stale, now)
	if !d.shift || d.keyCount != 1 {
		t.Fatal("stale input")
	}
	if rep := r.Apply("rhold", p, now.Add(400*time.Millisecond)); rep.Kind != "ralive" {
		t.Fatal("lost heartbeat")
	}
	rep := r.Apply("rmove", parse(`{"id":1,"x":-4,"y":0}`), now.Add(720*time.Millisecond))
	if rep.Kind != "rreturn" || rep.Pos != 0.75 || rep.Revoke || d.shift || d.pressed || d.closeCount != 1 || r.ValidEntry(p, Left) {
		t.Fatal("bad crossing return", rep)
	}
}

func TestReceiverExpiresAndReleases(t *testing.T) {
	for _, s := range []string{"timeout", "local", "missing", "reserved", "malformed", "unknown"} {
		var r Receiver
		now := time.Now()
		p, _ := ParsePacket([]byte(`{"id":1,"edge":"top","pos":0}`))
		d := &mockInput{pressed: true, shift: true}
		r.Start(p, d, now)
		var result Reply
		switch s {
		case "timeout":
			result = r.Apply("rhold", p, now.Add(500*time.Millisecond))
		case "local":
			d.local = true
			result = r.Check(now)
		case "missing":
			result = r.Apply("rbutton", p, now)
		case "reserved":
			p, _ = ParsePacket([]byte(`{"id":1,"key":229,"down":true}`)) // VK_PROCESSKEY
			result = r.Apply("rkey", p, now)
		case "malformed":
			p, _ = ParsePacket([]byte(`{"id":1,"x":1234567,"y":0}`))
			result = r.Apply("rmove", p, now)
		case "unknown":
			result = r.Apply("shell", p, now)
		}
		r.Stop(false)
		if s == "timeout" && result.Cause != "heartbeat" || s == "local" && result.Cause != "desktop" {
			t.Fatalf("incorrect cause %v", result)
		}
		if !result.Revoke || r.Running() || d.closeCount != 1 || d.shift || d.pressed {
			t.Fatal(s)
		}
	}
	for _, bad := range []string{"{}", `{"id":0}`, `{"id":-1}`, `{"id":7,"down":4}`, `{"id":2,"x":1.2}`} {
		if _, ok := ParsePacket([]byte(bad)); ok {
			t.Fatal("accepted invalid packet", bad)
		}
	}
}

func TestEscDoesNotEndReverseVisit(t *testing.T) {
	var r Receiver
	now := time.Now()
	p, ok := ParsePacket([]byte(`{"id":1,"edge":"left","pos":0.5,"edgeReturn":false}`))
	if !ok || p.EdgeReturn {
		t.Fatal("manual entry")
	}
	d := &mockInput{}
	r.Start(p, d, now)
	for _, raw := range []string{`{"id":1,"key":27,"down":true}`, `{"id":1,"key":27,"down":false}`} {
		k, ok := ParsePacket([]byte(raw))
		if !ok || r.Apply("rkey", k, now).Kind != "" || !r.Running() {
			t.Fatal("Escape ended visit")
		}
	}
	if d.keyCount != 2 || d.shift || d.closeCount != 0 {
		t.Fatal("missing Escape down/up")
	}
}

func TestCrossDevicePermissions(t *testing.T) {
	var c Caps
	if c.Any() {
		t.Fatal("default grants")
	}
	for _, k := range []string{"audio", "monitor", "shot", "action", "unknown"} {
		if c.Permits(k) {
			t.Fatal("default allowed", k)
		}
	}
	c.Audio = true
	if !c.Any() || !c.Permits("audio") || c.Permits("unknown") || c.Permits("shot") {
		t.Fatal("permissions coupled")
	}
	for _, name := range []string{"lock", "ue", "blender", "inbox", "mmd"} {
		if ActionLabel(name) == "" {
			t.Fatal("missing action", name)
		}
	}
	for _, bad := range []string{"cmd", "lock ", "", "powershell", "mmd.exe", "../ue"} {
		if ActionLabel(bad) != "" {
			t.Fatal("accepted unknown action")
		}
	}
	b, _ := json.Marshal(c)
	var m map[string]bool
	_ = json.Unmarshal(b, &m)
	for _, k := range []string{"receive", "input", "audio", "monitor", "shot", "action"} {
		if _, ok := m[k]; !ok {
			t.Fatal("missing explicit flag", k)
		}
	}
}

func TestReceiverRepeatedVisits(t *testing.T) {
	now := time.Now()
	var r Receiver
	for i := uint64(1); i <= 1000; i++ {
		side := []Side{Left, Right, Top, Bottom}[i%4]
		pos := float64(i%101) / 100
		p := Packet{ID: i, Edge: side.Opposite(), Pos: &pos}
		if !r.ValidEntry(p, side) {
			t.Fatal("entry rejected", i)
		}
		d := &mockInput{}
		if a := r.Start(p, d, now); a.Kind != "raccept" || a.ID != i {
			t.Fatal("accept", i)
		}
		key, button, down := 0xa2, 0, true
		for _, down = range []bool{true, false, true} {
			p.Key, p.Button, p.Down = &key, &button, &down
			r.Apply("rkey", p, now)
			r.Apply("rbutton", p, now)
			if d.shift != down || d.pressed != down {
				t.Fatal("malformed input state", i)
			}
		}
		var reply Reply
		switch i % 4 {
		case 0:
			reply = r.Apply("rleave", p, now)
		case 1:
			reply = r.Check(now.Add(LeaseTimeout))
		case 2:
			d.local = true
			reply = r.Check(now)
		case 3:
			reply = r.Stop(true)
		}
		if reply.Kind != "rreturn" || reply.ID != i || reply.Revoke != (i%4 != 0) || d.shift || d.pressed || d.closeCount != 1 || r.ValidEntry(p, side) {
			t.Fatal("control retained after stop", i)
		}
		now = now.Add(time.Second)
	}
}
