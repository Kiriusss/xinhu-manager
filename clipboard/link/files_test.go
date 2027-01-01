package link

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func isolateFiles(t *testing.T) string {
	dir := t.TempDir()
	for _, k := range []string{"HOME", "XDG_CACHE_HOME", "LocalAppData", "LOCALAPPDATA"} {
		t.Setenv(k, dir)
	}
	return dir
}

func fileEvent(t *testing.T, e *endpoint, status string) Event {
	t.Helper()
	select {
	case ev := <-e.events:
		if ev.Event != "transfer" || ev.Status != status {
			t.Fatalf("expected transfer %s, got %s %s: %s", status, ev.Event, ev.Status, ev.Message)
		}
		return ev
	case <-time.After(8 * time.Second):
		t.Fatalf("timeout waiting for %s", status)
	}
	return Event{}
}

func fileFixture(t *testing.T, dir string, data []byte) []byte {
	t.Helper()
	paths := []string{filepath.Join(dir, "中文 🦊.bin"), filepath.Join(dir, "empty"), filepath.Join(dir, "second", "中文 🦊.bin")}
	if err := os.Mkdir(filepath.Join(dir, "second"), 0700); err != nil {
		t.Fatal(err)
	}
	for i, p := range paths {
		if err := os.WriteFile(p, [][]byte{data, {}, []byte("different")}[i], 0600); err != nil {
			t.Fatal(err)
		}
	}
	raw, _ := json.Marshal(paths)
	return raw
}

func checkFiles(t *testing.T, e *endpoint, session string, data []byte) {
	t.Helper()
	select {
	case ev := <-e.events:
		if ev.Event != "clip" || ev.Kind != "files" || ev.Session != session {
			t.Fatalf("unexpected event %s %s: %s", ev.Event, ev.Status, ev.Message)
		}
		var paths []string
		if json.Unmarshal(ev.Data, &paths) != nil || len(paths) != 3 || paths[0] == paths[2] {
			t.Fatal("bad local paths")
		}
		cache, _ := os.UserCacheDir()
		for i, p := range paths {
			if filepath.Dir(filepath.Dir(p)) != filepath.Join(cache, "XinhuClipboard", "Transfers") {
				t.Fatal("not a staged copy")
			}
			got, err := os.ReadFile(p)
			if err != nil || !bytes.Equal(got, [][]byte{data, {}, []byte("different")}[i]) {
				t.Fatalf("file %d mismatch: %v", i, err)
			}
		}
	case <-time.After(8 * time.Second):
		t.Fatal("no file clip")
	}
	fileEvent(t, e, "received")
}

func TestFileRoundTrip(t *testing.T) {
	dir := isolateFiles(t)
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	content := make([]byte, 9<<20+65)
	rand.Read(content)
	paths := fileFixture(t, dir, content)
	send := func(src, dst *endpoint, sid, did string) {
		src.send(sid, "files", paths)
		fileEvent(t, src, "sending")
		fileEvent(t, dst, "receiving")
		checkFiles(t, dst, did, content)
		fileEvent(t, src, "sent")
		src.send(sid, "text", []byte("after"))
		dst.expectClip("text", did, []byte("after"))
	}
	send(s, c, ss, cs)
	send(c, s, cs, ss)
	c.commands <- Command{Op: "options", DisableFiles: true}
	// Following text is an ordered barrier after the mode update.
	c.send(cs, "text", []byte("toggle"))
	s.expectClip("text", ss, []byte("toggle"))
	s.send(ss, "files", paths)
	fileEvent(t, s, "failed")
	c.idle(100 * time.Millisecond)
	c.send(cs, "files", paths)
	s.idle(100 * time.Millisecond)
	c.commands <- Command{Op: "options"}
	c.send(cs, "text", []byte("resume"))
	s.expectClip("text", ss, []byte("resume"))
	send(s, c, ss, cs)
}

