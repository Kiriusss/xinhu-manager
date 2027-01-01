package desk

import (
	"testing"
	"time"
)

func TestMediaTapSequences(t *testing.T) {
	for want := 1; want <= 3; want++ {
		var k MediaKey
		now := time.Unix(0, 0)
		var result MediaTap
		for n := 1; n <= want; n++ {
			if k.Key(now, 123, true).Count != 0 || k.Key(now.Add(15*time.Millisecond), 123, true).Count != 0 {
				t.Fatal("a press or repeat triggered media")
			}
			now = now.Add(60 * time.Millisecond)
			result = k.Key(now, 123, false)
			if n < 3 && result.Count != 0 {
				t.Fatal("early action", result)
			}
			if n < want {
				now = now.Add(170 * time.Millisecond)
			}
		}
		if want < 3 {
			if k.Due(now.Add(MediaGap-time.Millisecond)).Count != 0 {
				t.Fatal("early timer")
			}
			result = k.Due(now.Add(MediaGap))
		}
		if result != (MediaTap{123, want}) || k.Due(now.Add(time.Second)).Count != 0 {
			t.Fatalf("want a single %d-tap event, got %+v", want, result)
		}
	}
}

func TestMediaWheelCancelsTaps(t *testing.T) {
	var k MediaKey
	now := time.Unix(0, 0)
	if _, ok := k.Wheel(now, 120); ok {
		t.Fatal("ordinary wheel intercepted")
	}
	k.Key(now, 12, true)
	k.Key(now.Add(50*time.Millisecond), 12, false)
	now = now.Add(120 * time.Millisecond)
	k.Key(now, 12, true)
	if k.Due(now.Add(MediaGap)).Count != 0 {
		t.Fatal("tap fired during hold")
	}
	now = now.Add(300 * time.Millisecond)
	for _, test := range [][2]int{{60, 0}, {60, 1}, {-360, -3}, {110, 0}} {
		if got, ok := k.Wheel(now, test[0]); !ok || got != test[1] {
			t.Fatal(test, got, ok)
		}
	}
	k.Key(now, 12, false)
	if k.Due(now.Add(time.Second)).Count != 0 {
		t.Fatal("volume triggered playback")
	}
	now = now.Add(2 * time.Second)
	k.Key(now, 12, true)
	if n, ok := k.Wheel(now, 10); n != 0 || !ok {
		t.Fatal("partial detent leaked between presses")
	}
	k.Key(now, 12, false)
	if k.Due(now.Add(time.Second)).Count != 0 {
		t.Fatal("fractional scroll triggered playback")
	}
}

func TestMediaTapCancellationAndRecovery(t *testing.T) {
	now := time.Unix(0, 0)
	for _, test := range []struct {
		end      uintptr
		duration time.Duration
	}{
		{1, mediaPress + 1}, {2, time.Millisecond}, {0, time.Millisecond},
	} {
		var k MediaKey
		k.Key(now, 1, true)
		k.Key(now.Add(test.duration), test.end, false)
		if k.Due(now.Add(time.Second)).Count != 0 {
			t.Fatal("hold or focus change triggered", test)
		}
	}
	var k MediaKey
	k.Key(now, 1, true)
	if k.Due(now.Add(MediaIdle)).Count != 0 || k.Held() {
		t.Fatal("lost key-up")
	}
	if _, ok := k.Wheel(now.Add(MediaIdle), 120); ok {
		t.Fatal("stale hold")
	}
	now = now.Add(time.Minute)
	k.Key(now, 1, true)
	k.Key(now.Add(30*time.Millisecond), 1, false)
	if k.Key(now.Add(time.Second), 1, true).Count != 1 {
		t.Fatal("delayed timer merged independent taps")
	}
	k.Key(now.Add(time.Second+time.Millisecond), 1, false)
	if k.Due(now.Add(2*time.Second)).Count != 1 {
		t.Fatal("second tap lost")
	}
}
