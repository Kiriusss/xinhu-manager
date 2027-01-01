package link

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func (e *endpoint) bridge(id, kind string, b []byte) {
	e.commands <- Command{Op: "bridge", Session: id, Kind: kind, Data: b}
}
func (e *endpoint) bridgeEvent(id, kind string, b []byte) {
	e.t.Helper()
	ev := nextImageEvent(e.t, e.events, "bridge")
	if ev.Kind != kind || ev.Session != id || !bytes.Equal(ev.Data, b) {
		e.t.Fatalf("incorrect %s bridge packet %s", kind, ev.Kind)
	}
}
func TestBridgeAndClipboardIsolation(t *testing.T) {
	s, c := peers(t)
	code := request(t, s, c)
	s.confirm(code)
	c.confirm(code)
	se, ce := s.status("connected"), c.status("connected")
	if !se.Bridge || !ce.Bridge || !se.ImageReceipts || !ce.ImageReceipts {
		t.Fatal("expected v4 dedicated socket")
	}
	ss, cs := se.Session, ce.Session
	for _, item := range []struct {
		sender, receiver *endpoint
		from, to, kind   string
		data             []byte
	}{
		{c, s, cs, ss, "caps", []byte(`{"input":true,"audio":true}`)},
		{s, c, ss, cs, "allow", []byte(`{"input":true}`)},
		{c, s, cs, ss, "enter", []byte(`{"id":1,"edge":"left","pos":0.6}`)},
		{s, c, ss, cs, "accept", []byte(`{"id":1}`)},
		{c, s, cs, ss, "key", []byte(`{"id":1,"key":65,"down":true}`)},
		{c, s, cs, ss, "pcm", make([]byte, 3840)},
		{s, c, ss, cs, "return", []byte(`{"id":1,"pos":0.7}`)},
		{s, c, ss, cs, "renter", []byte(`{"id":1,"edge":"left","pos":0.6}`)},
		{c, s, cs, ss, "raccept", []byte(`{"id":1}`)},
		{s, c, ss, cs, "rmove", []byte(`{"id":1,"x":1,"y":20}`)},
		{c, s, cs, ss, "rreturn", []byte(`{"id":1,"pos":0.4}`)},
		{s, c, ss, cs, "capture", []byte("primary")},
		{c, s, cs, ss, "screenshot", samplePNG(t)},
		{s, c, ss, cs, "action", []byte("inbox")},
		{c, s, cs, ss, "stats", []byte(`{"cpu":8}`)},
	} {
		item.sender.bridge(item.from, item.kind, item.data)
		item.receiver.bridgeEvent(item.to, item.kind, item.data)
	}
	for _, b := range []struct {
		mac  bool
		kind string
		data []byte
	}{
		{true, "key", []byte("{}")}, {false, "rkey", []byte("{}")}, {false, "pcm", []byte{1, 2}}, {false, "pcm", make([]byte, 16388)},
		{true, "action", []byte("arbitrary")}, {true, "capture", []byte("other")}, {false, "move", []byte("broken")}, {true, "response", []byte("oops")}, {true, "allow", make([]byte, 6000)},
	} {
		if validBridge(b.mac, b.kind, b.data) {
			t.Fatalf("invalid message accepted %s", b.kind)
		}
	}
	s.bridge("old", "action", []byte("lock"))
	c.bridge("old", "key", []byte("{}"))
	s.idle(20 * time.Millisecond)
	c.idle(20 * time.Millisecond)
	big := largePNG(t)
	c.send(cs, "png", big)
	now := time.Now()
	for i := 0; i < 100; i++ {
		s.bridge(ss, "alive", []byte(`{"id":1}`))
		c.bridgeEvent(cs, "alive", []byte(`{"id":1}`))
	}
	t.Logf("100 side messages with concurrent %d-byte PNG: %s", len(big), time.Since(now))
	s.expectClip("png", ss, big)
	s.op("stop")
	s.status("paused")
	c.status("waiting")
	s.op("start")
	se2, ce2 := s.status("connected"), c.status("connected")
	if !ce2.Bridge || !se2.Bridge || se2.Session == ss || ce2.Session == cs {
		t.Fatal("session reuse")
	}
	s.bridge(ss, "action", []byte("lock"))
	c.idle(40 * time.Millisecond)
}
func TestHistorySessionPrivacy(t *testing.T) {
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	s.send(ss, "text", []byte("preference disabled"))
	c.expectClip("text", cs, []byte("preference disabled"))
	s.idle(20 * time.Millisecond)
	cmd := func(kind string, id uint64) {
		s.commands <- Command{Op: "history", Session: ss, Kind: kind, HistoryID: id}
	}
	items := func(on bool) []historyItem {
		ev := nextImageEvent(t, s.events, "history")
		var list []historyItem
		if (ev.Status == "on") != on || json.Unmarshal(ev.Data, &list) != nil {
			t.Fatal("history state")
		}
		return list
	}
	cmd("on", 0)
	if len(items(true)) != 0 {
		t.Fatal("old copies collected")
	}
	var last uint64
	for i := 0; i < 15; i++ {
		b := []byte(fmt.Sprintf("test 🦊 %d", i))
		c.send(cs, "text", b)
		list := items(true)
		if len(list) != min(i+1, 10) {
			t.Fatal("history count")
		}
		last = list[0].ID
		s.expectClip("text", ss, b)
	}
	cmd("recall", last)
	s.expectClip("text", ss, []byte("test 🦊 14"))
	c.idle(30 * time.Millisecond)
	cmd("clear", 0)
	if len(items(true)) != 0 {
		t.Fatal("not cleared")
	}
	s.send(ss, "png", samplePNG(t))
	if len(items(true)) != 1 {
		t.Fatal("png not saved")
	}
	c.expectClip("png", cs, samplePNG(t))
	cmd("off", 0)
	if len(items(false)) != 0 {
		t.Fatal("history retained")
	}
	cmd("recall", last)
	s.idle(30 * time.Millisecond)
	cmd("on", 0)
	items(true)
	s.op("stop")
	s.status("paused")
	c.status("waiting")
	s.op("start")
	ss = s.status("connected").Session
	cs = c.status("connected").Session
	c.send(cs, "text", []byte("fresh"))
	s.expectClip("text", ss, []byte("fresh"))
}
func TestDropAndReceiveFolder(t *testing.T) {
	d := isolateFiles(t)
	dir := filepath.Join(d, "小狐示例")
	if os.Mkdir(dir, 0700) != nil || os.WriteFile(filepath.Join(dir, "example.txt"), []byte("abc"), 0600) != nil {
		t.Fatal("fixture")
	}
	raw, _ := json.Marshal([]string{dir})
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	s.send(ss, "drop", raw)
	fileEvent(t, s, "packing")
	fileEvent(t, s, "sending")
	fileEvent(t, c, "receiving")
	ev := nextImageEvent(t, c.events, "clip")
	var paths []string
	if ev.Kind != "files" || ev.Session != cs || json.Unmarshal(ev.Data, &paths) != nil || len(paths) != 1 || filepath.Base(paths[0]) != "小狐示例.zip" {
		t.Fatal("unexpected payload")
	}
	fileEvent(t, c, "received")
	fileEvent(t, s, "sent")
}

