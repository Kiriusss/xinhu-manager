package link

import (
	"context"
	"encoding/json"
	"testing"
	"time"
)

func TestOffsetRecoveryAndFences(t *testing.T) {
	var tx = offset{visit: 11}
	rx := tx
	for i := 1; i <= 35; i++ {
		if !tx.advance(MoveJSON(11, 2, -1)) {
			t.Fatal("advance")
		}
	}
	// 70 ms of 500 Hz motion. Missing the first 34 samples must still
	// produce the full displacement, once, on receipt of the latest one.
	b := tx.bytes()
	if x, y, ok := rx.apply(readOffset(b[:])); !ok || x != 70 || y != -35 {
		t.Fatal("gap", x, y)
	}
	for _, stale := range []offset{tx, {11, 7, 0, 14, -7}, {12, 81, 0, 1, 1}, {11, 36, 1, 72, -36}, {11, 36, 0, 10000, 1}, {11, 1 << 31, 0, 0, 0}} {
		if _, _, ok := rx.apply(stale); ok || rx != tx {
			t.Fatal("bad frame changed position", stale)
		}
	}
	rx.fence++
	if _, _, ok := rx.apply(offset{11, 36, 0, 72, -36}); ok {
		t.Fatal("late motion crossed a click")
	}
	if x, y, ok := rx.apply(offset{11, 38, 1, 76, -38}); !ok || x != 6 || y != -3 {
		t.Fatal("lost movement after click")
	}
	if tx.advance(MoveJSON(9, 1, 1)) || tx.advance(MoveJSON(11, 2049, 0)) {
		t.Fatal("wrong source")
	}
	t.Log("70 ms at 500 Hz: one current offset recovered 35 movements, duplicates and out-of-order packets ignored")
}

func TestMotionGateFences(t *testing.T) {
	for _, data := range []string{`{"id":1}`, `{"gate":0}`, `{"gate":-1}`, `{"gate":1.5}`, `{"gate":"2"}`, `{}`} {
		if motionFence("hold", []byte(data)) {
			t.Fatal("non-acknowledgement changed fence", data)
		}
	}
	rx := offset{visit: 1, seq: 16, x: 48}
	for _, data := range []string{`{"id":1,"gate":1}`, `{"id":1,"gate":2}`} {
		if !motionFence("hold", []byte(data)) || motionFence("alive", []byte(data)) {
			t.Fatal("only the ordered acknowledgement closes a fence", data)
		}
		rx.fence++
	}
	for _, old := range []uint32{0, 1} {
		if _, _, ok := rx.apply(offset{1, 17, old, 144, 0}); ok {
			t.Fatal("late sample crossed a pause or resume", old)
		}
	}
	if dx, dy, ok := rx.apply(offset{1, 17, 2, 49, 0}); !ok || dx != 1 || dy != 0 {
		t.Fatal("replayed movement after resume", dx, dy)
	}
}

func TestMotionReceiptsExpireAndRecover(t *testing.T) {
	mac, win := motionTestPair(t)
	now := time.Now()
	tx := motionTx{offset: offset{visit: 7, seq: 1, x: 1}}
	if !tx.needsCheckpoint(now, win) {
		t.Fatal("unconfirmed UDP cannot be sole path")
	}
	tx.checkpoint(now)
	b, err := mac.read()
	if err != nil {
		t.Fatal(err)
	}
	tx.ack(b[:12], now)
	tx.advance(MoveJSON(7, 1, 0))
	if tx.needsCheckpoint(now.Add(2*time.Millisecond), win) || !tx.pending() {
		t.Fatal("confirmed path should send only a datagram")
	}
	if !tx.needsCheckpoint(now.Add(checkpointPeriod), win) {
		t.Fatal("missing periodic checkpoint")
	}
	tx.ack(b[:12], now.Add(pathTimeout))
	if !tx.needsCheckpoint(now.Add(pathTimeout), win) {
		t.Fatal("replayed receipt prolonged UDP")
	}
	tx.checkpoint(now.Add(pathTimeout))
	if tx.pending() || !tx.needsCheckpoint(now, nil) {
		t.Fatal("TLS fallback")
	}
	win.close()
	if !tx.needsCheckpoint(now.Add(time.Second), win) {
		t.Fatal("write failure")
	}
}

