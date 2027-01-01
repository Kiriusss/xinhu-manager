package link

import (
	"context"
	"encoding/json"
	"net/netip"
	"slices"
	"sync/atomic"
	"testing"
	"time"
)

func TestPreferWiredTopology(t *testing.T) {
	port := func(name, address string) routePort { return routePort{name, netip.MustParsePrefix(address)} }
	wifi := port("en0", "192.168.5.15/24")
	p1 := port("en10", "192.168.5.20/24")
	p2 := port("en9", "192.168.5.19/24")
	noise := []routePort{wifi, port("utun4", "100.95.3.10/32"), port("bridge0", "192.168.5.97/24"), port("en7", "192.168.45.6/24")}
	wires := map[string]bool{"en10": true, "en9": true, "en7": true}
	const peer = "192.168.5.18"
	for _, test := range []struct {
		ports               []routePort
		local, remote, want string
		wired               bool
	}{
		{noise, "192.168.5.15", peer, "", false},
		{append(slices.Clone(noise), p1), "192.168.5.15", peer, "192.168.5.20", false},
		{append(slices.Clone(noise), p2), "192.168.5.15", peer, "192.168.5.19", false},
		{[]routePort{wifi, p1, p2}, "192.168.5.19", peer, "", true},
		{[]routePort{wifi, p2, p1}, "192.168.5.20", peer, "", true},
		{[]routePort{wifi, p1}, "192.168.5.15", "100.94.8.1", "", false},
		{[]routePort{wifi, p1}, "192.168.5.15", "192.168.5.20", "", false},
		{[]routePort{wifi, p2}, "192.168.5.20", peer, "", false},
	} {
		r := chooseWired(test.ports, wires, test.local, test.remote)
		if r.wired != test.wired || r.candidate != test.want {
			t.Fatalf("%+v: %+v", test, r)
		}
	}
	if chooseWired([]routePort{wifi, p1}, nil, "192.168.5.15", peer).candidate != "" {
		t.Fatal("inventory failure")
	}
}

func TestPreferWiredTiming(t *testing.T) {
	t0 := time.Now()
	var p wiredPreference
	var m migration
	s := routeSample{"en0", false, "192.168.5.20"}
	const remote = "192.168.5.18"
	if ad, sw := m.consider(t0, s, &p, remote, false); !ad || sw {
		t.Fatal("advertise first")
	}
	if _, sw := m.consider(t0.Add(5*time.Second), s, &p, remote, false); sw {
		t.Fatal("write not completed")
	}
	m.announce("192.168.5.19", t0)
	if !m.announced.IsZero() {
		t.Fatal("stale notice")
	}
	m.announce(s.candidate, t0)
	if _, sw := m.consider(t0.Add(1500*time.Millisecond), s, &p, remote, false); sw {
		t.Fatal("port bounce")
	}
	if _, sw := m.consider(t0.Add(2*time.Second), s, &p, remote, true); sw {
		t.Fatal("busy switch")
	}
	m.busyUntil = t0.Add(4 * time.Second)
	if _, sw := m.consider(t0.Add(3*time.Second), s, &p, remote, false); sw {
		t.Fatal("clipboard not quiet")
	}
	now := t0.Add(4 * time.Second)
	if _, sw := m.consider(now, s, &p, remote, false); !sw {
		t.Fatal("no switch")
	}
	bound := []string{s.candidate, "192.168.5.15"}
	if !p.deferOther(now, bound, bound[1], remote) || p.deferOther(now, bound, bound[0], remote) || p.deferOther(now, bound, bound[1], "192.168.5.30") || p.deferOther(now, bound[1:], bound[1], remote) || p.deferOther(now.Add(6*time.Second), bound, bound[1], remote) {
		t.Fatal("fallback bound")
	}
	m = migration{}
	if ad, sw := m.consider(now.Add(time.Minute), s, &p, remote, false); ad || sw {
		t.Fatal("failed switch loop")
	}
	s.candidate = ""
	m.consider(now.Add(2*time.Minute), s, &p, remote, false)
	m.consider(now.Add(2*time.Minute+4*time.Second), s, &p, remote, false)
	s.candidate = bound[0]
	if ad, _ := m.consider(now.Add(3*time.Minute), s, &p, remote, false); !ad {
		t.Fatal("reattachment")
	}
	s.candidate = "192.168.5.19"
	if ad, sw := m.consider(now.Add(4*time.Minute), s, &p, remote, false); !ad || sw {
		t.Fatal("new DHCP address")
	}
	for _, x := range []transfers{{txID: 1}, {rxID: 1}, {ready: make(chan prepared)}, {streaming: true}, {pending: []frame{{kind: pngFrame}}}} {
		if !x.migratingBusy() {
			t.Fatal("missed transfer")
		}
	}
	var activity routeActivity
	activity.touch("stats")
	if activity.busy(time.Now()) {
		t.Fatal("monitor blocks forever")
	}
	for _, k := range []string{"enter", "hold", "rhold", "pcm", "leave", "capture"} {
		var b routeActivity
		b.touch(k)
		if !b.busy(time.Now()) || b.busy(time.Now().Add(3*time.Second)) {
			t.Fatal("lost activity guard", k)
		}
	}
}

// Inject only the changing interface inventory. The old Windows reconnect
// order, TLS handshake, address receipt, transfer and bridge are real.
func TestWiredSessionAndFallback(t *testing.T) {
	port := freePort(t)
	var wired atomic.Bool
	ch := make(chan routeSample, 8)
	srv := spawnConfigured(t, true, port, &memoryStore{}, 10*time.Second, func(n *node) {
		n.watch = func(context.Context, string, string) <-chan routeSample { return ch }
		n.local = func() []string {
			if wired.Load() {
				return []string{localhost, "127.0.0.2"}
			}
			return []string{localhost}
		}
	})
	win := spawn(t, false, port, &memoryStore{}, 10*time.Second)
	ms, ws := pair(t, srv, win)
	wired.Store(true)
	s := routeSample{"en0", false, "127.0.0.2"}
	ch <- s
	event := func(kind string) {
		t.Helper()
		select {
		case ev := <-srv.events:
			if ev.Event != "route" || ev.Kind != kind || ev.Session != ms {
				t.Fatalf("wrong transition %s %s", ev.Event, ev.Kind)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("missing", kind)
		}
	}
	event("lan")
	deadline := time.Now().Add(time.Second)
	for {
		data, _ := win.memory.load()
		var c credential
		if json.Unmarshal(data, &c) == nil && slices.Equal(c.Addresses, []string{localhost, s.candidate}) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("existing Windows client did not learn address")
		}
		time.Sleep(time.Millisecond * 10)
	}
	time.Sleep(2050 * time.Millisecond)
	win.bridge(ws, "hold", []byte("{\"id\":1}"))
	srv.bridgeEvent(ms, "hold", []byte("{\"id\":1}"))
	ch <- s
	srv.idle(80 * time.Millisecond)
	time.Sleep(2 * time.Second)
	ch <- s
	event("switch")
	srv.status("waiting")
	next := srv.status("connected")
	other := win.status("connected")
	if !next.Bridge || next.PairID != other.PairID || next.Session == ms || other.Session == ws || next.PairID == "" {
		t.Fatal("pair lost")
	}
	win.send(other.Session, "text", []byte("after handover"))
	srv.expectClip("text", next.Session, []byte("after handover"))
	if other.Address == localhost {
		t.Log("secondary loopback unavailable, recovered original session path")
	} else if other.Address != s.candidate {
		t.Fatal("unexpected address")
	}
}
