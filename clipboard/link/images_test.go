package link

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"image"
	"image/png"
	"net"
	"testing"
	"time"
)

func largePNG(t *testing.T) []byte {
	t.Helper()
	var out bytes.Buffer
	encoder := png.Encoder{CompressionLevel: png.NoCompression}
	if err := encoder.Encode(&out, image.NewNRGBA(image.Rect(0, 0, 2048, 1152))); err != nil {
		t.Fatal(err)
	}
	if out.Len() <= legacyPNG || out.Len() > maxPNG {
		t.Fatal("invalid large PNG fixture")
	}
	return out.Bytes()
}

func nextImageEvent(t *testing.T, events <-chan Event, event string) Event {
	t.Helper()
	select {
	case ev := <-events:
		if ev.Event != event {
			t.Fatalf("expected %s, got %s %s", event, ev.Event, ev.Status)
		}
		return ev
	case <-time.After(5 * time.Second):
		t.Fatalf("timeout waiting for %s", event)
		return Event{}
	}
}

func TestImageWriteReceipts(t *testing.T) {
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	big := largePNG(t)
	// No success confirmation merely for receiving bytes. A busy or disabled
	// clipboard must produce a negative result, not leave the sender guessing.
	for i, ok := range []bool{true, false} {
		tx, rx, sid, rid := s, c, ss, cs
		if i == 1 {
			tx, rx, sid, rid = c, s, cs, ss
		}
		tx.commands <- Command{Op: "send", Kind: "png", Data: big, Session: sid, ImageID: 93}
		ev := nextImageEvent(t, rx.events, "clip")
		if ev.ImageID != 1 || ev.Kind != "png" || ev.Session != rid || !bytes.Equal(ev.Data, big) {
			t.Fatal("bad v3 image")
		}
		rx.commands <- Command{Op: "imageResult", Session: "stale", ImageID: ev.ImageID, OK: !ok}
		tx.idle(25 * time.Millisecond)
		rx.commands <- Command{Op: "imageResult", Session: rid, ImageID: ev.ImageID, OK: ok}
		result := nextImageEvent(t, tx.events, "image")
		if result.ImageID != 93 || result.Session != sid || (ok && result.Status != "ready") || (!ok && result.Status != "failed") || len(result.Data) != 0 {
			t.Fatal("incorrect receipt")
		}
	}
	img := samplePNG(t)
	s.send(ss, "png", img)
	first := nextImageEvent(t, c.events, "clip")
	s.send(ss, "png", img)
	last := nextImageEvent(t, c.events, "clip")
	if first.ImageID != 2 || last.ImageID != 3 {
		t.Fatal("wrong image sequence")
	}
	c.commands <- Command{Op: "imageResult", Session: cs, ImageID: first.ImageID, OK: true}
	c.commands <- Command{Op: "imageResult", Session: cs, ImageID: last.ImageID, OK: false}
	if nextImageEvent(t, s.events, "image").Status != "failed" {
		t.Fatal("old receipt replaced latest result")
	}
	c.commands <- Command{Op: "imageResult", Session: cs, ImageID: last.ImageID, OK: true}
	s.idle(30 * time.Millisecond)
}

func TestV2KeepsImageLimitAndSession(t *testing.T) {
	// Negotiate with a v2-only TLS client. No oversized frame or v3 receipt
	// may appear on the stream even when a user tries a large screenshot.
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	makeEndpoint := func(server bool) *activation {
		a := &activation{node: newNode(server, nil, nil), ctx: ctx, events: make(chan Event, 8), outgoing: make(chan Command, 1)}
		seed := make([]byte, 32)
		rand.Read(seed)
		var err error
		a.cert, err = certificate(seed)
		if err != nil {
			t.Fatal(err)
		}
		a.until = time.Now().Add(time.Minute)
		return a
	}
	a, b := makeEndpoint(true), makeEndpoint(false)
	old := b.tlsConfig()
	old.NextProtos = []string{"xinhu-clip-pair/2", "xinhu-clip-pair/1"}
	done := make(chan error, 1)
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	raw, err := net.Dial("tcp4", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	incoming, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer incoming.Close()
	client, server := tls.Client(raw, old), tls.Server(incoming, a.tlsConfig())
	client.SetDeadline(time.Now().Add(5 * time.Second))
	go func() {
		if err := server.Handshake(); err != nil {
			done <- err
			return
		}
		done <- a.sync(server, true, false, true)
	}()
	if err := client.Handshake(); err != nil {
		t.Fatal(err)
	}
	if client.ConnectionState().NegotiatedProtocol != "xinhu-clip-pair/2" {
		t.Fatal("expected v2")
	}
	st := nextImageEvent(t, a.events, "state")
	if st.Status != "connected" || st.ImageReceipts {
		t.Fatal("unexpected legacy capability")
	}
	a.outgoing <- Command{Session: st.Session, Kind: "png", Data: largePNG(t), ImageID: 97}
	failure := nextImageEvent(t, a.events, "image")
	if failure.Status != "failed" || failure.ImageID != 97 {
		t.Fatal("missing legacy warning")
	}
	small := samplePNG(t)
	a.outgoing <- Command{Session: st.Session, Kind: "png", Data: small}
	f, err := readFrame(client, 0)
	if err != nil || f.kind != pngFrame || !bytes.Equal(f.data, small) {
		t.Fatal("legacy image connection broken", err)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("did not stop")
	}
}

func TestV3ImageBounds(t *testing.T) {
	for _, tc := range []struct {
		kind byte
		size uint32
		v3   bool
	}{
		{pngFrame, legacyPNG + 1, false}, {pngFrame, maxPNG + 1, true}, {imageResultFrame, 9, false}, {imageResultFrame, 8, true}, {imageResultFrame, 10, true},
	} {
		h := []byte{tc.kind, 0, 0, 0, 0}
		binary.BigEndian.PutUint32(h[1:], tc.size)
		if _, err := readSessionFrame(bytes.NewReader(h), 0, tc.v3); err != errFrame {
			t.Fatalf("bad length accepted: %v", tc)
		}
	}
}
