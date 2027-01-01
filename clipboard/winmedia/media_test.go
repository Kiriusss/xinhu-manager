package winmedia

import (
	"bytes"
	"context"
	"encoding/json"
	"image/png"
	"math"
	"strings"
	"testing"
)

func TestScreenshotFormat(t *testing.T) {
	ctx := context.Background()
	pix := []byte{1, 2, 3, 0, 255, 254, 253, 20, 0, 0, 255, 150, 0, 255, 0, 255}
	b, err := encodeScreen(ctx, 2, 2, pix)
	if err != nil {
		t.Fatal(err)
	}
	im, err := png.Decode(bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	r, g, blue, a := im.At(0, 0).RGBA()
	if r != 771 || g != 514 || blue != 257 || a != 65535 {
		t.Fatal("BGRX conversion")
	}
	r, g, blue, a = im.At(0, 1).RGBA()
	if r != 65535 || g != 0 || blue != 0 || a != 65535 {
		t.Fatal("row order")
	}
}
func TestScreenshotBounds(t *testing.T) {
	if !validDimensions(5120, 2880) || !validDimensions(4096, 4096) || validDimensions(16385, 1) || validDimensions(4096, 4097) || validDimensions(0, 4096) || validDimensions(-9, 3) {
		t.Fatal("dimensions")
	}
	ctx, cancel := context.WithCancel(context.Background())
	if _, err := encodeScreen(ctx, 2, 2, []byte{1, 2, 3, 4}); err != errScreen {
		t.Fatal("bad size")
	}
	cancel()
	if _, err := encodeScreen(ctx, 1, 1, make([]byte, 4)); err != context.Canceled {
		t.Fatal("screenshot not cancelled")
	}
	w := imageWriter{ctx: ctx}
	if _, err := w.Write([]byte("data")); err != context.Canceled {
		t.Fatal("write after cancel")
	}
}
func TestTaskLifecycle(t *testing.T) {
	tr := taskTracker{names: []string{"blender.exe", "UnrealEditor.exe"}}
	for _, mask := range []uint16{0, 3, 2, 3, 1, 1, 1} {
		msg := tr.update(mask)
		if mask == 1 && msg != "" && !strings.Contains(msg, "UnrealEditor.exe") {
			t.Fatal(msg)
		}
		if mask != 1 && msg != "" {
			t.Fatal("transient exit")
		}
	}
	if tr.seen != 1 || tr.missing != 0 {
		t.Fatal("wrong state")
	}
	if tr.update(0) != "" || !strings.Contains(tr.update(0), "blender.exe") || tr.update(0) != "" {
		t.Fatal("missed or duplicate exit")
	}
	if tr.update(3) != "" || tr.update(0) != "" || !strings.Contains(tr.update(0), "blender.exe、UnrealEditor.exe") {
		t.Fatal("process restart")
	}
}
func TestAppConfig(t *testing.T) {
	cfg, err := parseSettings([]byte(`{"blender":"C:/Program Files/Blender Foundation/Blender 5.0/blender.exe","ue":"D:/Epic Games/UE_5.9/Engine/Binaries/Win64/UnrealEditor.exe","mmd":"D:/MMD/MikuMikuDance.exe","watch":["blender.exe"]}`))
	if err != nil || cfg.Blender != `C:\Program Files\Blender Foundation\Blender 5.0\blender.exe` || len(cfg.Watch) != 1 {
		t.Fatal(err)
	}
	for _, raw := range []string{
		`{"blender":"//server/share/blender.exe"}`, `{"blender":"C:blender.exe"}`, `{"blender":"C:/tools/../blender.exe"}`,
		`{"blender":"C:/Users/Test/XinhuClipboard/Transfers/xh-test/blender.exe"}`, `{"blender":"C:/temp/test.txt:blender.exe"}`,
		`{"blender":"C:/nowhere/cmd.exe"}`, `{"ue":"D:/UE/UnrealEditor.exe -game"}`, `{"mmd":"D:/mmd/mmd.bat"}`, `{"watch":["D:/tools/blender.exe"]}`,
		`{"watch":["Blender.exe","blender.exe"]}`, `{"watch":["bad.exe","*"]}`, `{"shell":"powershell.exe"}`, `null`, `{} {}`,
	} {
		if _, err := parseSettings([]byte(raw)); err != errSettings {
			t.Errorf("accepted %s", raw)
		}
	}
}
func TestHardwareData(t *testing.T) {
	start := times{100, 500, 400}
	cpu := load(start, times{200, 660, 440})
	if cpu == nil || math.Abs(*cpu-50) > 1e-5 {
		t.Fatal("kernel includes idle")
	}
	for _, bad := range []times{{}, start, {99, 550, 410}, {240, 520, 460}} {
		if load(start, bad) != nil {
			t.Fatal("discontinuity")
		}
	}
	if load(times{}, start) != nil {
		t.Fatal("invalid initial sample")
	}
	var util uint32
	b, err := json.Marshal(sample{CPU: cpu, MemoryUsed: 12288, MemoryTotal: 32768, GPU: &util})
	if err != nil || string(b) != `{"cpu":50,"memoryUsedMiB":12288,"memoryTotalMiB":32768,"gpu":0}` {
		t.Fatal(string(b), err)
	}
}
