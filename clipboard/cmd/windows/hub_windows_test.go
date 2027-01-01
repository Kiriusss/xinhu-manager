package main

import (
	"context"
	"encoding/json"
	"testing"
	"unsafe"
	"xinhu/clipboard/cmd/windows/internal/desk"
	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/link"
)

func TestHubABI(t *testing.T) {
	if unsafe.Sizeof(monitorInfo{}) != 104 || unsafe.Sizeof(rawDevice{}) != 16 ||
		unsafe.Sizeof(rawHeader{}) != 24 || padOff != 0 {
		t.Fatal("unexpected desktop ABI")
	}
}

func TestNoConsentAfterPreferencesReload(t *testing.T) {
	p := preferences{Text: true, Images: true, Edge: "top", Display: "test"}
	b, err := json.Marshal(p)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err = json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"allow", "input", "receive", "shot", "action", "audio", "monitor", "history"} {
		if _, ok := m[name]; ok {
			t.Fatal("persisted permission", name)
		}
	}
}

func TestRestrictedBridge(t *testing.T) {
	a := &app{state: link.Event{Event: "state", Session: "id", Status: "connected", Bridge: true},
		board: &relay.Board{}, root: context.Background(), commands: make(chan link.Command, 4)}
	a.hub.sessionsOK = true
	a.hub.workers = make(map[string]*mediaJob)
	if !a.sharingAllowed() || a.canControl() || a.hub.caps.Any() {
		t.Fatal("nonempty permission state")
	}
	for _, kind := range []string{"monitor", "audio", "shot", "action"} {
		a.startMedia(kind, "lock")
		if len(a.hub.workers) != 0 {
			t.Fatal("started unapproved service")
		}
	}
	if !a.advertise() {
		t.Fatal("initial permissions not sent")
	}
	c := <-a.commands
	var caps desk.Caps
	if json.Unmarshal(c.Data, &caps) != nil || caps.Any() || c.Kind != "caps" || c.Op != "bridge" || c.Session != "id" {
		t.Fatal("wrong permission advertisement")
	}
	for _, disable := range []func(*app){
		func(b *app) { b.state.Bridge = false },
		func(b *app) { b.hub.sessionsOK = false },
		func(b *app) { b.locked = true },
		func(b *app) { b.suspended = true },
		func(b *app) { b.forgetting = true },
		func(b *app) { b.board = nil },
		func(b *app) { b.prefs.Paused = true },
		func(b *app) { b.state.Session = "" },
	} {
		b := *a
		disable(&b)
		if b.sharingAllowed() || b.bridge("response", []byte("test")) {
			t.Fatal("unauthorized channel")
		}
	}
	a.handle(link.Event{Event: "bridge", Kind: "allow", Session: "stale", Data: []byte(`{"input":true}`)})
	a.handle(link.Event{Event: "history", Status: "on", Session: "stale", Data: []byte("[]")})
	if a.hub.allowed || a.hub.historyOn || len(a.commands) != 0 {
		t.Fatal("stale grants")
	}
	ctx, cancel := context.WithCancel(context.Background())
	a.hub.workers["monitor"] = &mediaJob{"monitor", cancel}
	a.stopMedia("monitor")
	if ctx.Err() == nil || a.hub.workers["monitor"] != nil {
		t.Fatal("consent revocation did not stop worker")
	}
}

func TestEdgeSwitchAdvertisement(t *testing.T) {
	a := motionFixture()
	a.hub.phase = padOff
	a.hub.caps.SetDuplex(true)
	for _, edge := range []bool{false, true, false} {
		a.prefs.EdgeSwitch = edge
		a.advertiseDuplex()
		if len(a.commands) != 1 {
			t.Fatal("missing gesture update")
		}
		c := <-a.commands
		var caps map[string]any
		if c.Kind != "caps" || json.Unmarshal(c.Data, &caps) != nil || caps["edgeSwitch"] != edge || caps["escapeKey"] != true {
			t.Fatal("wrong manual-switch capability", string(c.Data))
		}
	}
}

func TestRememberDuplexOnlyForOriginalPair(t *testing.T) {
	const identity = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	a := &app{files: store(t.TempDir()), prefs: preferences{Text: true, Images: true, Edge: "left", DuplexPair: identity}, board: &relay.Board{},
		state: link.Event{Status: "connected", Session: "old", Bridge: true, PairID: identity}, commands: make(chan link.Command, 8)}
	h := &a.hub
	h.pad, h.sessionsOK = 1, true
	h.layout = []desk.Bounds{{Left: 0, Top: 0, Right: 1920, Bottom: 1080}}
	if !a.persist(a.prefs) {
		t.Fatal("save")
	}
	prefs, err := a.files.readPrefs()
	if err != nil || prefs.DuplexPair != identity {
		t.Fatal("lost preference")
	}
	a.restoreDuplex()
	if !h.caps.Input || !h.caps.Receive || !h.caps.Duplex || a.canControl() {
		t.Fatal("missing initial handshake")
	}
	a.acceptDuplex([]byte(`{"input":true}`))
	if !h.legacy || a.canControl() || len(a.commands) != 0 {
		t.Fatal("accepted legacy peer or created feedback loop")
	}
	p, _ := desk.ParsePacket([]byte(`{"id":1,"edge":"right","pos":0.5}`))
	h.allowed = true // Stand in for an accepted hello. No OS hotkey registration.
	if !a.canControl() || !a.mayReceive(p) {
		t.Fatal("directions not enabled together")
	}
	for _, phase := range []int{padOffer, padPending, padLive} {
		h.phase = phase
		if a.mayReceive(p) {
			t.Fatal("simultaneous activation")
		}
	}
	h.phase = padOff
	h.caps.Monitor, h.caps.Shot = true, true
	a.locked = true
	a.resetHub()
	if h.caps.Any() || h.allowed || a.mayReceive(p) || a.canControl() || a.prefs.DuplexPair != identity {
		t.Fatal("bad lock behavior")
	}
	a.locked = false
	a.state.Session = "next"
	a.restoreDuplex()
	if !h.caps.Receive || !h.caps.Input || h.caps.Monitor || h.caps.Shot || a.mayReceive(p) || a.canControl() {
		t.Fatal("restored live grants")
	}
	a.acceptDuplex([]byte(`{"input":false,"duplex":true}`))
	if h.allowed || h.legacy || len(a.commands) != 0 || a.prefs.DuplexPair != identity {
		t.Fatal("peer suspend erased consent")
	}
	a.state.PairID = "1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	if !a.validateDuplexPair() {
		t.Fatal("identity replacement")
	}
	a.restoreDuplex()
	prefs, err = a.files.readPrefs()
	if err != nil || prefs.DuplexPair != "" || h.caps.Input || h.caps.Receive {
		t.Fatal("old permission inherited by a different pairing")
	}
}

func TestIgnoreOnlyIdleMouseReports(t *testing.T) {
	if !idleMouseReport(0, 0, 0, 0) || idleMouseReport(0, 0, 1, 0) || idleMouseReport(0, 0, 0, -1) ||
		idleMouseReport(0, 1, 0, 0) || idleMouseReport(0, 0x400, 0, 0) || idleMouseReport(1, 0, 0, 0) {
		t.Fatal("incorrect physical takeover")
	}
}
