package winmedia

import (
	"context"
	"syscall"
	"testing"
	"unsafe"
)

// No live player or playback commands are needed for these tests.
func TestCloudMusicSource(t *testing.T) {
	for id, want := range map[string]bool{
		"cloudmusic.exe": true, "CloudMusic.EXE": true,
		"Chrome": false, "msedge.exe": false, "othercloudmusic.exe": false,
		"cloudmusic.exe.helper": false, "NetEase": false,
	} {
		s, _ := syscall.UTF16FromString(id)
		var value uintptr
		hr, _, _ := hstringCreate.Call(uintptr(unsafe.Pointer(&s[0])), uintptr(len(s)-1), uintptr(unsafe.Pointer(&value)))
		if int32(hr) < 0 {
			t.Fatalf("WindowsCreateString: %x", hr)
		}
		got := isCloudMusic(value)
		hstringDelete.Call(value)
		if got != want {
			t.Errorf("unexpected target for %q: %v", id, got)
		}
	}
}

func TestCloudMusicCommands(t *testing.T) {
	for command, method := range map[uintptr]int{0: 0, 9: 0, 10: 0, 11: 16, 12: 17, 13: 0, 14: 20} {
		if got := cloudMusicMethod(command); got != method {
			t.Errorf("command %d got method %d", command, got)
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if ControlCloudMusic(ctx, 14, func() bool { t.Fatal("called after cancellation"); return false }) {
		t.Fatal("unexpected selection after cancellation")
	}
}
