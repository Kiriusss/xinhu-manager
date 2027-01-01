package link

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"
)

// The two loopback peers use disposable keys, their own ephemeral port and
// in-memory images. No desktop, real user clipboard or real network peer.
func TestWindowsToMacSustainedInput(t *testing.T) {
	fast := os.Getenv("XINHU_STABILITY_TEST") == "fast"
	step := 1
	if fast {
		step = 4
	}
	if !fast && os.Getenv("XINHU_STABILITY_TEST") != "1" {
		t.Skip("set XINHU_STABILITY_TEST=1 (legacy) or fast (500 Hz) for the one-minute loopback run")
	}
	mac, win := peers(t)
	ms, ws := pair(t, mac, win)
	big := largePNG(t)
	moves, scrolls, beats, pictures := 0, 0, 0, 0
	var longest time.Duration
	for visit := 1; visit <= 3; visit++ {
		id := []byte(fmt.Sprintf(`{"id":%d}`, visit))
		enter := []byte(fmt.Sprintf(`{"id":%d,"pos":0.52,"edge":"right"}`, visit))
		if fast {
			enter = []byte(fmt.Sprintf(`{"id":%d,"motion":true,"pos":0.52,"edge":"right"}`, visit))
		}
		win.bridge(ws, "enter", enter)
		mac.bridgeEvent(ms, "enter", enter)
		mac.bridge(ms, "accept", id)
		win.bridgeEvent(ws, "accept", id)
		// Receive bulk data independently of the interactive messages.
		// Alternate partial wheel, button and modifier packets with motion.
		ticker := time.NewTicker(8 * time.Millisecond / time.Duration(step))
		received, ack := 0, 0
		moving, held := 0, 0
		var pending time.Time
		countMovement := func(ev Event) {
			var p struct{ ID, X, Y int }
			if json.Unmarshal(ev.Data, &p) != nil || p.ID != visit || p.Y != 0 || p.X <= 0 {
				t.Fatal("offset")
			}
			moving += p.X
		}
		var udp bool
		for tick := 0; tick < 2500*step; {
			select {
			case <-ticker.C:
				if tick%(500*step) == 0 {
					mac.commands <- Command{Op: "send", Kind: "png", Session: ms, ImageID: uint64(1 + tick/(500*step)), Data: big}
				}
				if tick%(15*step) == 0 {
					if !pending.IsZero() {
						if time.Since(pending) >= 500*time.Millisecond {
							t.Fatal("heartbeat timeout")
						}
					} else {
						pending = time.Now()
						win.bridge(ws, "hold", id)
					}
				}
				if tick%(25*step) == 0 {
					win.bridge(ws, "scroll", []byte(fmt.Sprintf(`{"id":%d,"x":0,"y":%d}`, visit, 30*(1-2*(scrolls%2)))))
					scrolls++
				}
				if tick%(125*step) == 0 || tick%(125*step) == 1 {
					down := tick%(125*step) == 0
					win.bridge(ws, "key", []byte(fmt.Sprintf(`{"id":%d,"key":164,"down":%t}`, visit, down)))
					win.bridge(ws, "button", []byte(fmt.Sprintf(`{"id":%d,"button":0,"down":%t}`, visit, down)))
				}
				win.bridge(ws, "move", []byte(fmt.Sprintf(`{"id":%d,"x":%d,"y":0}`, visit, 1)))
				tick++
				moves++
			case ev := <-mac.events:
				if ev.Session != ms {
					t.Fatal("Mac session changed")
				}
				if ev.Event == "image" && ev.Status == "ready" && ev.ImageID == uint64(ack+1) {
					ack++
					pictures++
					continue
				}
				if ev.Event != "bridge" {
					t.Fatal("Mac unexpected event", ev.Event, ev.Status)
				}
				switch ev.Kind {
				case "motionReady":
					udp = true
				case "hold":
					mac.bridge(ms, "alive", id)
				case "move":
					countMovement(ev)
				case "scroll":
					received++
				case "button", "key":
					if bytes.Contains(ev.Data, []byte("true")) {
						held++
					} else {
						held--
					}
				default:
					t.Fatal("unexpected input", ev.Kind)
				}
			case ev := <-win.events:
				if ev.Session != ws {
					t.Fatal("Windows session changed")
				}
				switch ev.Event {
				case "clip":
					if ev.Kind != "png" || !bytes.Equal(ev.Data, big) {
						t.Fatal("corrupt clipboard image")
					}
					win.commands <- Command{Op: "imageResult", Session: ws, ImageID: ev.ImageID, OK: true}
				case "bridge":
					if ev.Kind != "alive" || !bytes.Equal(ev.Data, id) || pending.IsZero() {
						t.Fatal("invalid keepalive")
					}
					elapsed := time.Since(pending)
					if elapsed >= 500*time.Millisecond {
						t.Fatal("late keepalive")
					}
					longest = max(longest, elapsed)
					beats++
					pending = time.Time{}
				default:
					t.Fatal("Windows unexpected event", ev.Event, ev.Status)
				}
			}
		}
		ticker.Stop()
		win.bridge(ws, "leave", id)
		for {
			ev := nextImageEvent(t, mac.events, "bridge")
			if ev.Kind == "leave" {
				break
			}
			if ev.Kind != "move" {
				t.Fatal("unflushed input", ev.Kind)
			}
			countMovement(ev)
		}
		if udp != fast || !pending.IsZero() || held != 0 || moving != 2500*step || received != 100 || ack != 5 {
			t.Fatalf("visit %d moves %d scroll %d held %d images %d", visit, moving, received, held, ack)
		}
		t.Logf("visit %d all messages verified, worst heartbeat %s", visit, longest)
		if visit < 3 {
			mac.op("stop")
			mac.status("paused")
			win.status("waiting")
			mac.op("start")
			m, w := mac.status("connected"), win.status("connected")
			if !m.Bridge || !w.Bridge || ms == m.Session || ws == w.Session {
				t.Fatal("bad reconnect")
			}
			ms, ws = m.Session, w.Session
		}
	}
	t.Logf("moves %d wheel %d image receipts %d (%d bytes each) heartbeats %d max %s", moves, scrolls, pictures, len(big), beats, longest)
}
