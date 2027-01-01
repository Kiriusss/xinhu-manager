package link

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"strconv"
	"time"
	"unicode/utf8"
)

// The interactive connection has no file, shell or path operations. It is
// scoped to the authenticated clipboard session, never an independent login.
// Windows always dials back to the same Mac, using a port announced over TLS.
func (a *activation) localBridge(c *tls.Conn) bool {
	ip, err := netip.ParseAddr(peer(c))
	if err != nil {
		return false
	}
	if a.loopback && ip.IsLoopback() {
		return true
	}
	if !ip.IsPrivate() {
		return false
	}
	local := c.LocalAddr().(*net.TCPAddr).IP.String()
	for _, p := range interfaces() {
		if p.Addr().String() == local && p.Contains(ip) {
			return true
		}
	}
	return false
}

func (a *activation) openBridge(c *tls.Conn) (*tls.Conn, error) {
	// A binding from the primary TLS session is checked inside the second
	// pinned TLS channel. Reconnecting invalidates any outstanding invitation.
	cs := c.ConnectionState()
	token, err := cs.ExportKeyingMaterial("EXPORTER-Xinhu-Bridge-v1", nil, 32)
	if err != nil {
		return nil, err
	}
	now := time.Now()
	deadline := now.Add(2400 * time.Millisecond)
	c.SetDeadline(now.Add(4 * time.Second))
	defer c.SetDeadline(time.Time{})
	var port [2]byte
	var l *net.TCPListener
	if a.server {
		if a.localBridge(c) {
			addr := c.LocalAddr().(*net.TCPAddr)
			l, _ = net.ListenTCP("tcp4", &net.TCPAddr{IP: addr.IP})
			if l != nil {
				defer l.Close()
				l.SetDeadline(deadline)
				binary.BigEndian.PutUint16(port[:], uint16(l.Addr().(*net.TCPAddr).Port))
			}
		}
		if _, err = c.Write(port[:]); err != nil {
			return nil, err
		}
	} else if _, err = io.ReadFull(c, port[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint16(port[:])
	if n == 0 {
		return nil, nil
	}
	var raw net.Conn
	if a.server {
		stop := context.AfterFunc(a.ctx, func() { l.Close() })
		defer stop()
		for {
			candidate, e := l.AcceptTCP()
			if e != nil {
				break
			}
			if peer(candidate) == peer(c) {
				raw = candidate
				break
			}
			candidate.Close()
		}
	} else if a.localBridge(c) && n >= 1024 {
		d := net.Dialer{Deadline: deadline, LocalAddr: &net.TCPAddr{IP: c.LocalAddr().(*net.TCPAddr).IP}}
		raw, _ = d.DialContext(a.ctx, "tcp4", net.JoinHostPort(peer(c), strconv.Itoa(int(n))))
	}
	var side *tls.Conn
	if raw != nil {
		raw.SetDeadline(deadline)
		cfg := a.protocolConfig([]string{motionProtocol, "xinhu-input/1"})
		if a.server {
			side = tls.Server(raw, cfg)
		} else {
			side = tls.Client(raw, cfg)
		}
		err = side.HandshakeContext(a.ctx)
		if err == nil {
			// Both ends must hold this connection's exact session binding.
			_, err = side.Write(token)
			if err == nil {
				var b [32]byte
				if _, err = io.ReadFull(side, b[:]); err == nil && !bytes.Equal(b[:], token) {
					err = errPeer
				}
			}
		}
		if err != nil {
			raw.Close()
			side = nil
		} else {
			raw.SetDeadline(time.Time{})
		}
	}
	var status [1]byte
	if side != nil {
		status[0] = 1
	}
	if _, err = c.Write(status[:]); err == nil {
		_, err = io.ReadFull(c, status[:])
	}
	if err != nil || status[0] != 1 {
		if side != nil {
			side.NetConn().Close()
		}
		return nil, err
	}
	return side, nil
}

// Only bounded, direction-specific messages are legal on the low-latency
// channel. Screenshots use the existing bulk channel, never this queue.
func validBridge(fromMac bool, kind string, b []byte) bool {
	if len(b) == 0 {
		return false
	}
	if fromMac {
		switch kind {
		case "renter", "rmove", "rbutton", "rkey", "rscroll", "rhold", "rleave", "allow", "accept", "alive", "return", "subscribe":
		case "capture":
			return string(b) == "primary"
		case "action":
			switch string(b) {
			case "lock", "blender", "ue", "mmd", "inbox":
				return true
			}
			return false
		default:
			return false
		}
	} else {
		switch kind {
		case "rallow", "raccept", "ralive", "rreturn", "caps", "enter", "move", "button", "scroll", "key", "hold", "leave", "stats":
		case "pcm":
			return len(b) <= 16384 && len(b)%4 == 0
		case "response":
			return len(b) <= 512 && utf8.Valid(b)
		default:
			return false
		}
	}
	return len(b) <= 4096 && b[0] == '{' && json.Valid(b)
}

// Reserved frame types exist only inside an authenticated v2 side channel.
// Neither is an IPC command that can be supplied by the UI.
const (
	motionState   = "@xy"
	motionReceipt = "@ok"
	motionTurn    = "@turn"
)

type bridgeFrame struct {
	kind string
	data []byte
}

func readBridge(ctx context.Context, side *tls.Conn, frames chan<- bridgeFrame) {
	defer close(frames)
	for {
		var head [3]byte
		side.SetReadDeadline(time.Now().Add(6 * time.Second))
		if _, err := io.ReadFull(side, head[:]); err != nil {
			return
		}
		n, k := int(binary.BigEndian.Uint16(head[1:])), int(head[0])
		if k == 0 && n == 0 {
			continue
		}
		if k < 1 || k > 16 || n < 1 || n > 16384 {
			return
		}
		raw := make([]byte, n+k)
		if _, err := io.ReadFull(side, raw); err != nil {
			return
		}
		select {
		case frames <- bridgeFrame{string(raw[:k]), raw[k:]}:
		case <-ctx.Done():
			return
		}
	}
}

func writeBridge(side *tls.Conn, kind string, data []byte) bool {
	packet := make([]byte, 3, 3+len(kind)+len(data))
	packet[0] = byte(len(kind))
	binary.BigEndian.PutUint16(packet[1:], uint16(len(data)))
	packet = append(packet, kind...)
	packet = append(packet, data...)
	side.SetWriteDeadline(time.Now().Add(700 * time.Millisecond))
	_, err := side.Write(packet)
	return err == nil
}

func (a *activation) runBridge(ctx context.Context, cancel context.CancelFunc, side *tls.Conn, lane *motionLane, id string) {
	defer cancel()
	fast := side.ConnectionState().NegotiatedProtocol == motionProtocol
	// Receipts stay on the TLS stream. They confirm UDP delivery without
	// requiring Windows to accept inbound datagrams or waiting per packet.
	receipts := make(chan []byte, 1)
	go func() {
		defer cancel()
		a.receiveBridge(ctx, side, lane, id, fast, receipts)
	}()
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	tail := time.NewTimer(time.Hour)
	tail.Stop()
	defer tail.Stop()
	var tx motionTx
	flush := func() bool {
		if !tx.pending() {
			return true
		}
		tail.Stop()
		b := tx.checkpoint(time.Now())
		return writeBridge(side, motionState, b[:])
	}
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if !writeBridge(side, "", nil) {
				return
			}
		case b := <-receipts:
			if a.server {
				if !writeBridge(side, motionReceipt, b) {
					return
				}
			} else {
				tx.ack(b, time.Now())
			}
		case <-tail.C:
			if !flush() {
				return
			}
		case cmd := <-a.interactive:
			if cmd.Session != id {
				continue
			}
			if a.server && a.watch != nil {
				a.activity.touch(cmd.Kind)
			}
			if fast && !a.server {
				if cmd.Kind == "enter" {
					tx = motionTx{offset: offset{visit: motionVisit(cmd.Data)}}
				}
				if tx.visit != 0 {
					if cmd.Kind == "move" {
						before := tx.offset
						if !tx.advance(cmd.Data) {
							return
						}
						if tx.dir.turned(tx.x-before.x, tx.y-before.y) {
							b := before.bytes()
							if !writeBridge(side, motionTurn, b[:]) {
								return
							}
							tx.reliable, tx.lastCheck = before.seq, time.Now()
							tx.fence++
						}
						// Collapse a queued burst into the next cumulative snapshot.
						// A button/key boundary always forces an immediate flush.
						if len(a.interactive) > 0 && time.Since(tx.lastCheck) < checkpointPeriod {
							tail.Reset(lastMotionDelay)
							continue
						}
						if tx.needsCheckpoint(time.Now(), lane) {
							if !flush() {
								return
							}
						} else {
							tail.Reset(lastMotionDelay)
						}
						continue
					}
					if motionFence(cmd.Kind, cmd.Data) || cmd.Kind == "leave" {
						if !flush() {
							return
						}
						tx.fence++
						tx.dir = direction{}
						if cmd.Kind == "leave" {
							tx = motionTx{}
						}
					}
				}
			}
			if !writeBridge(side, cmd.Kind, cmd.Data) {
				return
			}
		}
	}
}
