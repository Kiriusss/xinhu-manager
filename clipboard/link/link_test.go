package link

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/color"
	"image/png"
	"net"
	"slices"
	"strconv"
	"sync"
	"testing"
	"time"
)

const localhost = "127.0.0.1"

type memoryStore struct {
	sync.Mutex
	data []byte
	fail bool
}

func (s *memoryStore) load() ([]byte, error) {
	s.Lock()
	defer s.Unlock()
	return bytes.Clone(s.data), nil
}
func (s *memoryStore) save(data []byte) error {
	s.Lock()
	defer s.Unlock()
	if s.fail {
		return errStore
	}
	s.data = bytes.Clone(data)
	return nil
}

type endpoint struct {
	t        *testing.T
	memory   *memoryStore
	commands chan Command
	events   chan Event
}

func freePort(t *testing.T) int {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	return listener.Addr().(*net.TCPAddr).Port
}

func spawn(t *testing.T, server bool, port int, store *memoryStore, timeout time.Duration) *endpoint {
	return spawnConfigured(t, server, port, store, timeout, nil)
}
func spawnConfigured(t *testing.T, server bool, port int, store *memoryStore, timeout time.Duration, configure func(*node)) *endpoint {
	n := newNode(server, store.load, store.save)
	n.local = func() []string { return []string{localhost} }
	n.port = port
	n.loopback = true
	n.pairTimeout = timeout
	n.retry = 50 * time.Millisecond
	n.ping = time.Second
	if configure != nil {
		configure(n)
	}
	e := &endpoint{t, store, make(chan Command, 8), make(chan Event, 64)}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		n.run(ctx, e.commands, func(ev Event) {
			select {
			case e.events <- ev:
			case <-ctx.Done():
			}
		})
	}()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Fatal("network worker did not stop")
		}
	})
	return e
}

func peers(t *testing.T) (*endpoint, *endpoint) {
	port := freePort(t)
	return spawn(t, true, port, &memoryStore{}, 10*time.Second), spawn(t, false, port, &memoryStore{}, 10*time.Second)
}

func (e *endpoint) status(status string) Event {
	e.t.Helper()
	timer := time.NewTimer(4 * time.Second)
	defer timer.Stop()
	for {
		select {
		case ev := <-e.events:
			if ev.Status == status && ev.Event == "state" {
				return ev
			}
			if ev.Event != "state" || (ev.Status != "pairing" && ev.Status != "waiting") {
				e.t.Fatalf("expected %s, got %s %s %s", status, ev.Event, ev.Status, ev.Message)
			}
		case <-timer.C:
			e.t.Fatalf("timed out waiting for %s", status)
		}
	}
}

func (e *endpoint) expectClip(kind, session string, want []byte) {
	e.t.Helper()
	select {
	case ev := <-e.events:
		if ev.Event != "clip" || ev.Kind != kind || ev.Session != session || !bytes.Equal(ev.Data, want) {
			e.t.Fatalf("unexpected event %s %s", ev.Event, ev.Status)
		}
	case <-time.After(4 * time.Second):
		e.t.Fatal("no clipboard frame")
	}
}

func (e *endpoint) idle(duration time.Duration) {
	e.t.Helper()
	deadline := time.After(duration)
	for {
		select {
		case ev := <-e.events:
			if ev.Status != "waiting" {
				e.t.Fatalf("unexpected event %s %s", ev.Event, ev.Status)
			}
		case <-deadline:
			return
		}
	}
}

func (e *endpoint) op(op string)        { e.commands <- Command{Op: op} }
func (e *endpoint) confirm(code string) { e.commands <- Command{Op: "confirm", Code: code} }
func (e *endpoint) send(session, kind string, data []byte) {
	e.commands <- Command{Op: "send", Session: session, Kind: kind, Data: data}
}

func request(t *testing.T, server, client *endpoint) string {
	t.Helper()
	server.op("pair")
	if ev := server.status("pairing"); ev.Address != localhost {
		t.Fatal("wrong server address")
	}
	client.commands <- Command{Op: "pair", Address: localhost}
	code := client.status("confirm").Code
	if code != server.status("confirm").Code || len(code) != 6 {
		t.Fatal("verification code mismatch")
	}
	return code
}

func pair(t *testing.T, server, client *endpoint) (string, string) {
	t.Helper()
	code := request(t, server, client)
	server.confirm(code)
	client.confirm(code)
	s, c := server.status("connected"), client.status("connected")
	if s.Session == "" || c.Session == "" {
		t.Fatal("empty connection generation")
	}
	return s.Session, c.Session
}

