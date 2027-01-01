package link

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"strconv"
	"time"
)

// Both lanes carry the same cumulative displacement in pointer units. A
// newer sample replaces an entire missing prefix. A fence advances only on
// the ordered stream, after the last offset before each discrete input.
type offset struct {
	visit      uint64
	seq, fence uint32
	x, y       int64
}

func (m offset) bytes() (b [32]byte) {
	binary.BigEndian.PutUint64(b[:], m.visit)
	binary.BigEndian.PutUint32(b[8:], m.seq)
	binary.BigEndian.PutUint32(b[12:], m.fence)
	binary.BigEndian.PutUint64(b[16:], uint64(m.x))
	binary.BigEndian.PutUint64(b[24:], uint64(m.y))
	return
}
func readOffset(b []byte) offset {
	return offset{binary.BigEndian.Uint64(b), binary.BigEndian.Uint32(b[8:]), binary.BigEndian.Uint32(b[12:]), int64(binary.BigEndian.Uint64(b[16:])), int64(binary.BigEndian.Uint64(b[24:]))}
}

func motionVisit(b []byte) uint64 {
	var p struct {
		ID     uint64
		Motion bool
	}
	if json.Unmarshal(b, &p) != nil || !p.Motion || p.ID > 1<<63-1 {
		return 0
	}
	return p.ID
}

func motionFence(kind string, data []byte) bool {
	switch kind {
	case "button", "key", "scroll":
		return true
	case "hold":
		// A pause/resume acknowledgement closes the old input interval.
		// Commit its cumulative offset before the UI changes state. Plain
		// heartbeats must not interrupt a continuous stream of motion.
		var p struct{ Gate uint64 }
		return json.Unmarshal(data, &p) == nil && p.Gate > 0
	}
	return false
}

func (m *offset) advance(b []byte) bool {
	var p struct {
		ID   uint64
		X, Y int32
	}
	if json.Unmarshal(b, &p) != nil || p.ID != m.visit || p.X < -2048 || p.X > 2048 || p.Y < -2048 || p.Y > 2048 || m.seq == ^uint32(0) {
		return false
	}
	m.seq++
	m.x += int64(p.X)
	m.y += int64(p.Y)
	return true
}

// Neither a stale datagram nor a delayed reliable checkpoint can rewind
// the pointer. Future-fence datagrams wait implicitly for the next snapshot;
// a TCP checkpoint is mandatory even when the mouse stops immediately.
func (m *offset) apply(next offset) (int64, int64, bool) {
	if next.visit == 0 || next.visit != m.visit || next.fence != m.fence || next.seq <= m.seq || next.seq-m.seq > 2048 {
		return 0, 0, false
	}
	// A 32-bit sequence of bounded increments cannot exceed these totals.
	limit := int64(next.seq) * 2048
	if next.x < -limit || next.x > limit || next.y < -limit || next.y > limit {
		return 0, 0, false
	}
	x, y := next.x-m.x, next.y-m.y
	maxStep := int64(next.seq-m.seq) * 2048
	if x < -maxStep || x > maxStep || y < -maxStep || y > maxStep {
		return 0, 0, false
	}
	*m = next
	return x, y, true
}

// MoveJSON creates an owned, backward-compatible IPC payload without a map.
func MoveJSON(id uint64, x, y int64) []byte {
	b := make([]byte, 0, 64)
	b = append(b, `{"id":`...)
	b = strconv.AppendUint(b, id, 10)
	b = append(b, `,"x":`...)
	b = strconv.AppendInt(b, x, 10)
	b = append(b, `,"y":`...)
	b = strconv.AppendInt(b, y, 10)
	return append(b, '}')
}

const (
	probePeriod      = 120 * time.Millisecond
	pathTimeout      = 350 * time.Millisecond
	checkpointPeriod = 16 * time.Millisecond
	lastMotionDelay  = 6 * time.Millisecond
)

// Keep the last non-zero sign on each axis. Even if the net offset
// cancels, a screen edge can clip the first leg of a turn.
type direction struct{ x, y int64 }

func (d *direction) turned(x, y int64) bool {
	turn := d.x*x < 0 || d.y*y < 0
	if turn {
		*d = direction{}
	}
	if x != 0 {
		d.x = x
	}
	if y != 0 {
		d.y = y
	}
	return turn
}

type motionTx struct {
	dir direction
	offset
	reliable, acknowledged        uint32
	lastCheck, lastProbe, lastAck time.Time
}

func (s *motionTx) ack(b []byte, now time.Time) {
	id, seq := binary.BigEndian.Uint64(b), binary.BigEndian.Uint32(b[8:])
	if id == s.visit && seq > s.acknowledged && seq <= s.seq {
		s.acknowledged = seq
		s.lastAck = now
	}
}

