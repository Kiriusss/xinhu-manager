package relay

import "sync/atomic"

// PasteState is the only information shared with the input window. A pending
// gesture never contains clipboard data, nor is a user keystroke replayed
// after the gesture ends.
type PasteState int

const (
	Ready PasteState = iota
	Wait
	Failed
)

type pasteGate struct{ snapshot atomic.Uint64 }

func (p *pasteGate) set(seq uint32, state PasteState) {
	p.snapshot.Store(uint64(seq)<<32 | uint64(state))
}

func (b *Board) Paste(seq uint32) PasteState {
	value := b.paste.snapshot.Load()
	if seq == 0 || b.ctx.Err() != nil {
		return Failed
	}
	if uint32(value>>32) != seq {
		return Wait
	}
	return PasteState(uint32(value))
}

// An image acknowledgement has the local Windows sequence recorded when the
// image was read. Delayed acknowledgements cannot unlock a subsequent paste.
func (b *Board) ImageResult(id uint64, ok bool) bool {
	if id == 0 || id > 0xffffffff || b.ctx.Err() != nil || b.sequence() != uint32(id) {
		return false
	}
	state := Failed
	if ok {
		state = Ready
	}
	return b.paste.snapshot.CompareAndSwap(id<<32|uint64(Wait), id<<32|uint64(state))
}