func TestIndependentShotAndClipboard(t *testing.T) {
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	for i := 0; i < 24; i++ {
		shot := samplePNG(t)
		c.bridge(cs, "screenshot", shot)
		c.send(cs, "text", []byte("copy"))
		sawShot, sawText := false, false
		for j := 0; j < 2; j++ {
			select {
			case e := <-s.events:
				if e.Session != ss {
					t.Fatal("wrong session")
				}
				if e.Event == "bridge" && e.Kind == "screenshot" && bytes.Equal(e.Data, shot) {
					sawShot = true
				}
				if e.Event == "clip" && e.Kind == "text" && string(e.Data) == "copy" {
					sawText = true
				}
			case <-time.After(2 * time.Second):
				t.Fatal("concurrent shot or copy dropped")
			}
		}
		if !sawShot || !sawText {
			t.Fatal("missing shot/copy")
		}
	}
}
func TestDropKeepsImageReceipt(t *testing.T) {
	isolateFiles(t)
	s, c := peers(t)
	ss, cs := pair(t, s, c)
	s.commands <- Command{Op: "send", Kind: "png", Data: samplePNG(t), Session: ss, ImageID: 42}
	image := nextImageEvent(t, c.events, "clip")
	s.send(ss, "drop", []byte("[]"))
	fileEvent(t, s, "packing")
	fileEvent(t, s, "failed")
	c.commands <- Command{Op: "imageResult", Session: cs, ImageID: image.ImageID, OK: true}
	ev := nextImageEvent(t, s.events, "image")
	if ev.ImageID != 42 || ev.Status != "ready" {
		t.Fatal("drop cleared receipt")
	}
}

func TestDuplexPairIdentityAndReconnection(t *testing.T) {
	s, c := peers(t)
	establish := func() (Event, Event) {
		t.Helper()
		code := request(t, s, c)
		s.confirm(code)
		c.confirm(code)
		return s.status("connected"), c.status("connected")
	}
	handshake := func(sc, cc Event) {
		t.Helper()
		if !sc.Bridge || !cc.Bridge || len(sc.PairID) != 64 || sc.PairID != cc.PairID {
			t.Fatal("missing authenticated identity")
		}
		caps := []byte(`{"input":true,"receive":true,"duplex":true,"edge":"right","shot":false,"action":false,"monitor":false,"audio":false}`)
		c.bridge(cc.Session, "caps", caps)
		s.bridgeEvent(sc.Session, "caps", caps)
		allow := []byte(`{"input":true,"duplex":true}`)
		s.bridge(sc.Session, "allow", allow)
		c.bridgeEvent(cc.Session, "allow", allow)
		a, b := []byte(`{"id":7,"edge":"right","pos":0.25}`), []byte(`{"id":8,"edge":"left","pos":0.6}`)
		c.bridge(cc.Session, "enter", a)
		s.bridge(sc.Session, "renter", b)
		s.bridgeEvent(sc.Session, "enter", a)
		c.bridgeEvent(cc.Session, "renter", b)
	}
	sc, cc := establish()
	handshake(sc, cc)
	s.op("stop")
	s.status("paused")
	c.status("waiting")
	s.op("start")
	sc2, cc2 := s.status("connected"), c.status("connected")
	if sc2.PairID != sc.PairID || sc2.Session == sc.Session || cc2.Session == cc.Session {
		t.Fatal("wrong reconnect identity or stale lease")
	}
	s.bridge(sc.Session, "allow", []byte(`{"input":true,"duplex":true}`))
	c.idle(30 * time.Millisecond)
	handshake(sc2, cc2)
	s.op("forget")
	s.status("unpaired")
	c.status("waiting")
	c.op("forget")
	c.status("unpaired")
	sc3, cc3 := establish()
	if sc3.PairID == sc.PairID {
		t.Fatal("new pair inherited old preferences")
	}
	handshake(sc3, cc3)
}
