//go:build xhsmoke

package main

import (
	"runtime"
	"testing"
	"unsafe"
)

// Exercise real Win32 registrations on a hidden window. No global hooks,
// system input, clipboard, foreground changes, or network traffic.
func TestNativeForegroundShortcutLifetime(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	query := user.NewProc("GetRegisteredRawInputDevices")
	read := func() map[uint16]rawDevice {
		var buf [16]rawDevice
		n := uint32(len(buf))
		ret, _, e := query.Call(uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)), unsafe.Sizeof(buf[0]))
		if ret > uintptr(len(buf)) {
			t.Fatal(e)
		}
		out := map[uint16]rawDevice{}
		for _, d := range buf[:ret] {
			if d.Page == 1 && (d.Usage == 2 || d.Usage == 6) {
				out[d.Usage] = d
			}
		}
		return out
	}
	if len(read()) != 0 {
		t.Fatal("unexpected registration before visit")
	}
	w, _, e := createWindow.Call(0, uintptr(unsafe.Pointer(str("STATIC"))), 0, 0x80000000, 0, 0, 1, 1, 0, 0, 0, 0)
	if w == 0 {
		t.Fatal(e)
	}
	defer user.NewProc("DestroyWindow").Call(w)
	d := systemPointer{}
	defer d.mouse(0)
	for i := 0; i < 3; i++ {
		if !d.mouse(w) {
			t.Fatal("unable to acquire foreground devices")
		}
		m := read()
		if len(m) != 2 || m[2].Target != w || m[2].Flags != 0 || m[6].Target != 0 || m[6].Flags != 0x200 {
			t.Fatalf("foreground only: %+v", m)
		}
		if !d.mouse(0) || len(read()) != 0 {
			t.Fatal("leaked foreground registration")
		}
	}
}
