//go:build xhsmoke

package winmedia

import (
	"context"
	"errors"
	"fmt"
	"math"
	"os"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

// Run only on an isolated VM with a null audio sink. Neither test opens a
// microphone, changes endpoint settings, nor persists or logs sample data.
func TestSyntheticAudioLoopback(t *testing.T) {
	if os.Getenv("XH_SYNTHETIC_AUDIO") != "1" {
		t.Skip("requires explicit synthetic audio opt-in")
	}
	if !interactiveDesktop() {
		if err := Audio(t.Context(), func([]byte) bool { return false }); !errors.Is(err, errSound) {
			t.Fatalf("expected Audio to deny a non-interactive desktop, got %v", err)
		}
		t.Skip("Audio correctly denied non-interactive desktop; no playback or capture")
	}
	checkSyntheticTone(t, false, Audio)
}

// The service session on a logged-out VM cannot run the interactive Audio
// path. Exercise the WASAPI and converter components separately in that case.
func TestSyntheticAudioSession0(t *testing.T) {
	if os.Getenv("XH_SYNTHETIC_AUDIO") != "1" || os.Getenv("XH_ISOLATED_SESSION0") != "1" {
		t.Skip("requires explicit synthetic audio and logged-out VM opt-ins")
	}
	if !emptyServiceVM() || interactiveDesktop() {
		t.Fatal("requires Session 0 with no logged-in users")
	}
	t.Log("component test only; interactive Audio permission not exercised")
	checkSyntheticTone(t, true, func(ctx context.Context, emit func([]byte) bool) error {
		return withOutput(func(client *com, mix *byte, f audioFormat) error {
			hr, _, _ := syscall.SyscallN(client.method(3), client.self(), 0, 0x20000, 1_000_000, 0, uintptr(unsafe.Pointer(mix)), 0)
			if int32(hr) < 0 {
				return fmt.Errorf("initialize loopback 0x%08x", uint32(hr))
			}
			var reader *com
			hr, _, _ = syscall.SyscallN(client.method(14), client.self(), uintptr(unsafe.Pointer(&iidCapture)), uintptr(unsafe.Pointer(&reader)))
			if int32(hr) < 0 || reader == nil {
				return fmt.Errorf("capture service 0x%08x", uint32(hr))
			}
			defer reader.release()
			if !emptyServiceVM() || ctx.Err() != nil {
				return errSound
			}
			hr, _, _ = syscall.SyscallN(client.method(10), client.self())
			if int32(hr) < 0 {
				return fmt.Errorf("start loopback 0x%08x", uint32(hr))
			}
			defer syscall.SyscallN(client.method(11), client.self())
			c := converter{format: f}
			scratch := make([]byte, f.rate*f.channels*f.width)
			tick := time.NewTicker(8 * time.Millisecond)
			defer tick.Stop()
			for {
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-tick.C:
					if !emptyServiceVM() {
						return errSound
					}
					for ctx.Err() == nil {
						data, n, _, err := reader.packet(scratch, uint32(f.rate), f.channels*f.width)
						if err != nil {
							return err
						}
						if n == 0 {
							break
						}
						if !c.consume(ctx, data, n, emit) {
							return ctx.Err()
						}
					}
				}
			}
		})
	})
}

var testWTS = systemDLL("wtsapi32.dll")

// Fail closed on enumeration errors or any logged-in session, including
// disconnected sessions. Only inspect the presence of a user, never the name.
func emptyServiceVM() bool {
	if id, ok := session(uint32(os.Getpid())); !ok || id != 0 {
		return false
	}
	type sessionInfo1 struct {
		env, state, id                 uint32
		name, host, user, domain, farm *uint16
	}
	var list *sessionInfo1
	var count uint32
	level := uint32(1)
	ok, _, _ := testWTS.NewProc("WTSEnumerateSessionsExW").Call(0, uintptr(unsafe.Pointer(&level)), 0, uintptr(unsafe.Pointer(&list)), uintptr(unsafe.Pointer(&count)))
	if ok == 0 || list == nil {
		return false
	}
	defer testWTS.NewProc("WTSFreeMemoryExW").Call(2, uintptr(unsafe.Pointer(list)), uintptr(count))
	for _, s := range unsafe.Slice(list, count) {
		if s.user != nil && *s.user != 0 {
			return false
		}
	}
	return count > 0
}

