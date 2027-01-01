package main

import (
	"context"
	"os"
	"os/exec"
	"syscall"
	"time"
	"unicode/utf8"
	"unsafe"

	"xinhu/clipboard/cmd/windows/internal/startup"
)

// Set only on a machine explicitly migrated to immediate logon. Keep this
// outside the MSI metadata, which is replaced during a major upgrade.
const taskKey = `Software\XinhuClipboard\LogonTask`

func loginTask(command string) (string, error) {
	var key syscall.Handle
	err := syscall.RegOpenKeyEx(syscall.HKEY_CURRENT_USER, str(taskKey), 0, syscall.KEY_QUERY_VALUE, &key)
	if err == syscall.ERROR_FILE_NOT_FOUND {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	defer syscall.RegCloseKey(key)
	if ok, err := startup.Enabled(loginEntry(key), command); err != nil || !ok {
		return "", err
	}
	token, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return "", err
	}
	defer token.Close()
	u, err := token.GetTokenUser()
	if err != nil {
		return "", err
	}
	return u.User.Sid.String()
}

func scheduler(op, sid string, options ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	args := []string{op, "/TN", startup.TaskName(sid)}
	cmd := exec.CommandContext(ctx, systemPath("schtasks.exe"), append(args, options...)...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	return cmd.Output()
}

func taskState(sid, exe string) (bool, error) {
	data, err := scheduler("/Query", sid, "/XML")
	if err != nil {
		return false, err
	}
	// Redirected XML on older Windows installations can use the OEM code
	// page. Fail closed if we cannot match the full installation path.
	if !utf8.Valid(data) {
		b := make([]uint16, len(data))
		n, _, err := kernel.NewProc("MultiByteToWideChar").Call(1, 8, uintptr(unsafe.Pointer(&data[0])), uintptr(len(data)), uintptr(unsafe.Pointer(&b[0])), uintptr(len(b)))
		if n == 0 {
			return false, err
		}
		data = []byte(syscall.UTF16ToString(b[:n]))
	}
	owner, err := syscall.StringToSid(sid)
	if err != nil {
		return false, err
	}
	name, domain, _, err := owner.LookupAccount("")
	if err != nil {
		return false, err
	}
	return startup.TaskEnabled(data, sid, domain+"\\"+name, exe)
}

func taskSetting(sid, exe string, want *bool) (bool, error) {
	on, err := taskState(sid, exe)
	if err != nil || want == nil || *want == on {
		return on, err
	}
	flag := "/DISABLE"
	if *want {
		flag = "/ENABLE"
	}
	if _, err = scheduler("/Change", sid, flag); err != nil {
		return on, err
	}
	return taskState(sid, exe)
}

func removeLoginTask() error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	cmd, err := startup.Command(exe)
	if err != nil {
		return err
	}
	sid, err := loginTask(cmd)
	if err != nil || sid == "" {
		return err
	}
	// The user may already have removed the task. Discard our marker on
	// uninstall but never delete a mismatched or unreadable task.
	_, taskErr := taskState(sid, exe)
	if taskErr == nil {
		_, taskErr = scheduler("/Delete", sid, "/F")
	}
	var key syscall.Handle
	if err := syscall.RegOpenKeyEx(syscall.HKEY_CURRENT_USER, str(taskKey), 0, syscall.KEY_QUERY_VALUE|syscall.KEY_SET_VALUE, &key); err != nil {
		return err
	}
	defer syscall.RegCloseKey(key)
	if err := startup.SetEnabled(loginEntry(key), cmd, false); err != nil {
		return err
	}
	return taskErr
}
