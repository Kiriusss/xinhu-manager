// Package link joins a single pair of clipboard endpoints. It never accesses
// the system clipboard; each host owns UI, filtering and credential storage.
package link

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	"xinhu/clipboard/filebatch"
)

const Port = 47352

type Clip struct {
	Kind string `json:"kind"`
	Data []byte `json:"data"`
}

type Event struct {
	PairID        string `json:"pairID,omitempty"`
	FastMotion    bool   `json:"fastMotion,omitempty"`
	Bridge        bool   `json:"bridge,omitempty"`
	HistoryID     uint64 `json:"historyID,omitempty"`
	ImageID       uint64 `json:"imageID,omitempty"`
	ImageReceipts bool   `json:"imageReceipts,omitempty"`
	Event         string `json:"event"`
	Status        string `json:"status,omitempty"`
	Code          string `json:"code,omitempty"`
	Address       string `json:"address,omitempty"`
	Message       string `json:"message,omitempty"`
	Kind          string `json:"kind,omitempty"`
	Data          []byte `json:"data,omitempty"`
	Session       string `json:"session,omitempty"`
}

type Command struct {
	HistoryID    uint64 `json:"historyID,omitempty"`
	ImageID      uint64 `json:"imageID,omitempty"`
	OK           bool   `json:"ok,omitempty"`
	DisableFiles bool   `json:"disableFiles,omitempty"`
	Op           string `json:"op"`
	Code         string `json:"code,omitempty"`
	Address      string `json:"address,omitempty"`
	Kind         string `json:"kind,omitempty"`
	Data         []byte `json:"data,omitempty"`
	Session      string `json:"session,omitempty"`
}

type credential struct {
	Seed      []byte   `json:"seed"`
	Peer      []byte   `json:"peer"`
	Addresses []string `json:"addresses,omitempty"`
}

type node struct {
	server                   bool
	load                     func() ([]byte, error)
	save                     func([]byte) error
	port                     int
	local                    func() []string
	watch                    func(context.Context, string, string) <-chan routeSample
	loopback                 bool // only enabled by isolated tests
	pairTimeout, retry, ping time.Duration
}

func newNode(server bool, load func() ([]byte, error), save func([]byte) error) *node {
	return &node{server: server, load: load, save: save, port: Port, local: localAddresses,
		pairTimeout: 3 * time.Minute, retry: 3 * time.Second, ping: 10 * time.Second}
}

// RunClient is idle until start/pair. Commands are serialized; emit must not
// block waiting for another command. A nil save payload means forget.
func RunClient(ctx context.Context, commands <-chan Command, emit func(Event), load func() ([]byte, error), save func([]byte) error) {
	newNode(false, load, save).run(ctx, commands, emit)
}

func RunServer(ctx context.Context, commands <-chan Command, emit func(Event), load func() ([]byte, error), save func([]byte) error) {
	n := newNode(true, load, save)
	n.watch = watchRoute
	n.run(ctx, commands, emit)
}

func state(status, message string) Event {
	return Event{Event: "state", Status: status, Message: message}
}

type activation struct {
	preference wiredPreference
	activity   routeActivity
	*node
	ctx             context.Context
	cancel          context.CancelFunc
	done            chan struct{}
	events          chan Event
	confirm         chan string
	outgoing        chan Command
	screenshots     chan Command
	imageResults    chan Command
	interactive     chan Command
	cancelFiles     chan string
	overload        chan string
	fileModeChanged chan struct{}
	disableFiles    atomic.Bool
	cred            credential
	cert            tls.Certificate
	until           time.Time // nonzero only during first pairing
}

type inputBacklog struct {
	dst      chan<- Command
	cmd      Command
	deadline <-chan time.Time
}