func (s *motionTx) pending() bool { return s.seq != s.reliable }
func (s *motionTx) checkpoint(now time.Time) [32]byte {
	s.reliable, s.lastCheck = s.seq, now
	return s.bytes()
}

// Without evidence of working UDP, every move remains reliable. Continue
// occasional probes only during actual movement. No networking while idle.
func (s *motionTx) needsCheckpoint(now time.Time, lane *motionLane) bool {
	if lane == nil {
		return true
	}
	healthy := !s.lastAck.IsZero() && now.Sub(s.lastAck) < pathTimeout
	if healthy || now.Sub(s.lastProbe) >= probePeriod {
		s.lastProbe = now
		if !lane.send(s.bytes()) {
			s.lastAck = time.Time{}
			return true
		}
	}
	return !healthy || now.Sub(s.lastCheck) >= checkpointPeriod
}

// One receiver owns both sequence and fence state. Only the reliable stream
// can create a visit, change its input state, or refresh its watchdog.
func (a *activation) receiveBridge(ctx context.Context, side *tls.Conn, lane *motionLane, id string, fast bool, receipts chan []byte) {
	frames := make(chan bridgeFrame, 8)
	go readBridge(ctx, side, frames)
	var samples chan [32]byte
	if a.server && lane != nil {
		samples = make(chan [32]byte, 1)
		go func() {
			for {
				b, err := lane.read()
				if err != nil {
					return
				}
				// Latest-only mailbox. The reliable stream supplies every
				// missing boundary even if a future sample overtakes it.
				select {
				case <-samples:
				default:
				}
				samples <- b
			}
		}()
	}
	var rx offset
	var lastAck time.Time
	var lastAckSeq uint32
	var announced bool
	emit := func(kind string, data []byte) bool {
		if a.server && a.watch != nil {
			a.activity.touch(kind)
		}
		select {
		case a.events <- Event{Event: "bridge", Kind: kind, Data: data, Session: id}:
			return true
		case <-ctx.Done():
			return false
		}
	}
	for {
		var m offset
		select {
		case <-ctx.Done():
			return
		case b := <-samples:
			m = readOffset(b[:])
			if m.visit == 0 || m.visit != rx.visit || m.fence != rx.fence || m.seq <= lastAckSeq {
				continue
			}
			if time.Since(lastAck) >= 80*time.Millisecond {
				select {
				case receipts <- b[:12]:
					lastAck = time.Now()
					lastAckSeq = m.seq
				default:
				}
			}
			if !announced {
				announced = true
				if !emit("motionReady", []byte("{}")) {
					return
				}
			}
		case f, ok := <-frames:
			if !ok {
				return
			}
			switch {
			case fast && a.server && f.kind == motionState && len(f.data) == 32:
				m = readOffset(f.data)
			case fast && a.server && f.kind == motionTurn && len(f.data) == 32:
				m = readOffset(f.data)
				if m.visit != rx.visit || m.fence != rx.fence || m.seq < rx.seq || m.visit == 0 {
					return
				}
				// A duplicate of the last datagram still closes its fence.
				if m.seq == rx.seq {
					if m != rx {
						return
					}
					rx.fence++
					continue
				}
				// Apply the turn through the same bounds and sequence checks.
				if !rx.deliver(m, emit) {
					return
				}
				rx.fence++
				continue
			case fast && !a.server && f.kind == motionReceipt && len(f.data) == 12:
				select {
				case receipts <- f.data:
				default:
				}
				continue
			default:
				if !validBridge(!a.server, f.kind, f.data) {
					return
				}
				if fast && a.server {
					switch {
					case f.kind == "enter":
						rx = offset{visit: motionVisit(f.data)}
						lastAck, lastAckSeq = time.Time{}, 0
					case f.kind == "leave":
						rx = offset{}
					case rx.visit != 0 && motionFence(f.kind, f.data):
						rx.fence++
					}
				}
				if !emit(f.kind, f.data) {
					return
				}
				continue
			}
		}
		if m.seq > rx.seq && m.visit == rx.visit && m.fence == rx.fence {
			if !rx.deliver(m, emit) {
				return
			}
		}
	}
}

func (rx *offset) deliver(m offset, emit func(string, []byte) bool) bool {
	x, y, ok := rx.apply(m)
	if !ok {
		return false
	}
	for x != 0 || y != 0 {
		dx, dy := max(-65535, min(65535, x)), max(-65535, min(65535, y))
		if !emit("move", MoveJSON(rx.visit, dx, dy)) {
			return false
		}
		x -= dx
		y -= dy
	}
	return true
}
