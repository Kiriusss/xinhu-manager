//go:build xhsmoke

package winmedia

import (
	"bytes"
	"context"
	"fmt"
	"image/png"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

// Build with -tags xhsmoke on the test host only. Never start an audio
// stream or launch a real application in the default native smoke suite.
func TestNativeSystem(t *testing.T) {
	a := cpuTimes()
	time.Sleep(350 * time.Millisecond)
	b := cpuTimes()
	var s sample
	s.CPU = load(a, b)
	s.memory()
	if s.CPU == nil || *s.CPU < 0 || *s.CPU > 100 || s.MemoryTotal == 0 || s.MemoryUsed > s.MemoryTotal {
		t.Fatal("invalid native counters")
	}
	t.Logf("CPU %.1f%%, memory %d/%d MiB", *s.CPU, s.MemoryUsed, s.MemoryTotal)
	gpu := nvidia()
	defer gpu.release()
	gpu.sample(&s)
	t.Logf("NVML attached=%v, utilization available=%v", gpu != nil, s.GPU != nil)
}
func TestNativeRenderEndpoint(t *testing.T) {
	err := withOutput(func(_ *com, _ *byte, f audioFormat) error {
		t.Logf("render mix %d Hz, %d ch, %d bits, float=%v", f.rate, f.channels, f.width*8, f.floating)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}
func TestNativeNoConsent(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Screenshot(ctx); err != context.Canceled {
		t.Fatal("cancelled screenshot")
	}
	for _, f := range []func(context.Context, func([]byte) bool) error{Monitor, Audio} {
		if err := f(ctx, nil); err != context.Canceled {
			t.Fatal("cancelled service")
		}
	}
	if err := Action(ctx, "lock"); err != context.Canceled {
		t.Fatal("cancelled action")
	}
	if err := Action(context.Background(), "shell"); err != errCommand {
		t.Fatal("unknown action")
	}
}
func TestIsolatedDesktopScreenshot(t *testing.T) {
	if os.Getenv("XH_ISOLATED_DESKTOP") != "1" {
		t.Skip("requires isolated test desktop")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	b, err := Screenshot(ctx)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := png.DecodeConfig(bytes.NewReader(b))
	if err != nil || !validDimensions(cfg.Width, cfg.Height) || len(b) > maxImageBytes {
		t.Fatal("invalid PNG")
	}
	t.Logf("primary display %d x %d, valid PNG", cfg.Width, cfg.Height)
}

// The synthetic COM object exercises the Windows ABI even on a headless VM.
// Its buffer deliberately becomes invalid as soon as ReleaseBuffer returns.
func TestNativePacketABI(t *testing.T) {
	var table [5]uintptr
	var releases int
	raw := []byte{0x12, 0x34, 0x56, 0x78}
	table[3] = syscall.NewCallback(func(_ uintptr, data **byte, n, flags *uint32, _, _ uintptr) uintptr {
		*data = &raw[0]
		*n = 1
		if releases != 0 {
			*flags = 2
			*data = nil
		}
		return 0
	})
	table[4] = syscall.NewCallback(func(_ uintptr, n uint32) uintptr {
		if n != 1 {
			return 0x80070057
		}
		clear(raw)
		releases++
		return 0
	})
	reader := &com{table: &table[0]}
	buf := make([]byte, 16)
	p, n, flags, err := reader.packet(buf, 4, 4)
	if err != nil || n != 1 || flags != 0 || releases != 1 || !bytes.Equal(p, []byte{0x12, 0x34, 0x56, 0x78}) {
		t.Fatal("buffer lifetime or ABI error")
	}
	p, n, flags, err = reader.packet(buf, 4, 4)
	if err != nil || n != 1 || flags != 2 || releases != 2 || p != nil {
		t.Fatal("silent packet")
	}
}

func TestNativeProcessTracker(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	tasks := taskTracker{names: []string{filepath.Base(exe)}}
	if tasks.poll() != "" || tasks.seen != 1 {
		t.Fatal("could not detect own process in this session")
	}
}

// Exercise shared-mode setup and vtable ABI, but do not call Start or read a
// single system sample. A real streaming check requires an opted-in session.
func TestNativeSharedOutputSetup(t *testing.T) {
	err := withOutput(func(client *com, mix *byte, f audioFormat) error {
		hr, _, _ := syscall.SyscallN(client.method(3), client.self(), 0, 0x20000, 1_000_000, 0, uintptr(unsafe.Pointer(mix)), 0)
		if int32(hr) < 0 {
			return fmt.Errorf("shared output setup HRESULT 0x%08X", uint32(hr))
		}
		var frames uint32
		hr, _, _ = syscall.SyscallN(client.method(4), client.self(), uintptr(unsafe.Pointer(&frames)))
		if int32(hr) < 0 || frames == 0 || int(frames) > f.rate {
			return fmt.Errorf("capacity %d frames, HRESULT 0x%08X", frames, uint32(hr))
		}
		var reader *com
		hr, _, _ = syscall.SyscallN(client.method(14), client.self(), uintptr(unsafe.Pointer(&iidCapture)), uintptr(unsafe.Pointer(&reader)))
		if int32(hr) < 0 || reader == nil {
			return fmt.Errorf("render loopback service HRESULT 0x%08X", uint32(hr))
		}
		reader.release()
		t.Logf("loopback initialized, %d frames capacity, service released without Start", frames)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}