func checkSyntheticTone(t *testing.T, serviceVM bool, capture func(context.Context, func([]byte) bool) error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	var packets, afterStart, matches int
	var nonzero bool
	playback := renderProbe{serviceVM: serviceVM}
	var peakRMS, peakFraction float64
	var packetErr error
	done := make(chan error, 1)
	go func() {
		err := capture(ctx, func(p []byte) bool {
			packets++
			if len(p) != 3840 {
				packetErr = fmt.Errorf("got %d bytes, want 20 ms stereo PCM16 at 48 kHz (3840 bytes)", len(p))
				return false
			}
			for _, b := range p {
				if b != 0 {
					nonzero = true
					break
				}
			}
			if !playback.started.Load() {
				return true
			}
			afterStart++
			// The 1 kHz test signal spans exactly 20 cycles per packet.
			// Measure its phase-independent power as a fraction of total
			// power. Require both channels to match for multiple packets.
			rms, fraction := 1.0, 1.0
			for ch := range 2 {
				var power, re, im float64
				for i := range 960 {
					x := float64(int16(le.Uint16(p[i*4+ch*2:]))) / 32768
					s, c := math.Sincos(2 * math.Pi * float64(i) / 48)
					power += x * x
					re += x * c
					im += x * s
				}
				rms = min(rms, math.Sqrt(power/960))
				fraction = min(fraction, 2*(re*re+im*im)/(960*max(power, 1e-20)))
			}
			peakRMS, peakFraction = max(peakRMS, rms), max(peakFraction, fraction)
			if rms > 0.001 && fraction > 0.8 {
				matches++
			}
			return matches < 4
		})
		done <- err
		cancel()
	}()
	var playErr error
	select {
	case <-ctx.Done():
	case <-time.After(200 * time.Millisecond):
		playErr = withOutput(func(client *com, mix *byte, f audioFormat) error {
			return playback.renderSyntheticTone(ctx, client, mix, f)
		})
	}
	cancel()
	err := <-done
	t.Logf("packets=%d matches=%d peak RMS=%.5f peak 1 kHz power fraction=%.4f", packets, matches, peakRMS, peakFraction)
	if err != nil && !errors.Is(err, context.Canceled) {
		t.Error(err)
	}
	if packetErr != nil {
		t.Error(packetErr)
	}
	if playErr != nil {
		t.Error(playErr)
	}
	if serviceVM {
		t.Logf("Session 0 render peak=%.5f, complete packets after playback started=%d", playback.peak, afterStart)
		// Some logged-out VMs supply a valid clock and silent frames only.
		// A missing signal is inconclusive only if the WASAPI session meter
		// confirmed playback. Even a single nonzero channel precludes a skip.
		if !t.Failed() && afterStart >= 4 && !nonzero && playback.peak > 0.001 {
			t.Skip("Session 0 rendered the tone but loopback returned only zero PCM; audible signal unverified, rerun TestSyntheticAudioLoopback on an interactive isolated VM")
		}
	}
	if matches < 4 {
		t.Error("missing 1 kHz tone in four complete stereo packets")
	}
}

type renderProbe struct {
	started   atomic.Bool
	serviceVM bool
	peak      float32
}

