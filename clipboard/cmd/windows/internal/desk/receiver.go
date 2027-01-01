package desk

import (
	"encoding/json"
	"time"
)

// A receiver can be backed by a local, explicitly authorized input session,
// or by a fake adapter for cross-platform state and protocol tests.
type Destination interface {
	Move(dx, dy int) (pos float64, back bool, err error)
	Key(key int, down bool) error
	Scroll(x, y int) error
	Button(button int, down bool) error
	Close()
	Check() error
}

type Packet struct {
	ID         uint64   `json:"id"`
	Edge       Side     `json:"edge"`
	EdgeReturn bool     `json:"edgeReturn"`
	Pos        *float64 `json:"pos"`
	X          *int     `json:"x"`
	Y          *int     `json:"y"`
	Button     *int     `json:"button"`
	Key        *int     `json:"key"`
	Down       *bool    `json:"down"`
}

func ParsePacket(data []byte) (Packet, bool) {
	var p Packet
	ok := len(data) <= 1024 && json.Unmarshal(data, &p) == nil && p.ID != 0
	return p, ok
}

func (s Side) Opposite() Side {
	switch s {
	case Left:
		return Right
	case Right:
		return Left
	case Top:
		return Bottom
	case Bottom:
		return Top
	}
	return ""
}

type Receiver struct {
	id       uint64
	last     time.Time
	dst      Destination
	position float64
}

type Reply struct {
	Kind   string
	ID     uint64
	Pos    float64
	Revoke bool
	Cause  string
}

func (r *Receiver) Running() bool { return r.dst != nil }
func (r *Receiver) ValidEntry(p Packet, edge Side) bool {
	return !r.Running() && p.ID > r.id && edge.Valid() && p.Edge == edge.Opposite() && p.Pos != nil && *p.Pos >= 0 && *p.Pos <= 1
}

func (r *Receiver) Start(p Packet, dst Destination, now time.Time) Reply {
	r.id, r.last, r.dst, r.position = p.ID, now, dst, *p.Pos
	return Reply{Kind: "raccept", ID: r.id}
}

func (r *Receiver) Stop(revoke bool) Reply {
	if !r.Running() {
		return Reply{}
	}
	dst := r.dst
	r.dst = nil
	dst.Close()
	return Reply{Kind: "rreturn", ID: r.id, Pos: r.position, Revoke: revoke}
}

func (r *Receiver) stopFor(cause string) Reply {
	rep := r.Stop(true)
	rep.Cause = cause
	return rep
}

func (r *Receiver) Check(now time.Time) Reply {
	if !r.Running() {
		return Reply{}
	}
	if now.Sub(r.last) >= LeaseTimeout {
		return r.stopFor("heartbeat")
	}
	if err := r.dst.Check(); err != nil {
		return r.stopFor("desktop")
	}
	return Reply{}
}

func (r *Receiver) Apply(kind string, p Packet, now time.Time) Reply {
	if !r.Running() || p.ID != r.id {
		return Reply{}
	}
	if kind == "rleave" {
		return r.Stop(false)
	}
	if result := r.Check(now); result.Revoke {
		return result
	}
	var err error
	switch kind {
	case "rhold":
		r.last = now
		return Reply{Kind: "ralive", ID: r.id}
	case "rmove", "rscroll":
		if p.X == nil || p.Y == nil || *p.X < -8192 || *p.X > 8192 || *p.Y < -8192 || *p.Y > 8192 {
			return r.Stop(true)
		}
		if kind == "rmove" {
			var back bool
			var pos float64
			pos, back, err = r.dst.Move(*p.X, *p.Y)
			if err == nil && back {
				if pos >= 0 && pos <= 1 {
					r.position = pos
				}
				return r.Stop(false)
			}
		} else {
			err = r.dst.Scroll(*p.X, *p.Y)
		}
	case "rkey":
		if p.Key == nil || p.Down == nil || VirtualKey(uintptr(*p.Key), 0) == 0 {
			return r.Stop(true)
		}
		err = r.dst.Key(*p.Key, *p.Down)
	case "rbutton":
		if p.Button == nil || p.Down == nil || *p.Button < 0 || *p.Button > 4 {
			return r.Stop(true)
		}
		err = r.dst.Button(*p.Button, *p.Down)
	default:
		return r.Stop(true)
	}
	if err != nil {
		return r.stopFor("destination")
	}
	return Reply{}
}
