package desk

import "time"

// MediaKey represents one local Scroll Lock binding. It never participates
// in the cross-device input stream. The owner runs it on the Windows UI thread.
const (
	MediaGap   = 280 * time.Millisecond
	mediaPress = 420 * time.Millisecond
	MediaIdle  = 30 * time.Second
)

type MediaTap struct {
	Window uintptr
	Count  int
}

type MediaKey struct {
	held, rolled            bool
	pressed, released, last time.Time
	seq                     MediaTap
	partial                 int
}

func (k *MediaKey) Held() bool { return k.held }

// Wait is zero when no timer is needed. Also guard against a lost key-up.
func (k *MediaKey) Wait(now time.Time) time.Duration {
	if k.held {
		return max(0, MediaIdle-now.Sub(k.last))
	}
	if k.seq.Count == 0 || k.seq.Count >= 3 {
		return 0
	}
	return max(0, MediaGap-now.Sub(k.released))
}

func (k *MediaKey) Due(now time.Time) MediaTap {
	if k.Wait(now) > 0 {
		return MediaTap{}
	}
	if k.held {
		*k = MediaKey{}
		return MediaTap{}
	}
	t := k.seq
	k.seq = MediaTap{}
	return t
}

func (k *MediaKey) Key(now time.Time, window uintptr, down bool) MediaTap {
	if down {
		if k.held {
			k.last = now // typematic repeat
			return MediaTap{}
		}
		prev := k.Due(now)
		if k.seq.Window != window {
			k.seq = MediaTap{Window: window}
		}
		k.held, k.rolled, k.partial = true, false, 0
		k.pressed, k.last = now, now
		return prev
	}
	if !k.held {
		return MediaTap{}
	}
	k.held, k.partial = false, 0
	if k.rolled || window == 0 || window != k.seq.Window || now.Sub(k.pressed) > mediaPress {
		k.seq = MediaTap{}
		return MediaTap{}
	}
	k.released = now
	k.seq.Count++
	return k.Due(now)
}

// Even a fraction of a wheel detent cancels pending taps. Never carry its
// remainder into the next press. No scrolling is consumed outside a hold.
func (k *MediaKey) Wheel(now time.Time, delta int) (steps int, consume bool) {
	if !k.held {
		return 0, false
	}
	if now.Sub(k.last) >= MediaIdle {
		*k = MediaKey{}
		return 0, false
	}
	k.rolled, k.last, k.seq = true, now, MediaTap{}
	k.partial += delta
	steps = k.partial / 120
	k.partial %= 120
	return steps, true
}