func samplePNG(t *testing.T) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, 3, 2))
	img.SetNRGBA(1, 1, color.NRGBA{R: 42, G: 32, B: 128, A: 120})
	var out bytes.Buffer
	if err := png.Encode(&out, img); err != nil {
		t.Fatal(err)
	}
	return out.Bytes()
}

func TestPairSyncPauseResumeForget(t *testing.T) {
	s, c := peers(t)
	for _, e := range []*endpoint{s, c} {
		e.op("start")
		e.status("unpaired")
	}
	code := request(t, s, c)
	c.confirm(code + "x")
	s.confirm(code)
	s.status("pairing")
	c.send("", "text", []byte("not yet"))
	s.idle(80 * time.Millisecond)
	for _, e := range []*endpoint{s, c} {
		if raw, _ := e.memory.load(); len(raw) > 0 {
			t.Fatal("credentials written before mutual approval")
		}
	}
	c.confirm(code)
	ss, cs := s.status("connected").Session, c.status("connected").Session
	text, img := []byte("心狐 🦊\nテスト"), samplePNG(t)
	for _, kind := range []string{"text", "png"} {
		data := text
		if kind == "png" {
			data = img
		}
		s.send(ss, kind, data)
		c.expectClip(kind, cs, data)
		c.send(cs, kind, data)
		s.expectClip(kind, ss, data)
	}
	for _, e := range []*endpoint{s, c} {
		raw, _ := e.memory.load()
		if len(raw) == 0 || bytes.Contains(raw, text) || bytes.Contains(raw, img) {
			t.Fatal("bad persistent state")
		}
	}
	c.op("stop")
	c.status("paused")
	s.status("waiting")
	c.send(cs, "text", []byte("paused client"))
	s.send(ss, "text", []byte("client offline"))
	c.op("start")
	newS, newC := s.status("connected").Session, c.status("connected").Session
	if ss == newS || cs == newC {
		t.Fatal("stale session")
	}
	c.send(cs, "text", []byte("late callback"))
	s.send(ss, "text", []byte("late callback"))
	s.idle(80 * time.Millisecond)
	c.idle(80 * time.Millisecond)
	s.send(newS, "text", text)
	c.expectClip("text", newC, text)
	s.op("stop")
	s.status("paused")
	c.status("waiting")
	s.op("start")
	s.status("connected")
	c.status("connected")
	s.op("forget")
	s.status("unpaired")
	c.status("waiting")
	c.op("forget")
	c.status("unpaired")
	for _, e := range []*endpoint{s, c} {
		if raw, _ := e.memory.load(); len(raw) != 0 {
			t.Fatal("forget retained credentials")
		}
	}
}

func TestCancellationAndExpiry(t *testing.T) {
	s, c := peers(t)
	code := request(t, s, c)
	c.confirm(code)
	c.status("pairing")
	s.op("stop")
	s.status("paused")
	c.status("error")
	for _, e := range []*endpoint{s, c} {
		if raw, _ := e.memory.load(); len(raw) != 0 {
			t.Fatal("credentials saved on cancel")
		}
	}
	expiring := spawn(t, true, freePort(t), &memoryStore{}, 120*time.Millisecond)
	expiring.op("pair")
	expiring.status("pairing")
	expiring.status("error")
}

func TestPeerPinning(t *testing.T) {
	for _, which := range []string{"server", "client"} {
		t.Run(which, func(t *testing.T) {
			s, c := peers(t)
			pair(t, s, c)
			s.op("stop")
			c.op("stop")
			s.status("paused")
			c.status("paused")
			changed := c
			if which == "server" {
				changed = s
			}
			raw, _ := changed.memory.load()
			var creds credential
			if err := json.Unmarshal(raw, &creds); err != nil {
				t.Fatal(err)
			}
			creds.Seed[0] ^= 1
			altered, _ := json.Marshal(creds)
			changed.memory.save(altered)
			s.op("start")
			s.status("waiting")
			c.op("start")
			c.status("waiting")
			c.idle(200 * time.Millisecond)
			s.idle(50 * time.Millisecond)
			// A rejected candidate does not lock out the original peer.
			c.op("stop")
			s.op("stop")
			s.status("paused")
			c.status("paused")
			changed.memory.save(raw)
			s.op("start")
			s.status("waiting")
			c.op("start")
			s.status("connected")
			c.status("connected")
		})
	}
}

