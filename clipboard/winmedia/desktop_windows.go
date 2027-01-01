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
	w, h, pixels, err := screenPixels(ctx)
	if err != nil {
		return nil, err
	}
	return encodeScreen(ctx, w, h, pixels)
}

func screenPixels(ctx context.Context) (int, int, []byte, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if !interactiveDesktop() {
		return 0, 0, nil, errScreen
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
		return 0, 0, nil, errScreen
	}
	defer user.NewProc("ReleaseDC").Call(0, dc)
	caps := gdi.NewProc("GetDeviceCaps")
	width, _, _ := caps.Call(dc, 118)  // DESKTOPHORZRES
	height, _, _ := caps.Call(dc, 117) // DESKTOPVERTRES
	w, h := int(width), int(height)
	if !validDimensions(w, h) {
		return 0, 0, nil, errTooLarge
	}
	mem, _, _ := gdi.NewProc("CreateCompatibleDC").Call(dc)
	if mem == 0 {
		return 0, 0, nil, errScreen
	}
	defer gdi.NewProc("DeleteDC").Call(mem)
	bm, _, _ := gdi.NewProc("CreateCompatibleBitmap").Call(dc, width, height)
	if bm == 0 {
		return 0, 0, nil, errScreen
	}
	defer gdi.NewProc("DeleteObject").Call(bm)
	sel := gdi.NewProc("SelectObject")
	old, _, _ := sel.Call(mem, bm)
	if old == 0 || old == ^uintptr(0) {
		return 0, 0, nil, errScreen
	}
	// Include layered windows. Restore first because GetDIBits requires a
	// bitmap that is not selected into a device context.
	ok, _, _ := gdi.NewProc("BitBlt").Call(mem, 0, 0, width, height, dc, 0, 0, 0x40cc0020)
	restored, _, _ := sel.Call(mem, old)
	if ok == 0 || restored == 0 || !interactiveDesktop() {
		return 0, 0, nil, errScreen
	}
	if err := ctx.Err(); err != nil {
		return 0, 0, nil, err
	}
	header := [11]uint32{40, uint32(width), uint32(-int32(h)), 1 | 32<<16}
	pix := make([]byte, 4*w*h)
	n, _, _ := gdi.NewProc("GetDIBits").Call(mem, bm, 0, height, uintptr(unsafe.Pointer(&pix[0])), uintptr(unsafe.Pointer(&header[0])), 0)
	if n != height {
		return 0, 0, nil, errScreen
	}
	return w, h, pix, nil
}
