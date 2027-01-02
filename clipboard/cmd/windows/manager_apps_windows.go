package main

import (
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"unsafe"
)

type companionStatus struct {
	Installed, Running bool
	Detail             string
}

type companionApps struct {
	Sync, IME     companionStatus
	schedule      syncStatus
	flags         imeFlags
	syncOK, imeOK bool
}

// Only the two installed desktop apps can be opened. No command, path,
// arguments or working directory are accepted from the panel or a peer.
func companionRoot(id uintptr) string {
	var buf [260]uint16
	hr, _, _ := shell.NewProc("SHGetFolderPathW").Call(0, id|0x4000, 0, 0, uintptr(unsafe.Pointer(&buf[0]))) // DONT_VERIFY
	dir := syscall.UTF16ToString(buf[:])
	if hr != 0 || !filepath.IsAbs(dir) || len(filepath.VolumeName(dir)) != 2 {
		return ""
	}
	return dir
}

var (
	companionLocal = sync.OnceValue(func() string { return companionRoot(0x1c) }) // LocalAppData
	companionFiles = sync.OnceValue(func() string { return companionRoot(0x26) }) // Program Files
)

func companionPath(ime bool) string {
	if ime {
		return filepath.Join(companionFiles(), "Qingjian", "qingjian-settings.exe")
	}
	return filepath.Join(companionLocal(), "Programs", "Moon Fox Sync", "心狐同步.exe")
}

// Reject a missing root, redirected executable, junction or remote drive.
func companionFile(path string) bool {
	if len(path) <= 3 || !filepath.IsAbs(path) || len(filepath.VolumeName(path)) != 2 || filepath.Clean(path) != path {
		return false
	}
	kind, _, _ := kernel.NewProc("GetDriveTypeW").Call(uintptr(unsafe.Pointer(str(path[:3]))))
	if kind != 3 { // DRIVE_FIXED
		return false
	}
	// Check each parent before resolving anything below it.
	for i := 3; i <= len(path); i++ {
		if i < len(path) && path[i] != '\\' {
			continue
		}
		attr, err := syscall.GetFileAttributes(str(path[:i]))
		if err != nil || attr&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0 || (attr&syscall.FILE_ATTRIBUTE_DIRECTORY != 0) != (i < len(path)) {
			return false
		}
	}
	return true
}

func openCompanion(ime bool) error {
	path := companionPath(ime)
	if !companionFile(path) {
		return errors.New("未找到本机安装的应用")
	}
	cmd := exec.Command(path)
	cmd.Dir = filepath.Dir(path)
	if err := cmd.Start(); err != nil {
		return errors.New("无法打开应用，请检查安装")
	}
	return cmd.Process.Release()
}

func companionProcess(pid uint32, path string) bool {
	if pid == 0 || !filepath.IsAbs(path) {
		return false
	}
	h, err := syscall.OpenProcess(0x1000, false, pid) // PROCESS_QUERY_LIMITED_INFORMATION
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(h)
	var buf [512]uint16
	n := uint32(len(buf))
	ok, _, _ := kernel.NewProc("QueryFullProcessImageNameW").Call(uintptr(h), 0, uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)))
	return ok != 0 && strings.EqualFold(syscall.UTF16ToString(buf[:n]), path)
}

// A Smooth watchdog can outlive the bar. Match the shell host on this
// desktop instead of polling for smooth.exe or reading its settings.
func smoothBarRunning() bool {
	h, _, _ := user.NewProc("FindWindowW").Call(uintptr(unsafe.Pointer(str("SmoothShellHost"))), 0)
	if h == 0 {
		return false
	}
	var pid uint32
	user.NewProc("GetWindowThreadProcessId").Call(h, uintptr(unsafe.Pointer(&pid)))
	return companionProcess(pid, filepath.Join(companionLocal(), "Programs", "Smooth", "smooth.exe"))
}

func readCompanionApps() (apps companionApps) {
	syncPath, settings := companionPath(false), companionPath(true)
	engine := filepath.Join(filepath.Dir(settings), "qingjian-server.exe")
	apps.Sync.Installed = companionFile(syncPath)
	apps.IME.Installed = companionFile(settings)
	if apps.Sync.Installed {
		apps.Sync.Detail = syncScheduleDetail()
	}
	// Both apps have a single instance per interactive session. Check the
	// engine for the IME, which normally runs with its settings window closed.
	session := kernel.NewProc("ProcessIdToSessionId")
	var ours, other uint32
	if ok, _, _ := session.Call(uintptr(os.Getpid()), uintptr(unsafe.Pointer(&ours))); ok == 0 {
		return
	}
	h, err := syscall.CreateToolhelp32Snapshot(syscall.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return
	}
	defer syscall.CloseHandle(h)
	var entry syscall.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	targets := [...]struct {
		name, path string
		status     *companionStatus
	}{
		{filepath.Base(syncPath), syncPath, &apps.Sync},
		{filepath.Base(engine), engine, &apps.IME},
	}
	for err = syscall.Process32First(h, &entry); err == nil; err = syscall.Process32Next(h, &entry) {
		name := syscall.UTF16ToString(entry.ExeFile[:])
		for _, target := range targets {
			if !target.status.Running && strings.EqualFold(name, target.name) {
				ok, _, _ := session.Call(uintptr(entry.ProcessID), uintptr(unsafe.Pointer(&other)))
				target.status.Running = ok != 0 && ours == other && companionProcess(entry.ProcessID, target.path)
			}
		}
		if apps.Sync.Running && apps.IME.Running {
			break
		}
	}
	return
}

// Read only the switch exposed by Xinhu Sync's Schedule value. The default
// when no policy has been saved is disabled. Never surface routes or errors.
func syncScheduleDetail() string {
	const key = "Software\\Kirius\\XinhuSync\\Desktop"
	var data [2048]uint16
	size := uint32(unsafe.Sizeof(data))
	rc, _, _ := registry.NewProc("RegGetValueW").Call(syscall.HKEY_CURRENT_USER,
		uintptr(unsafe.Pointer(str(key))), uintptr(unsafe.Pointer(str("Schedule"))), 2, 0,
		uintptr(unsafe.Pointer(&data[0])), uintptr(unsafe.Pointer(&size))) // RRF_RT_REG_SZ
	if syscall.Errno(rc) == syscall.ERROR_FILE_NOT_FOUND {
		return "自动检查已暂停"
	}
	if rc != 0 || size < 2 || size%2 != 0 || data[size/2-1] != 0 {
		return ""
	}
	for _, ch := range data[:size/2-1] {
		if ch == 0 {
			return ""
		}
	}
	return scheduleLabel(syscall.UTF16ToString(data[:size/2]))
}

func scheduleLabel(raw string) string {
	var policy struct{ Enabled *bool }
	if json.Unmarshal([]byte(raw), &policy) != nil || policy.Enabled == nil {
		return ""
	}
	if *policy.Enabled {
		return "自动检查已启用"
	}
	return "自动检查已暂停"
}