func TestFileIntegrityAndBounds(t *testing.T) {
	dir := isolateFiles(t)
	paths := fileFixture(t, dir, []byte("test"))
	a := &activation{ctx: context.Background(), events: make(chan Event, 12)}
	tx := transfers{a: a, id: "s", v2: true, peerFiles: true}
	rx := transfers{a: a, id: "c", v2: true, peerFiles: true}
	defer tx.close()
	defer rx.close()
	tx.offer(paths)
	if len(tx.pending) != 1 || bytes.Contains(tx.pending[0].data, []byte(dir)) {
		t.Fatal("absolute path in manifest")
	}
	if !rx.handle(tx.pending[0]) || !tx.handle(rx.pending[0]) || !tx.streaming {
		t.Fatal("missing acceptance")
	}
	for tx.streaming {
		tx.next()
	}
	for _, f := range tx.pending[1:] {
		if f.kind == endFrame {
			f.data[10] ^= 1
		}
		if !rx.handle(f) {
			t.Fatal("invalid state")
		}
	}
	if rx.rx != nil || rx.pending[len(rx.pending)-1].kind != rejectFrame {
		t.Fatal("checksum failure not rejected")
	}
	for len(a.events) > 0 {
		if (<-a.events).Event == "clip" {
			t.Fatal("partial file published")
		}
	}
	cache, _ := os.UserCacheDir()
	if found, _ := filepath.Glob(filepath.Join(cache, "XinhuClipboard", "Transfers", "xh-*")); len(found) != 0 {
		t.Fatal("aborted files retained")
	}
	for _, tc := range []struct {
		k byte
		n uint32
	}{{chunkFrame, blockSize + 9}, {offerFrame, 65536 + 9}, {modeFrame, 0}, {endFrame, 8}, {acceptFrame, 9}} {
		head := []byte{tc.k, 0, 0, 0, 0}
		binary.BigEndian.PutUint32(head[1:], tc.n)
		if _, err := readFrame(bytes.NewReader(head), 0); err != errFrame {
			t.Fatal("invalid size accepted")
		}
	}
}

func TestFileCancellation(t *testing.T) {
	dir := isolateFiles(t)
	paths := fileFixture(t, dir, make([]byte, blockSize+1))
	a := &activation{ctx: context.Background(), events: make(chan Event, 10)}
	tx := transfers{a: a, id: "s", v2: true, peerFiles: true}
	rx := transfers{a: a, id: "c", v2: true, peerFiles: true}
	defer tx.close()
	defer rx.close()
	tx.offer(paths)
	if !rx.handle(tx.pending[0]) || !tx.handle(rx.pending[0]) {
		t.Fatal("offer")
	}
	tx.next()
	if !rx.handle(tx.pending[1]) {
		t.Fatal("chunk")
	}
	rx.close()
	cache, _ := os.UserCacheDir()
	entries, err := os.ReadDir(filepath.Join(cache, "XinhuClipboard", "Transfers"))
	if err != nil || len(entries) != 0 {
		t.Fatal("cancellation left partial files", err)
	}
}

func TestV1NegotiationAndFilesFallback(t *testing.T) {
	a, b := &activation{}, &activation{}
	for _, v := range []*activation{a, b} {
		seed := make([]byte, 32)
		rand.Read(seed)
		var err error
		v.cert, err = certificate(seed)
		if err != nil {
			t.Fatal(err)
		}
		v.until = time.Now().Add(time.Minute)
	}
	x, y := net.Pipe()
	defer x.Close()
	defer y.Close()
	x.SetDeadline(time.Now().Add(3 * time.Second))
	y.SetDeadline(time.Now().Add(3 * time.Second))
	old := b.tlsConfig()
	old.NextProtos = []string{"xinhu-clip-pair/1"}
	client, server := tls.Client(x, old), tls.Server(y, a.tlsConfig())
	done := make(chan error, 1)
	go func() { done <- server.Handshake() }()
	if err := client.Handshake(); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if client.ConnectionState().NegotiatedProtocol != "xinhu-clip-pair/1" {
		t.Fatal("legacy version not negotiated")
	}
	a.ctx = context.Background()
	a.events = make(chan Event, 1)
	tx := transfers{a: a, id: "legacy"}
	tx.offer([]byte(`["/fake"]`))
	if len(tx.pending) != 0 || (<-a.events).Status != "failed" {
		t.Fatal("offered files to a legacy peer")
	}
	go func() { done <- writeFrame(server, textFrame, []byte("text")) }()
	f, err := readFrame(client, 0)
	if err != nil || string(f.data) != "text" || <-done != nil {
		t.Fatal("legacy text failed")
	}
}