func (n *node) run(ctx context.Context, commands <-chan Command, emit func(Event)) {
	var active *activation
	var events <-chan Event
	var current Event
	var history clipHistory
	var backlog inputBacklog
	stop := func() {
		if active != nil {
			active.cancel()
			<-active.done // close sockets and finish any in-progress config write
			active = nil
			events = nil
		}
		current = Event{}
		backlog = inputBacklog{}
		history.reset()
	}
	defer stop()
	for {
		input := commands
		if backlog.dst != nil {
			input = nil
		}
		select {
		case backlog.dst <- backlog.cmd:
			backlog = inputBacklog{}
		case <-backlog.deadline:
			// A stalled writer must not allow a later click to overtake a
			// lost move. Reject this session until the transport reconnects.
			current.Bridge = false
			select {
			case active.overload <- backlog.cmd.Session:
			default:
			}
			backlog = inputBacklog{}
		case <-ctx.Done():
			return
		case c, ok := <-input:
			if !ok || ctx.Err() != nil {
				return
			}
			switch c.Op {
			case "start", "pair":
				stop()
				child, cancel := context.WithCancel(ctx)
				active = &activation{node: n, ctx: child, cancel: cancel, done: make(chan struct{}), events: make(chan Event),
					confirm: make(chan string, 1), outgoing: make(chan Command, 1), imageResults: make(chan Command, 8)}
				active.interactive = make(chan Command, 128)
				active.screenshots = make(chan Command, 1)
				active.cancelFiles = make(chan string, 1)
				active.overload = make(chan string, 1)
				active.disableFiles.Store(c.DisableFiles)
				active.fileModeChanged = make(chan struct{}, 1)
				events = active.events
				go active.run(c)
			case "stop":
				stop()
				emit(state("paused", "同步已暂停"))
			case "forget":
				stop()
				if n.save(nil) != nil {
					emit(state("error", "无法删除配对，请检查配置文件权限"))
				} else {
					emit(state("unpaired", "配对已解除"))
				}
			case "confirm":
				if current.Status == "confirm" && c.Code == current.Code {
					select {
					case active.confirm <- c.Code:
					default:
					}
				}
			case "options":
				if active != nil && active.disableFiles.Swap(c.DisableFiles) != c.DisableFiles {
					select {
					case active.fileModeChanged <- struct{}{}:
					default:
					}
				}
			case "history":
				if current.Status == "connected" && current.Session == c.Session {
					history.command(c, emit)
				}
			case "cancelFiles":
				if current.Status == "connected" && current.Session == c.Session {
					select {
					case active.cancelFiles <- c.Session:
					default:
					}
				}
			case "bridge":
				if current.Status != "connected" || !current.Bridge || current.Session != c.Session {
					continue
				}
				if c.Kind == "screenshot" && !n.server && validClip("png", c.Data) {
					select {
					case active.screenshots <- c:
					default:
						select {
						case active.interactive <- Command{Op: "bridge", Session: c.Session, Kind: "response", Data: []byte("shot:传输繁忙，请重试截图")}:
						default:
						}
					}
				} else if validBridge(n.server, c.Kind, c.Data) {
					select {
					case active.interactive <- c:
					default:
						// Pause command intake but keep draining peer events.
						// Raw movement accumulates on the UI instead of
						// disappearing before the sender can count it.
						if c.Kind != "pcm" && c.Kind != "stats" {
							backlog = inputBacklog{active.interactive, c, time.After(120 * time.Millisecond)}
						}
					}
				}
			case "imageResult":
				// A write result must never replace the local user's pending copy.
				if current.Status == "connected" && c.Session == current.Session && c.ImageID != 0 {
					select {
					case active.imageResults <- c:
					default:
					}
				}
			case "send":
				if current.Status == "connected" && c.Session == current.Session && (validClip(c.Kind, c.Data) || ((c.Kind == "files" || c.Kind == "drop") && len(c.Data) <= 1<<20)) {
					// A drag is an explicit transfer, not a change of clipboard.
					// It must never displace an unsent image or its receipt.
					if c.Kind == "drop" {
						select {
						case active.outgoing <- c:
						default:
							emit(Event{Event: "transfer", Kind: "send", Session: c.Session, Status: "failed", Message: "剪贴板正在发送，请稍后再拖入文件。"})
						}
						continue
					}
					history.save(c.Session, c.Kind, c.Data, emit)
					// At most the latest pending copy is relevant. Never queue offline.
					select {
					case previous := <-active.outgoing:
						if previous.Kind == "drop" && previous.Session == c.Session {
							emit(Event{Event: "transfer", Kind: "send", Session: c.Session, Status: "cancelled", Message: "已切换到新复制的内容"})
						}
					default:
					}
					active.outgoing <- c
				}
			}
		case ev := <-events:
			if ev.Event == "state" {
				if ev.Session != current.Session || ev.Status != "connected" {
					history.reset()
					backlog = inputBacklog{}
				}
				current = ev
			} else if ev.Event == "clip" && ev.Session == current.Session {
				history.save(ev.Session, ev.Kind, ev.Data, emit)
			}
			emit(ev)
		}
	}
}

