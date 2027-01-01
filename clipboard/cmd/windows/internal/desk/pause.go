package desk

import "time"

// SecurePause belongs to a single accepted visit. An odd gate blocks all
// input. Its successor can request a restart, but cannot itself release it.
type SecurePause struct {
	gate       uint64
	resuming   bool
	quietSince time.Time
}

func (p *SecurePause) Paused() bool   { return p.gate&1 != 0 }
func (p *SecurePause) Resuming() bool { return p.resuming }
func (p *SecurePause) Activity()      { p.quietSince = time.Time{} }

// Observe returns true only for a fresh pause requiring a flush and ACK.
// A newer pause supersedes a pending release. Duplicate heartbeats never
// reset the quiet interval or open a gate we did not observe closing.
func (p *SecurePause) Observe(gate uint64) bool {
	if gate <= p.gate {
		return false
	}
	if gate&1 != 0 {
		*p = SecurePause{gate: gate}
		return true
	}
	if p.Paused() && gate == p.gate+1 {
		p.resuming = true
	}
	return false
}

// Return false only on queue failure. The barrier must be queued before
// fresh input can be admitted, even when the foreground is already idle.
func (p *SecurePause) TryResume(now time.Time, idle bool, enqueue func(uint64) bool) bool {
	if !p.resuming || !idle {
		p.Activity()
		return true
	}
	if p.quietSince.IsZero() {
		p.quietSince = now
	}
	if now.Sub(p.quietSince) < 160*time.Millisecond {
		return true
	}
	if !enqueue(p.gate + 1) {
		return false
	}
	*p = SecurePause{gate: p.gate + 1}
	return true
}