// This read-only meter is confined to our own rendering session.
func (p *renderProbe) measure(ctx context.Context, client *com) error {
	iidControl := syscall.GUID{Data1: 0xf4b1a599, Data2: 0x7266, Data3: 0x4319, Data4: [8]byte{0xa8, 0xca, 0xe7, 0x0a, 0xcb, 0x11, 0xe8, 0xcd}}
	iidMeter := syscall.GUID{Data1: 0xc02216f6, Data2: 0x8c67, Data3: 0x4b5b, Data4: [8]byte{0x9d, 0, 0xd0, 8, 0xe7, 0x3e, 0, 0x64}}
	var control, meter *com
	hr, _, _ := syscall.SyscallN(client.method(14), client.self(), uintptr(unsafe.Pointer(&iidControl)), uintptr(unsafe.Pointer(&control)))
	if int32(hr) < 0 || control == nil {
		return fmt.Errorf("render session 0x%08x", uint32(hr))
	}
	defer control.release()
	hr, _, _ = syscall.SyscallN(control.method(0), control.self(), uintptr(unsafe.Pointer(&iidMeter)), uintptr(unsafe.Pointer(&meter)))
	if int32(hr) < 0 || meter == nil {
		return fmt.Errorf("render session meter 0x%08x", uint32(hr))
	}
	defer meter.release()
	for range 12 {
		var level float32
		hr, _, _ = syscall.SyscallN(meter.method(3), meter.self(), uintptr(unsafe.Pointer(&level)))
		if int32(hr) < 0 {
			return fmt.Errorf("render session peak 0x%08x", uint32(hr))
		}
		p.peak = max(p.peak, level)
		if p.peak > 0.001 {
			break
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(20 * time.Millisecond):
		}
	}
	return nil
}

// Queue at most 400 ms once. Let WASAPI consume it and stop as soon as
// the capture has seen the expected packets or the deadline expires.
func (p *renderProbe) renderSyntheticTone(ctx context.Context, client *com, mix *byte, f audioFormat) error {
	hr, _, _ := syscall.SyscallN(client.method(3), client.self(), 0, 0, 4_000_000, 0, uintptr(unsafe.Pointer(mix)), 0)
	if int32(hr) < 0 {
		return fmt.Errorf("initialize render 0x%08x", uint32(hr))
	}
	var capacity uint32
	hr, _, _ = syscall.SyscallN(client.method(4), client.self(), uintptr(unsafe.Pointer(&capacity)))
	if int32(hr) < 0 || int(capacity) < f.rate/8 {
		return fmt.Errorf("render capacity %d frames 0x%08x", capacity, uint32(hr))
	}
	n := min(int(capacity), 2*f.rate/5)
	iidRender := syscall.GUID{Data1: 0xf294acfc, Data2: 0x3146, Data3: 0x4483, Data4: [8]byte{0xa7, 0xbf, 0xad, 0xdc, 0xa7, 0xc2, 0x60, 0xe2}}
	var render *com
	hr, _, _ = syscall.SyscallN(client.method(14), client.self(), uintptr(unsafe.Pointer(&iidRender)), uintptr(unsafe.Pointer(&render)))
	if int32(hr) < 0 || render == nil {
		return fmt.Errorf("render service 0x%08x", uint32(hr))
	}
	defer render.release()
	var data *byte
	hr, _, _ = syscall.SyscallN(render.method(3), render.self(), uintptr(n), uintptr(unsafe.Pointer(&data)))
	if int32(hr) < 0 || data == nil {
		return fmt.Errorf("render buffer 0x%08x", uint32(hr))
	}
	buf := unsafe.Slice(data, n*f.channels*f.width)
	clear(buf)
	for i := range n {
		x := 0.16 * math.Sin(2*math.Pi*1000*float64(i)/float64(f.rate))
		for ch := 0; ch < min(2, f.channels); ch++ {
			dst := buf[(i*f.channels+ch)*f.width:]
			if f.floating {
				le.PutUint32(dst, math.Float32bits(float32(x)))
			} else {
				// Signed PCM, left-aligned in 16/24/32-bit containers.
				le.PutUint16(dst[f.width-2:], uint16(int16(x*32768)))
			}
		}
	}
	hr, _, _ = syscall.SyscallN(render.method(4), render.self(), uintptr(n), 0)
	if int32(hr) < 0 {
		return fmt.Errorf("commit render buffer 0x%08x", uint32(hr))
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	hr, _, _ = syscall.SyscallN(client.method(10), client.self())
	if int32(hr) < 0 {
		return fmt.Errorf("start render 0x%08x", uint32(hr))
	}
	p.started.Store(true)
	defer syscall.SyscallN(client.method(11), client.self())
	if p.serviceVM {
		if err := p.measure(ctx, client); err != nil {
			return err
		}
	}
	select {
	case <-ctx.Done():
	case <-time.After(time.Second):
	}
	return nil
}
