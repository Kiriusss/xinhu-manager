package desk

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestPairBoundDuplex(t *testing.T) {
	a, b := strings.Repeat("a1", 32), strings.Repeat("f2", 32)
	for _, tc := range []struct {
		saved, active string
		valid         bool
	}{
		{a, a, true}, {b, b, true}, {a, b, false}, {b, a, false}, {"", "", false}, {a, "", false},
		{"false", "false", false}, {strings.Repeat("z", 64), strings.Repeat("z", 64), false},
	} {
		if BoundTo(tc.saved, tc.active) != tc.valid {
			t.Fatal("pair binding")
		}
	}
}
func TestDuplexNegotiation(t *testing.T) {
	for _, tc := range []struct {
		msg                 string
		allowed, compatible bool
	}{
		{`{"input":true,"duplex":true}`, true, true},
		{`{"input":false,"duplex":true}`, false, true},
		{`{"input":true}`, false, false},
		{`{"input":true,"duplex":false}`, false, false},
		{`{"duplex":true}`, false, false},
		{`{"input":null,"duplex":true}`, false, false},
		{`{"input":"true","duplex":true}`, false, false},
		{`null`, false, false},
	} {
		on, compatible, escapeKey := AllowDuplex([]byte(tc.msg))
		if on != tc.allowed || compatible != tc.compatible || escapeKey {
			t.Fatal(tc.msg, on, compatible, escapeKey)
		}
	}
	if on, ready, keys := AllowDuplex([]byte(`{"input":true,"duplex":true,"escapeKey":true}`)); !on || !ready || !keys {
		t.Fatal("missing peer key support")
	}
	if on, _, keys := AllowDuplex([]byte(`{"input":false,"duplex":true,"escapeKey":true}`)); on || keys {
		t.Fatal("peer revoked input")
	}
	for _, enabled := range []bool{true, false, true} {
		c := Caps{Audio: true, Edge: Right}
		c.SetDuplex(enabled)
		b, _ := json.Marshal(c)
		var m map[string]any
		if json.Unmarshal(b, &m) != nil || m["duplex"] != true || m["input"] != enabled || m["receive"] != enabled || m["edge"] != "right" || m["audio"] != true {
			t.Fatal(string(b))
		}
		for _, field := range []string{"securePause", "escapeKey"} {
			if v, ok := m[field]; ok != enabled || enabled && v != true {
				t.Fatal(field, "must follow duplex consent", string(b))
			}
		}
		if c.DuplexReady(false) || c.DuplexReady(true) != enabled {
			t.Fatal("missing handshake")
		}
		c.Receive = false
		if c.DuplexReady(true) {
			t.Fatal("legacy one-way consent")
		}
	}
}

func TestDuplexDwellAndRelease(t *testing.T) {
	var g Gate
	now := time.Now()
	if g.Cross(now, true, true) || g.Cross(now.Add(49*time.Millisecond), true, true) || !g.Cross(now.Add(50*time.Millisecond), true, true) {
		t.Fatal("dwell")
	}
	g.Reset(now)
	if g.Cross(now.Add(time.Second), true, true) {
		t.Fatal("parked edge bounced")
	}
	g.Cross(now.Add(1100*time.Millisecond), false, true)
	g.Cross(now.Add(1200*time.Millisecond), true, true)
	if !g.Cross(now.Add(1300*time.Millisecond), true, true) {
		t.Fatal("second visit required a new grant")
	}
}
