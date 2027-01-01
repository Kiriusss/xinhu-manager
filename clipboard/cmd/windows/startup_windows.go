package main

import (
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/startup"
)

const (
	runKey  = `Software\Microsoft\Windows\CurrentVersion\Run`
	runName = "XinhuClipboard"
)

var registry = systemDLL("advapi32.dll")

type loginEntry syscall.Handle

func (k loginEntry) Read() (string, bool, error) {
	var data [261]uint16
	var typ uint32
	size := uint32(unsafe.Sizeof(data))
	err := syscall.RegQueryValueEx(syscall.Handle(k), str(runName), nil, &typ, (*byte)(unsafe.Pointer(&data[0])), &size)
	switch err {
	case syscall.ERROR_FILE_NOT_FOUND:
		return "", false, nil
	case syscall.ERROR_MORE_DATA:
		return "", false, startup.ErrOther
	case nil:
	default:
		return "", false, err
	}
	if typ != syscall.REG_SZ || size < 2 || size%2 != 0 || data[size/2-1] != 0 {
		return "", false, startup.ErrOther
	}
	// Reject embedded terminators instead of treating a prefix as our own.
	for _, unit := range data[:size/2-1] {
		if unit == 0 {
			return "", false, startup.ErrOther
		}
	}
	return syscall.UTF16ToString(data[:size/2]), true, nil
}

func (k loginEntry) Set(value string) error {
	data, err := syscall.UTF16FromString(value)
	if err != nil {
		return err
	}
	status, _, _ := registry.NewProc("RegSetValueExW").Call(uintptr(k), uintptr(unsafe.Pointer(str(runName))), 0,
		syscall.REG_SZ, uintptr(unsafe.Pointer(&data[0])), uintptr(len(data)*2))
	if status != 0 {
		return syscall.Errno(status)
	}
	return nil
}

func (k loginEntry) Remove() error {
	status, _, _ := registry.NewProc("RegDeleteValueW").Call(uintptr(k), uintptr(unsafe.Pointer(str(runName))))
	if status != 0 && syscall.Errno(status) != syscall.ERROR_FILE_NOT_FOUND {
		return syscall.Errno(status)
	}
	return nil
}

// nil is read-only. Only an explicit opt-in may create the current user's Run key.
func loginSetting(want *bool) (bool, error) {
	exe, err := os.Executable()
	if err != nil || !filepath.IsAbs(exe) {
		return false, startup.ErrPath
	}
	cmd, err := startup.Command(exe)
	if err != nil {
		return false, err
	}
	// An explicit per-user migration replaces Run. Never fall back to a
	// second startup entry when the task is disabled or cannot be read.
	if task, err := loginTask(cmd); err != nil || task != "" {
		if err != nil {
			return false, err
		}
		return taskSetting(task, exe, want)
	}
	var key syscall.Handle
	access := uint32(syscall.KEY_QUERY_VALUE)
	if want != nil {
		access |= syscall.KEY_SET_VALUE
	}
	err = syscall.RegOpenKeyEx(syscall.HKEY_CURRENT_USER, str(runKey), 0, access, &key)
	if err == syscall.ERROR_FILE_NOT_FOUND {
		if want == nil || !*want {
			return false, nil
		}
		status, _, _ := registry.NewProc("RegCreateKeyExW").Call(syscall.HKEY_CURRENT_USER, uintptr(unsafe.Pointer(str(runKey))),
			0, 0, 0, uintptr(access), 0, uintptr(unsafe.Pointer(&key)), 0)
		if status != 0 {
			return false, syscall.Errno(status)
		}
	} else if err != nil {
		return false, err
	}
	defer syscall.RegCloseKey(key)
	if want != nil {
		if err := startup.SetEnabled(loginEntry(key), cmd, *want); err != nil {
			return false, err
		}
	}
	return startup.Enabled(loginEntry(key), cmd)
}

const loginLabel = "登录 Windows 时自动启动"

func (a *app) refreshLogin() {
	if a.loginToggle == 0 {
		return
	}
	on, err := loginSetting(nil)
	label := loginLabel
	switch {
	case errors.Is(err, startup.ErrOther):
		label = "登录启动由另一版本管理"
	case errors.Is(err, startup.ErrPath):
		label = "无法自启动，请检查程序路径"
	case err != nil:
		label = "无法读取登录启动设置"
	}
	text(a.loginToggle, label)
	check(a.loginToggle, on)
	user.NewProc("EnableWindow").Call(a.loginToggle, boolArg(err == nil))
}

func (a *app) changeLogin() {
	want := checked(a.loginToggle)
	on, err := loginSetting(&want)
	a.refreshLogin()
	if errors.Is(err, startup.ErrOther) {
		dialog(a.hwnd, "已有其他版本的登录启动项，原设置已保留。", 0x30)
	} else if err != nil || on != want {
		dialog(a.hwnd, "无法更改登录启动设置，请检查当前用户权限或系统策略。", 0x30)
	}
}
