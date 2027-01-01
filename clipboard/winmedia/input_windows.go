package winmedia

import (
	"os"
	"syscall"
	"unsafe"
)

var (
	cursor    = user.NewProc("GetCursorPos")
	warp      = user.NewProc("SetCursorPos")
	focus     = user.NewProc("GetForegroundWindow")
	hitTest   = user.NewProc("WindowFromPoint")
	windowPID = user.NewProc("GetWindowThreadProcessId")
	sendInput = user.NewProc("SendInput")
	keyState  = user.NewProc("GetAsyncKeyState")
)

type desktopInput struct {
	userID   string
	pid      uint32
	settings uintptr
}

func ordinaryUser(tok syscall.Token) string {
	for _, class := range []uint32{syscall.TokenElevation, syscall.TokenUIAccess} {
		var bit, size uint32
		if syscall.GetTokenInformation(tok, class, (*byte)(unsafe.Pointer(&bit)), 4, &size) != nil || size != 4 || bit != 0 {
			return ""
		}
	}
	info, err := tok.GetTokenUser()
	if err != nil {
		return ""
	}
	sid, err := info.User.Sid.String()
	if err != nil {
		return ""
	}
	return sid
}

// StartInput runs only on the interactive, normally-privileged UI thread
// after local opt-in and an authenticated visit request for a local monitor.
func StartInput(rect [4]int, edge string, pos float64, settings uintptr) (*Input, error) {
	tok, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return nil, errPrivilege
	}
	defer tok.Close()
	id := ordinaryUser(tok)
	if id == "" {
		return nil, errPrivilege
	}
	return startInput(&desktopInput{userID: id, pid: uint32(os.Getpid()), settings: settings}, rect, edge, pos)
}

func (d *desktopInput) permitted(window uintptr, role windowRole) bool {
	var pid uint32
	if window == 0 {
		return false
	}
	windowPID.Call(window, uintptr(unsafe.Pointer(&pid)))
	if pid == d.pid {
		return allowOwnWindow(d.settings, window, role)
	}
	if pid == 0 {
		return false
	}
	h, err := syscall.OpenProcess(0x1000, false, pid) // PROCESS_QUERY_LIMITED_INFORMATION
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(h)
	var tok syscall.Token
	if syscall.OpenProcessToken(h, syscall.TOKEN_QUERY, &tok) != nil {
		return false
	}
	defer tok.Close()
	return ordinaryUser(tok) == d.userID
}

func (d *desktopInput) check(x, y int, t target) error {
	if !interactiveDesktop() {
		return errDesktop
	}
	if t != initial {
		var p [2]int32
		ok, _, _ := cursor.Call(uintptr(unsafe.Pointer(&p[0])))
		if ok == 0 || int(p[0]) != x || int(p[1]) != y {
			return errTakeover
		}
	} else {
		// Don't enter a drag or inherit a local modifier. Never inspect text keys.
		for _, vk := range []uintptr{1, 2, 4, 5, 6, 0x10, 0x11, 0x12, 0x5b, 0x5c} {
			v, _, _ := keyState.Call(vk)
			if v&0x8000 != 0 {
				return errHeld
			}
		}
	}
	foreground, _, _ := focus.Call()
	role := foregroundMotion
	if t == keyboard {
		role = keyboardFocus
	}
	if !d.permitted(foreground, role) {
		return errForeground
	}
	if t == pointer {
		// POINT is passed by value as a single 64-bit slot on amd64 and arm64.
		point := uint64(uint32(x)) | uint64(uint32(y))<<32
		window, _, _ := hitTest.Call(uintptr(point))
		if !d.permitted(window, pointerHit) {
			return errForeground
		}
	}
	return nil
}

func (d *desktopInput) position(x, y int) bool {
	ok, _, _ := warp.Call(uintptr(int32(x)), uintptr(int32(y)))
	return ok != 0
}

func (d *desktopInput) send(events []inputEvent) bool {
	if len(events) == 0 || !interactiveDesktop() {
		return false
	}
	// Regular user-level input only. UIPI refusal is final, never retried
	// with higher permissions. A partial release list must not resend downs.
	for len(events) > 0 {
		n, _, _ := sendInput.Call(uintptr(len(events)), uintptr(unsafe.Pointer(&events[0])), unsafe.Sizeof(events[0]))
		if n == 0 || n > uintptr(len(events)) {
			return false
		}
		events = events[n:]
	}
	return true
}
