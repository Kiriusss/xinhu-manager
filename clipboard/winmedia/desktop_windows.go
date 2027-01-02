package winmedia

import (
	"context"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"unsafe"
)

var kernel = syscall.NewLazyDLL("kernel32.dll")

func windowsDirectory(proc string) string {
	var buf [32768]uint16
	n, _, _ := kernel.NewProc(proc).Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if n == 0 || n >= uintptr(len(buf)) {
		return ""
	}
	dir := syscall.UTF16ToString(buf[:n])
	if !filepath.IsAbs(dir) {
		return ""
	}
	return dir
}

func programFiles() string {
	var buf [260]uint16
	code, _, _ := systemDLL("shell32.dll").NewProc("SHGetFolderPathW").Call(0, 0x26, 0, 0, uintptr(unsafe.Pointer(&buf[0])))
	if code != 0 {
		return ""
	}
	dir := syscall.UTF16ToString(buf[:])
	if !filepath.IsAbs(dir) {
		return ""
	}
	return dir
}

func systemDLL(name string) *syscall.LazyDLL {
	dir := windowsDirectory("GetSystemDirectoryW")
	if dir == "" {
		panic("cannot locate system DLLs")
	}
	return syscall.NewLazyDLL(filepath.Join(dir, name))
}

var (
	user             = systemDLL("user32.dll")
	gdi              = systemDLL("gdi32.dll")
	openInputDesktop = user.NewProc("OpenInputDesktop")
	closeDesktop     = user.NewProc("CloseDesktop")
	objectInfo       = user.NewProc("GetUserObjectInformationW")
)

// The consent switch and WTS lock state are owned by the UI. Check the input
// desktop too so a request cannot take a picture of a secure desktop.
func interactiveDesktop() bool {
	d, _, _ := openInputDesktop.Call(0, 0, 1) // DESKTOP_READOBJECTS
	if d == 0 {
		return false
	}
	defer closeDesktop.Call(d)
	var name [64]uint16
	var need uint32
	ok, _, _ := objectInfo.Call(d, 2, uintptr(unsafe.Pointer(&name[0])), unsafe.Sizeof(name), uintptr(unsafe.Pointer(&need)))
	return ok != 0 && strings.EqualFold(syscall.UTF16ToString(name[:]), "Default")
}

// Screenshot takes a single picture of the primary screen in physical pixels.
// No picture or path is persisted in the Windows process.
func Screenshot(ctx context.Context) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	frame, err := screenPixels(ctx)
	if err != nil {
		return nil, err
	}
	defer gdi.NewProc("DeleteObject").Call(frame.bitmap)
	return encodeScreen(ctx, frame.width, frame.height, frame.pixels)
}

// The encoder borrows the DIB's storage until DeleteObject. No second Go
// bitmap or long-lived pool of screen contents is needed.
type screenFrame struct {
	width, height int
	bitmap        uintptr
	pixels        []byte
}

func screenPixels(ctx context.Context) (screenFrame, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if !interactiveDesktop() {
		return screenFrame{}, errScreen
	}
	// Thread-scoped per-monitor DPI awareness. Restore before returning to Go.
	setDPI := user.NewProc("SetThreadDpiAwarenessContext")
	if setDPI.Find() == nil {
		prev, _, _ := setDPI.Call(^uintptr(3)) // PER_MONITOR_AWARE_V2
		if prev != 0 {
			defer setDPI.Call(prev)
		}
	}
	dc, _, _ := user.NewProc("GetDC").Call(0)
	if dc == 0 {
		return screenFrame{}, errScreen
	}
	defer user.NewProc("ReleaseDC").Call(0, dc)
	caps := gdi.NewProc("GetDeviceCaps")
	width, _, _ := caps.Call(dc, 118)  // DESKTOPHORZRES
	height, _, _ := caps.Call(dc, 117) // DESKTOPVERTRES
	frame, err := captureFrame(ctx, dc, int(width), int(height))
	if err == nil && !interactiveDesktop() {
		gdi.NewProc("DeleteObject").Call(frame.bitmap)
		return screenFrame{}, errScreen
	}
	return frame, err
}

func captureFrame(ctx context.Context, dc uintptr, w, h int) (screenFrame, error) {
	if !validDimensions(w, h) {
		return screenFrame{}, errTooLarge
	}
	if err := ctx.Err(); err != nil {
		return screenFrame{}, err
	}
	mem, _, _ := gdi.NewProc("CreateCompatibleDC").Call(dc)
	if mem == 0 {
		return screenFrame{}, errScreen
	}
	defer gdi.NewProc("DeleteDC").Call(mem)
	header := [11]uint32{40, uint32(w), uint32(-int32(h)), 1 | 32<<16}
	var bits *byte
	bm, _, _ := gdi.NewProc("CreateDIBSection").Call(dc, uintptr(unsafe.Pointer(&header[0])), 0,
		uintptr(unsafe.Pointer(&bits)), 0, 0)
	if bm == 0 {
		return screenFrame{}, errScreen
	}
	sel := gdi.NewProc("SelectObject")
	old, _, _ := sel.Call(mem, bm)
	if old == 0 || old == ^uintptr(0) {
		gdi.NewProc("DeleteObject").Call(bm)
		return screenFrame{}, errScreen
	}
	// Flush the thread's batched GDI writes before accessing the DIB directly.
	ok, _, _ := gdi.NewProc("BitBlt").Call(mem, 0, 0, uintptr(w), uintptr(h), dc, 0, 0, 0x40cc0020)
	flushed, _, _ := gdi.NewProc("GdiFlush").Call()
	restored, _, _ := sel.Call(mem, old)
	if ok == 0 || flushed == 0 || restored == 0 || bits == nil {
		gdi.NewProc("DeleteObject").Call(bm)
		return screenFrame{}, errScreen
	}
	if err := ctx.Err(); err != nil {
		gdi.NewProc("DeleteObject").Call(bm)
		return screenFrame{}, err
	}
	return screenFrame{w, h, bm, unsafe.Slice(bits, 4*w*h)}, nil
}
