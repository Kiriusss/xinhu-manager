//go:build xhsmoke

package winclip

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/color"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"testing"
	"unsafe"
)

// This intentionally changes the clipboard. Only run inside a throw-away
// VM with host clipboard sharing disabled and no interactive user session.
func TestIsolatedNativeClipboard(t *testing.T) {
	if os.Getenv("XH_ISOLATED_DESKTOP") != "1" {
		t.Skip("isolated desktop required")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	class, _ := syscall.UTF16PtrFromString("STATIC")
	hwnd, _, err := user32.NewProc("CreateWindowExW").Call(0, uintptr(unsafe.Pointer(class)), 0, 0, 0, 0, 32, 32, 0, 0, 0, 0)
	if hwnd == 0 {
		t.Fatal(err)
	}
	defer user32.NewProc("DestroyWindow").Call(hwnd)
	dir := t.TempDir()
	path := filepath.Join(dir, "心狐测试.txt")
	if err := os.WriteFile(path, []byte("abc"), 0600); err != nil {
		t.Fatal(err)
	}
	files, _ := json.Marshal([]string{path})
	img := image.NewNRGBA(image.Rect(0, 0, 5120, 2880))
	var x uint32 = 42
	for i := 0; i < len(img.Pix); i += 4 {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		le.PutUint32(img.Pix[i:], x|0xff000000)
	}
	img.SetNRGBA(0, 0, color.NRGBA{R: 1, G: 2, B: 3, A: 255})
	png := wirePNG(img)
	if len(png) < 8<<20 {
		t.Fatal("fixture")
	}
	for _, tc := range []struct {
		k string
		b []byte
	}{{"text", []byte("跨屏测试")}, {"png", png}, {"files", files}} {
		before := Sequence()
		if err := WriteIfActive(context.Background(), hwnd, tc.k, tc.b, before); err != nil {
			t.Fatal(tc.k, err)
		}
		if !Owns(hwnd) || before == Sequence() {
			t.Fatal("owner or sequence", tc.k)
		}
		if k, d, e := Read(); k != "" || d != nil || e != nil {
			t.Fatal("echoed", tc.k)
		}
		if err := WriteIfActive(context.Background(), hwnd, "text", []byte("stale"), before); err != ErrChanged {
			t.Fatal("clobbered local clipboard")
		}
		func() {
			if ok, _, _ := openBoard.Call(hwnd); ok == 0 {
				t.Fatal("OpenClipboard")
			}
			defer closeBoard.Call()
			switch tc.k {
			case "text":
				if !bytes.Equal(wireText(snapshot(cfUnicodeText, maxUTF16)), tc.b) {
					t.Fatal("text mismatch")
				}
			case "png":
				if !bytes.Equal(bytes.TrimRight(snapshot(pngFormat, maxPNG+64), "\x00"), tc.b) {
					t.Fatal("png mismatch")
				}
				dib := decodeDIB(snapshot(cfDIB, maxDIB))
				if dib == nil || dib.Bounds() != img.Bounds() || !bytes.Equal(dib.(*image.NRGBA).Pix, img.Pix) {
					t.Fatal("DIB mismatch")
				}
			case "files":
				if !bytes.Equal(dropPaths(snapshot(cfHDrop, maxPathBytes), localFile), tc.b) {
					t.Fatal("file mismatch")
				}
			}
		}()
		t.Logf("Win32 write, ownership, no echo, stale write rejection, native readback OK %s %d", tc.k, len(tc.b))
	}
}
