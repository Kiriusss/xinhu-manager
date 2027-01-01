package main

import (
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"unsafe"
)

// Read Windows' game list on the first media tap, never from a hook.
var registeredGames = sync.OnceValue(func() map[string]bool {
	games := make(map[string]bool)
	var key syscall.Handle
	if syscall.RegOpenKeyEx(syscall.HKEY_CURRENT_USER, str("System\\GameConfigStore\\Children"), 0, syscall.KEY_READ, &key) != nil {
		return games
	}
	defer syscall.RegCloseKey(key)
	read := registry.NewProc("RegGetValueW")
	for i := uint32(0); ; i++ {
		var name [256]uint16
		size := uint32(len(name))
		if syscall.RegEnumKeyEx(key, i, &name[0], &size, nil, nil, nil, nil) != nil {
			break
		}
		var path [2048]uint16
		n := uint32(unsafe.Sizeof(path))
		rc, _, _ := read.Call(uintptr(key), uintptr(unsafe.Pointer(&name[0])),
			uintptr(unsafe.Pointer(str("MatchedExeFullPath"))), 2, 0,
			uintptr(unsafe.Pointer(&path[0])), uintptr(unsafe.Pointer(&n))) // RRF_RT_REG_SZ
		if rc == 0 && path[0] != 0 {
			games[strings.ToLower(syscall.UTF16ToString(path[:]))] = true
		}
	}
	return games
})

func gameExecutable(path string, known map[string]bool) bool {
	p := strings.ToLower(path)
	if known[p] {
		return true
	}
	file := filepath.Base(p)
	switch file {
	case "deltaforceclient-win64-shipping.exe", "deltaforceclient.exe", "deltaforce.exe", "wuthering waves.exe", "cs2.exe", "plantsvszombiesrh.exe":
		return true
	case "launcher.exe", "epicgameslauncher.exe", "epicwebhelper.exe":
		return false
	}
	if strings.HasSuffix(file, "-win64-shipping.exe") || strings.HasSuffix(file, "-win32-shipping.exe") ||
		strings.HasPrefix(strings.TrimPrefix(p, filepath.VolumeName(p)), "\\game\\") {
		return true
	}
	for _, dir := range []string{"\\steamapps\\common\\", "\\wegameapps\\rail_apps\\", "\\wuthering waves game\\", "\\xboxgames\\", "\\epic games\\"} {
		if strings.Contains(p, dir) {
			return true
		}
	}
	return false
}

// Unknown or protected foreground processes are volume-only. No game
// memory is read, and neither the window nor the path goes to the peer.
func mediaDesktop(window uintptr) bool {
	if current, _, _ := foreground.Call(); window == 0 || current != window {
		return false
	}
	var pid uint32
	user.NewProc("GetWindowThreadProcessId").Call(window, uintptr(unsafe.Pointer(&pid)))
	if pid == 0 {
		return false
	}
	process, err := syscall.OpenProcess(0x1000, false, pid) // PROCESS_QUERY_LIMITED_INFORMATION
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(process)
	var path [2048]uint16
	n := uint32(len(path))
	ok, _, _ := kernel.NewProc("QueryFullProcessImageNameW").Call(uintptr(process), 0,
		uintptr(unsafe.Pointer(&path[0])), uintptr(unsafe.Pointer(&n)))
	if ok == 0 || n == 0 || gameExecutable(syscall.UTF16ToString(path[:n]), registeredGames()) {
		return false
	}
	var state uint32
	hr, _, _ := shell.NewProc("SHQueryUserNotificationState").Call(uintptr(unsafe.Pointer(&state)))
	if hr == 0 && state == 3 { // QUNS_RUNNING_D3D_FULL_SCREEN
		return false
	}
	current, _, _ := foreground.Call()
	return current == window
}