func TestStorageFailure(t *testing.T) {
	s, c := peers(t)
	code := request(t, s, c)
	s.memory.Lock()
	s.memory.fail = true
	s.memory.Unlock()
	s.confirm(code)
	c.confirm(code)
	s.status("error")
	c.status("error")
	if raw, _ := c.memory.load(); len(raw) != 0 {
		t.Fatal("failed pairing was not rolled back")
	}
}

func TestFrameAndNetworkBounds(t *testing.T) {
	for _, h := range [][]byte{{textFrame, 255, 255, 255, 255}, {pngFrame, 0, 128, 0, 1}, {textFrame, 0, 16, 0, 1}, {pingFrame, 0, 0, 0, 1}, {readyFrame, 0, 0, 0, 0}, {0, 0, 0, 0, 0}} {
		if _, err := readFrame(bytes.NewReader(h), 0); !errors.Is(err, errFrame) {
			t.Fatalf("bad frame accepted: %v", h)
		}
	}
	if _, err := readFrame(bytes.NewReader([]byte{textFrame, 0, 0, 0, 8}), approveFrame); !errors.Is(err, errFrame) {
		t.Fatal("accepted text before confirmation")
	}
	for _, p := range []Clip{{"text", nil}, {"text", []byte("a\x00b")}, {"text", []byte{0xff}}, {"text", bytes.Repeat([]byte("a"), maxText+1)}, {"png", []byte("not PNG")}, {"file", []byte("file")}} {
		if validClip(p.Kind, p.Data) {
			t.Fatal("accepted invalid clipboard")
		}
	}
	a := &activation{node: &node{}}
	for _, s := range []string{"0.0.0.0", "127.0.0.1", "8.8.8.8", "100.63.0.1", "100.128.0.1", "::1", "::ffff:192.168.0.1", "169.254.10.1", "mac.local"} {
		if a.allowed(s) {
			t.Errorf("unexpected address accepted: %s", s)
		}
	}
	a.cred.Addresses = []string{"100.90.2.8"}
	changed, err := a.updateAddresses([]byte("10.1.2.3,192.168.1.9,10.1.2.3"), "192.168.1.9")
	if !changed || err != nil || !slices.Equal(a.cred.Addresses, []string{"192.168.1.9", "10.1.2.3", "100.90.2.8"}) {
		t.Fatal("Tailscale route not retained after network change")
	}
	if _, err := a.updateAddresses([]byte("10.1.2.3,1.1.1.1"), "192.168.1.9"); err == nil {
		t.Fatal("public address accepted")
	}
}

func TestSimultaneousLargeCopies(t *testing.T) {
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	// Fill both socket send buffers. A single read/write worker per peer
	// would deadlock here under simultaneous pastes.
	img := image.NewNRGBA(image.Rect(0, 0, 1280, 1200))
	var encoded bytes.Buffer
	encoder := png.Encoder{CompressionLevel: png.NoCompression}
	if err := encoder.Encode(&encoded, img); err != nil {
		t.Fatal(err)
	}
	if encoded.Len() < 5<<20 {
		t.Fatal("image fixture is too small")
	}
	c.send(cs, "png", encoded.Bytes())
	s.send(ss, "png", encoded.Bytes())
	s.expectClip("png", ss, encoded.Bytes())
	c.expectClip("png", cs, encoded.Bytes())
}

func TestPlaintextRejectedBeforeHandshake(t *testing.T) {
	port := freePort(t)
	s := spawn(t, true, port, &memoryStore{}, 5*time.Second)
	c := spawn(t, false, port, &memoryStore{}, 5*time.Second)
	s.op("pair")
	s.status("pairing")
	raw, err := net.Dial("tcp4", net.JoinHostPort(localhost, strconv.Itoa(port)))
	if err != nil {
		t.Fatal(err)
	}
	raw.SetDeadline(time.Now().Add(time.Second))
	if err := writeFrame(raw, textFrame, []byte("unprotected")); err != nil {
		t.Fatal(err)
	}
	raw.Close()
	s.idle(50 * time.Millisecond)
	c.commands <- Command{Op: "pair", Address: localhost}
	code := c.status("confirm").Code
	if code != s.status("confirm").Code {
		t.Fatal("failed to accept valid TLS client")
	}
}
