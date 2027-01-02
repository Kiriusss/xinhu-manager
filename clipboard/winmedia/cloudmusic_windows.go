package winmedia

import (
	"context"
	"runtime"
	"syscall"
	"time"
	"unsafe"
)

// Desktop WinRT, Windows.Media.Control (Windows 10 1809+). No subscriptions
// or idle polling. Only the local, short-lived indicator requests metadata.
var (
	combase        = systemDLL("combase.dll")
	roInit         = combase.NewProc("RoInitialize")
	roUninit       = combase.NewProc("RoUninitialize")
	roFactory      = combase.NewProc("RoGetActivationFactory")
	hstringCreate  = combase.NewProc("WindowsCreateString")
	hstringDelete  = combase.NewProc("WindowsDeleteString")
	hstringBuffer  = combase.NewProc("WindowsGetStringRawBuffer")
	compareOrdinal = kernel.NewProc("CompareStringOrdinal")
	iidSMTCStatics = syscall.GUID{Data1: 0x2050c4ee, Data2: 0x11a0, Data3: 0x57de, Data4: [8]byte{0xae, 0xd7, 0xc9, 0x7c, 0x70, 0x33, 0x82, 0x45}}
	iidAsyncInfo   = syscall.GUID{Data1: 0x36, Data4: [8]byte{0xc0, 0, 0, 0, 0, 0, 0, 0x46}}
)

// The same IAsyncOperation ABI returns either an interface or a boolean.
// Wait on the worker's MTA only, bounded by the original gesture deadline.
func mediaResult(ctx context.Context, op *com, out unsafe.Pointer) bool {
	return awaitMedia(ctx, op, 8, out) // IAsyncOperation.GetResults
}

func awaitMedia(ctx context.Context, op *com, getResults int, out unsafe.Pointer) bool {
	defer op.release()
	var info *com
	hr, _, _ := syscall.SyscallN(op.method(0), op.self(), uintptr(unsafe.Pointer(&iidAsyncInfo)), uintptr(unsafe.Pointer(&info)))
	if int32(hr) < 0 || info == nil {
		return false
	}
	defer info.release()
	for {
		var status int32
		hr, _, _ = syscall.SyscallN(info.method(7), info.self(), uintptr(unsafe.Pointer(&status))) // get_Status
		if int32(hr) < 0 || status > 1 {
			return false
		}
		if status == 1 { // Completed
			hr, _, _ = syscall.SyscallN(op.method(getResults), op.self(), uintptr(out))
			return int32(hr) >= 0
		}
		select {
		case <-ctx.Done():
			syscall.SyscallN(info.method(9), info.self()) // Cancel
			return false
		case <-time.After(5 * time.Millisecond):
		}
	}
}

func mediaFactory(className string, iid *syscall.GUID) *com {
	class, _ := syscall.UTF16FromString(className)
	var name uintptr
	hr, _, _ := hstringCreate.Call(uintptr(unsafe.Pointer(&class[0])), uintptr(len(class)-1), uintptr(unsafe.Pointer(&name)))
	if int32(hr) < 0 {
		return nil
	}
	defer hstringDelete.Call(name)
	var factory *com
	hr, _, _ = roFactory.Call(name, uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(&factory)))
	if int32(hr) < 0 {
		return nil
	}
	return factory
}

func mediaManager(ctx context.Context) *com {
	factory := mediaFactory("Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager", &iidSMTCStatics)
	if factory == nil {
		return nil
	}
	defer factory.release()
	var op, manager *com
	hr, _, _ := syscall.SyscallN(factory.method(6), factory.self(), uintptr(unsafe.Pointer(&op))) // RequestAsync
	if int32(hr) < 0 || op == nil || !mediaResult(ctx, op, unsafe.Pointer(&manager)) || manager == nil {
		return nil
	}
	return manager
}

// Match the desktop client's entire source ID, even when paused. A browser
// tab containing the service's name must never qualify as the player.
func isCloudMusic(id uintptr) bool {
	var n uint32
	raw, _, _ := hstringBuffer.Call(id, uintptr(unsafe.Pointer(&n)))
	const player = "cloudmusic.exe"
	if raw == 0 || n != uint32(len(player)) {
		return false
	}
	want, _ := syscall.UTF16PtrFromString(player)
	equal, _, _ := compareOrdinal.Call(raw, uintptr(n), uintptr(unsafe.Pointer(want)), uintptr(n), 1)
	return equal == 2 // CSTR_EQUAL
}

func cloudMusicSession(ctx context.Context) *com {
	manager := mediaManager(ctx)
	if manager == nil {
		return nil
	}
	defer manager.release()
	var sessions *com
	hr, _, _ := syscall.SyscallN(manager.method(7), manager.self(), uintptr(unsafe.Pointer(&sessions))) // GetSessions
	if int32(hr) < 0 || sessions == nil {
		return nil
	}
	defer sessions.release()
	var size uint32
	hr, _, _ = syscall.SyscallN(sessions.method(7), sessions.self(), uintptr(unsafe.Pointer(&size))) // IVectorView.Size
	if int32(hr) < 0 {
		return nil
	}
	for i := uint32(0); i < size && ctx.Err() == nil; i++ {
		var session *com
		hr, _, _ = syscall.SyscallN(sessions.method(6), sessions.self(), uintptr(i), uintptr(unsafe.Pointer(&session))) // GetAt
		if int32(hr) < 0 || session == nil {
			continue
		}
		var id uintptr
		hr, _, _ = syscall.SyscallN(session.method(6), session.self(), uintptr(unsafe.Pointer(&id))) // SourceAppUserModelId
		if int32(hr) >= 0 && id != 0 {
			match := isCloudMusic(id)
			hstringDelete.Call(id)
			if match {
				return session
			}
		}
		session.release()
	}
	return nil
}

func cloudMusicMethod(cmd uintptr) int {
	switch cmd {
	case 14:
		return 20 // TryTogglePlayPauseAsync
	case 11:
		return 16 // TrySkipNextAsync
	case 12:
		return 17 // TrySkipPreviousAsync
	}
	return 0
}

// ControlCloudMusic returns whether the gesture had a dedicated target.
// Once selected, even a failed or late command must not also hit the browser.
func ControlCloudMusic(ctx context.Context, cmd uintptr, allowed func() bool) bool {
	method := cloudMusicMethod(cmd)
	if method == 0 || allowed == nil || ctx.Err() != nil || roInit.Find() != nil {
		return false
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	hr, _, _ := roInit.Call(1) // RO_INIT_MULTITHREADED
	if int32(hr) < 0 {
		return false
	}
	defer roUninit.Call()
	session := cloudMusicSession(ctx)
	if session == nil {
		return false
	}
	defer session.release()
	// Recheck cancellation after the foreground/game check, which can
	// itself take time if Windows needs to query process information.
	if !allowed() || ctx.Err() != nil {
		return true
	}
	var op *com
	hr, _, _ = syscall.SyscallN(session.method(method), session.self(), uintptr(unsafe.Pointer(&op)))
	if int32(hr) >= 0 && op != nil {
		var accepted byte
		mediaResult(ctx, op, unsafe.Pointer(&accepted))
	}
	return true
}