func TestMotionOrderedBridge(t *testing.T) {
	for _, mode := range []string{"datagram", "udp-blackhole", "tls-only", "legacy"} {
		t.Run(mode, func(t *testing.T) {
			proto := motionProtocol
			if mode == "legacy" {
				proto = "xinhu-input/1"
			}
			server, client := motionTestTLS(t, proto)
			var in, out *motionLane
			if mode == "datagram" || mode == "udp-blackhole" {
				in, out = motionTestPair(t)
				if mode == "udp-blackhole" {
					in = nil
				} // silent loss, sender still succeeds
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			mac := &activation{node: &node{server: true}, events: make(chan Event, 1024), interactive: make(chan Command, 8)}
			win := &activation{node: &node{}, events: make(chan Event, 8), interactive: make(chan Command, 128)}
			go mac.runBridge(ctx, cancel, server, in, "m")
			go win.runBridge(ctx, cancel, client, out, "w")
			send := func(kind string, data []byte) {
				select {
				case win.interactive <- Command{Session: "w", Kind: kind, Data: data}:
				case <-ctx.Done():
					t.Fatal("stopped sending")
				}
			}
			var x, y int64
			udpSeen := false
			expect := func(kind string, wantX, wantY int64) {
				t.Helper()
				for {
					select {
					case ev := <-mac.events:
						switch ev.Kind {
						case "motionReady":
							udpSeen = true
							continue
						case "move":
							var p struct {
								ID   uint64
								X, Y int64
							}
							if json.Unmarshal(ev.Data, &p) != nil || p.ID != 1 {
								t.Fatal("bad payload")
							}
							x += p.X
							y += p.Y
							if kind != "move" || x != wantX || y != wantY {
								continue
							}
						}
						if ev.Kind != kind || x != wantX || y != wantY {
							t.Fatalf("got %s at %d,%d, expected %s at %d,%d", ev.Kind, x, y, kind, wantX, wantY)
						}
						return
					case <-ctx.Done():
						t.Fatalf("bridge timeout %s at %d,%d", kind, x, y)
					}
				}
			}
			send("enter", []byte(`{"id":1,"motion":true}`))
			expect("enter", 0, 0)
			send("move", MoveJSON(1, 1, 1))
			expect("move", 1, 1)
			time.Sleep(20 * time.Millisecond)
			for i, kind := range []string{"button", "key", "scroll", "key", "button"} {
				for range 60 {
					send("move", MoveJSON(1, 3, -1))
				}
				send(kind, []byte(`{"id":1}`))
				expect(kind, 1+int64(i+1)*180, 1-int64(i+1)*60)
			}
			send("move", MoveJSON(1, -1, 6))
			expect("move", 900, -293)
			// x=5, left 30 then right 30 must touch the edge and end
			// 30 points inside, not vanish into a zero displacement.
			for range 10 {
				send("move", MoveJSON(1, -3, 0))
			}
			for range 10 {
				send("move", MoveJSON(1, 3, 0))
			}
			send("button", []byte(`{"id":1}`))
			expect("move", 870, -293)
			expect("button", 900, -293)
			// The final pre-pause burst must be delivered before the first
			// acknowledgement even if its datagrams never reached the Mac.
			for range 20 {
				send("move", MoveJSON(1, 2, 0))
			}
			for _, hold := range []string{`{"id":1,"gate":1}`, `{"id":1}`, `{"id":1,"gate":1}`, `{"id":1,"gate":2}`} {
				send("hold", []byte(hold))
				expect("hold", 940, -293)
			}
			send("move", MoveJSON(1, 1, 0))
			expect("move", 941, -293)
			send("leave", []byte(`{"id":1}`))
			expect("leave", 941, -293)
			if udpSeen != (mode == "datagram") {
				t.Fatal("wrong lane", udpSeen)
			}
		})
	}
}

func TestMotionPairedSession(t *testing.T) {
	mac, win := peers(t)
	code := request(t, mac, win)
	mac.confirm(code)
	win.confirm(code)
	m, w := mac.status("connected"), win.status("connected")
	if !m.FastMotion || !w.FastMotion {
		t.Fatal("missing v2")
	}
	start := []byte(`{"id":21,"motion":true,"edge":"right","pos":0.5,"center":true,"edgeReturn":false}`)
	win.bridge(w.Session, "enter", start)
	mac.bridgeEvent(m.Session, "enter", start)
	id := []byte(`{"id":21}`)
	mac.bridge(m.Session, "accept", id)
	win.bridgeEvent(w.Session, "accept", id)
	sent, got, events := 0, 0, 0
	udp := false
	timer := time.NewTimer(6 * time.Second)
	defer timer.Stop()
	ticker := time.NewTicker(2 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			win.bridge(w.Session, "move", MoveJSON(21, 1, 0))
			sent++
			if sent == 300 {
				ticker.Stop()
				win.bridge(w.Session, "leave", id)
			}
		case e := <-mac.events:
			if e.Session != m.Session {
				t.Fatal("disconnected")
			}
			switch e.Kind {
			case "motionReady":
				udp = true
			case "leave":
				if got != 300 || !udp || sent != 300 {
					t.Fatal(sent, got, udp)
				}
				t.Logf("paired encrypted input, %d source movements, %d updates, displacement %d", sent, events, got)
				return
			case "move":
				var p struct{ ID, X, Y int }
				if json.Unmarshal(e.Data, &p) != nil || p.ID != 21 || p.X <= 0 || p.Y != 0 {
					t.Fatal("bad delta")
				}
				events++
				got += p.X
			default:
				t.Fatal("unexpected packet", e.Kind)
			}
		case <-timer.C:
			t.Fatal("timeout")
		}
	}
}