func (a *activation) notify(ev Event) {
	select {
	case a.events <- ev:
	case <-a.ctx.Done():
	}
}

func (a *activation) run(c Command) {
	defer close(a.done)
	data, err := a.load()
	if err != nil {
		a.notify(state("error", "无法读取配对信息，请检查配置权限"))
		return
	}
	if len(data) > 0 {
		if json.Unmarshal(data, &a.cred) != nil || len(a.cred.Seed) != ed25519.SeedSize || len(a.cred.Peer) != ed25519.PublicKeySize || (!a.server && !a.validAddresses(a.cred.Addresses)) {
			a.notify(state("error", "配对信息损坏，请解除配对后重新连接"))
			return
		}
		if c.Op == "pair" {
			a.notify(state("error", "已绑定一台设备，请先解除原有配对"))
			return
		}
	} else if c.Op == "start" {
		a.notify(state("unpaired", "尚未配对"))
		return
	} else {
		if !a.server {
			if !a.allowed(c.Address) {
				a.notify(state("error", "请输入 Mac 的局域网或 Tailscale IPv4 地址"))
				return
			}
			a.cred.Addresses = []string{c.Address}
		}
		a.cred.Seed = make([]byte, ed25519.SeedSize)
		rand.Read(a.cred.Seed)
		a.until = time.Now().Add(a.pairTimeout)
	}
	if !a.loopback && !a.disableFiles.Load() {
		filebatch.Cleanup()
	}
	a.cert, err = certificate(a.cred.Seed)
	if err != nil {
		a.notify(state("error", "无法初始化本机身份"))
		return
	}

	for a.ctx.Err() == nil {
		ctx := a.ctx
		cancel := func() {}
		if a.pairing() {
			ctx, cancel = context.WithDeadline(ctx, a.until)
		}
		var conn *tls.Conn
		if a.server {
			conn, err = a.accept(ctx)
		} else {
			conn, err = a.dial(ctx)
		}
		cancel()
		if err == nil {
			err = a.exchange(conn)
			conn.NetConn().Close()
		}
		if a.ctx.Err() != nil {
			return
		}
		if errors.Is(err, errStore) {
			a.notify(state("error", "无法保存配对信息，请检查本机权限并重新配对"))
			return
		}
		if a.pairing() {
			msg := "配对中断，请检查 IP、网络和两端配对状态后重试"
			if !time.Now().Before(a.until) {
				msg = "配对已过期，请重新开始"
			}
			if errors.Is(err, errBind) {
				msg = "无法监听，请检查局域网、Tailscale 和端口 47352"
			}
			a.notify(state("error", msg))
			return
		}
		if !a.server || errors.Is(err, errBind) {
			msg := "正在等待 Mac，连接恢复后自动同步"
			if a.server {
				msg = "暂时无法监听，将自动重试"
			}
			a.notify(state("waiting", msg))
			select {
			case <-a.ctx.Done():
				return
			case <-time.After(a.retry):
			}
		}
	}
}

func (a *activation) pairing() bool { return !a.until.IsZero() }

var errStore = errors.New("credential write failed")

func (a *activation) persist() error {
	data, err := json.Marshal(a.cred)
	if err != nil || a.save(data) != nil {
		return errStore
	}
	return nil
}

func (a *activation) allowed(s string) bool {
	ip, err := netip.ParseAddr(s)
	return err == nil && ip.Is4() && (ip.IsPrivate() || tailscale.Contains(ip) || (a.loopback && ip.IsLoopback()))
}

func (a *activation) validAddresses(ss []string) bool {
	if len(ss) < 1 || len(ss) > maxAddresses {
		return false
	}
	for _, s := range ss {
		if !a.allowed(s) {
			return false
		}
	}
	return true
}

func peer(conn net.Conn) string {
	return conn.RemoteAddr().(*net.TCPAddr).IP.String()
}
