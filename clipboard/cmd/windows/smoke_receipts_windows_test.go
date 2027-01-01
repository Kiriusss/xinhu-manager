//go:build xhsmoke

package main

import (
	"bytes"
	"image"
	"image/png"
	"os"
	"runtime"
	"testing"
	"time"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/relay"
	"xinhu/clipboard/link"
	"xinhu/clipboard/winclip"
)

// This test writes *only* a throw-away VM's clipboard. The service session
// check prevents using an interactive desktop, even with the opt-in set.
func TestIsolatedNativeImageReceipt(t *testing.T) {
	var session uint32
	ok, _, _ := kernel.NewProc("ProcessIdToSessionId").Call(uintptr(os.Getpid()), uintptr(unsafe.Pointer(&session)))
	if os.Getenv("XH_ISOLATED_DESKTOP") != "1" || ok == 0 || session != 0 {
		t.Skip("requires an isolated Windows test station in session zero")
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	hwnd, _, err := createWindow.Call(0, uintptr(unsafe.Pointer(str("STATIC"))), 0, 0, 0, 0, 32, 32, 0, 0, 0, 0)
	if hwnd == 0 {
		t.Fatal(err)
	}
	defer user.NewProc("DestroyWindow").Call(hwnd)
	a := &app{hwnd: hwnd, prefs: preferences{Text: true, Images: true}, state: link.Event{Status: "connected", Session: "fixture"},
		commands: make(chan link.Command, 8), events: make(chan link.Event, 8)}
	wait := func() link.Command {
		t.Helper()
		deadline := time.Now().Add(8 * time.Second)
		for time.Now().Before(deadline) {
			var m msg
			// EmptyClipboard can synchronously message the previous owner.
			user.NewProc("PeekMessageW").Call(uintptr(unsafe.Pointer(&m)), hwnd, wmLink, wmLink, 1)
			select {
			case cmd := <-a.commands:
				return cmd
			default:
				time.Sleep(5 * time.Millisecond)
			}
		}
		t.Fatal("no clipboard command")
		return link.Command{}
	}
	img := image.NewNRGBA(image.Rect(0, 0, 384, 256))
	for i := range img.Pix {
		img.Pix[i] = byte(i)
	}
	var pngData bytes.Buffer
	if err := png.Encode(&pngData, img); err != nil {
		t.Fatal(err)
	}
	if err := winclip.Write(hwnd, "text", []byte("seed")); err != nil {
		t.Fatal(err)
	}
	a.startBoard()
	defer a.stopBoard()
	before := winclip.Sequence()
	incoming := link.Event{Event: "clip", Session: "fixture", Kind: "png", ImageID: 42, Data: pngData.Bytes()}
	a.handle(incoming)
	cmd := wait()
	if cmd.Op != "imageResult" || !cmd.OK || cmd.Session != "fixture" || cmd.ImageID != 42 || !winclip.Owns(hwnd) || winclip.Sequence() == before {
		t.Fatal("missing native image receipt", cmd.Op, cmd.ImageID, cmd.OK)
	}
	format, _, _ := user.NewProc("RegisterClipboardFormatW").Call(uintptr(unsafe.Pointer(str("PNG"))))
	for _, f := range []uintptr{format, 8} {
		if exists, _, _ := user.NewProc("IsClipboardFormatAvailable").Call(f); exists == 0 {
			t.Fatal("receipt before publishing PNG and DIB", f)
		}
	}
	if k, data, err := winclip.Read(); k != "" || data != nil || err != nil {
		t.Fatal("clipboard echoed a received image")
	}
	written := winclip.Sequence()
	incoming.ImageID = 43
	incoming.Data = []byte("corrupt PNG")
	a.handle(incoming)
	cmd = wait()
	if cmd.Op != "imageResult" || cmd.OK || cmd.ImageID != 43 || written != winclip.Sequence() {
		t.Fatal("invalid PNG accepted or replaced live copy")
	}

	// Simulate the local source application by publishing plain PNG without
	// Xinhu's remote marker. No key injection or network connection involved.
	func() {
		if ok, _, _ := user.NewProc("OpenClipboard").Call(hwnd); ok == 0 {
			t.Fatal("open")
		}
		defer user.NewProc("CloseClipboard").Call()
		if ok, _, _ := user.NewProc("EmptyClipboard").Call(); ok == 0 {
			t.Fatal("empty")
		}
		b := pngData.Bytes()
		block, _, _ := kernel.NewProc("GlobalAlloc").Call(0x42, uintptr(len(b)))
		if block == 0 {
			t.Fatal("allocation")
		}
		ptr, _, _ := kernel.NewProc("GlobalLock").Call(block)
		if ptr == 0 {
			kernel.NewProc("GlobalFree").Call(block)
			t.Fatal("lock")
		}
		kernel.NewProc("RtlMoveMemory").Call(ptr, uintptr(unsafe.Pointer(&b[0])), uintptr(len(b)))
		kernel.NewProc("GlobalUnlock").Call(block)
		if ok, _, _ := user.NewProc("SetClipboardData").Call(format, block); ok == 0 {
			kernel.NewProc("GlobalFree").Call(block)
			t.Fatal("set")
		}
	}()
	seq := winclip.Sequence()
	cmd = wait()
	if cmd.Op != "send" || cmd.Kind != "png" || cmd.Session != "fixture" || cmd.ImageID != uint64(seq) || a.board.Paste(seq) != relay.Wait {
		t.Fatal("did not wait for matching peer receipt", cmd.Op, cmd.Kind, cmd.ImageID, seq)
	}
	reply := link.Event{Event: "image", Status: "ready", ImageID: cmd.ImageID, Session: "old"}
	a.handle(reply)
	reply.Session = "fixture"
	reply.ImageID++
	a.handle(reply)
	if a.board.Paste(seq) != relay.Wait {
		t.Fatal("stale receipt unlocked paste")
	}
	reply.ImageID--
	a.handle(reply)
	if a.board.Paste(seq) != relay.Ready {
		t.Fatal("peer receipt did not unlock paste")
	}
	t.Log("Win32 PNG + DIB published before success, no echo, invalid copy rejected, paste gated by same session and copy")
}
