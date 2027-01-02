package main

import (
	"errors"
	"fmt"
	"os"
	"syscall"
	"time"
	"unsafe"
)

// Protocol v1 is one command and one reply per local connection. The server
// owns the policy and the agent. Never write a registry value as a fallback.
type syncStatus struct{ Enabled, Busy bool }

var errSyncBridge = errors.New("请启动心狐同步 0.5.2 或更高版本")

func syncRequest(action string) (byte, bool) {
	switch action {
	case "status":
		return 0, true
	case "check":
		return 1, true
	case "pause":
		return 2, true
	case "resume":
		return 3, true
	}
	return 0, false
}

func syncReply(reply byte) (syncStatus, error) {
	switch reply {
	case 0x40, 0x41, 0x42, 0x43:
		return syncStatus{Enabled: reply&1 != 0, Busy: reply&2 != 0}, nil
	case 0xfe:
		return syncStatus{}, errors.New("心狐同步正在检查")
	}
	return syncStatus{}, errors.New("心狐同步未接受操作")
}

func syncIdentity(pid uint32) (string, error) {
	h, err := syscall.OpenProcess(0x1000, false, pid)
	if err != nil {
		return "", errSyncBridge
	}
	defer syscall.CloseHandle(h)
	var token syscall.Token
	if syscall.OpenProcessToken(h, syscall.TOKEN_QUERY, &token) != nil {
		return "", errSyncBridge
	}
	defer token.Close()
	user, err := token.GetTokenUser()
	if err != nil {
		return "", errSyncBridge
	}
	sid, err := user.User.Sid.String()
	var session uint32
	ok, _, _ := kernel.NewProc("ProcessIdToSessionId").Call(uintptr(pid), uintptr(unsafe.Pointer(&session)))
	if err != nil || ok == 0 {
		return "", errSyncBridge
	}
	return fmt.Sprintf("%d.%s", session, sid), nil
}

func syncCommand(action string) (syncStatus, error) {
	cmd, ok := syncRequest(action)
	if !ok {
		return syncStatus{}, errors.New("无效的同步操作")
	}
	path := companionPath(false)
	if !companionFile(path) {
		return syncStatus{}, errSyncBridge
	}
	id, err := syncIdentity(uint32(os.Getpid()))
	if err != nil {
		return syncStatus{}, err
	}
	return exchangeSync("XinhuSync.Manager.v1."+id, path, id, cmd)
}

func exchangeSync(name, path, id string, cmd byte) (syncStatus, error) {
	// SECURITY_SQOS_PRESENT with SECURITY_ANONYMOUS. An unverified listener
	// cannot impersonate the client. Verify the actual peer before sending.
	pipe := str("\\\\.\\pipe\\" + name)
	deadline := time.Now().Add(350 * time.Millisecond)
	var h syscall.Handle
	for {
		var err error
		h, err = syscall.CreateFile(pipe, syscall.GENERIC_READ|syscall.GENERIC_WRITE, 0, nil, syscall.OPEN_EXISTING, 0x100000, 0)
		if err == nil {
			break
		}
		if (err != syscall.Errno(231) && err != syscall.ERROR_FILE_NOT_FOUND) || time.Now().After(deadline) {
			return syncStatus{}, errSyncBridge
		}
		time.Sleep(20 * time.Millisecond)
	}
	defer syscall.CloseHandle(h)
	var pid uint32
	ok, _, _ := kernel.NewProc("GetNamedPipeServerProcessId").Call(uintptr(h), uintptr(unsafe.Pointer(&pid)))
	if ok == 0 || !companionProcess(pid, path) {
		return syncStatus{}, errSyncBridge
	}
	other, err := syncIdentity(pid)
	if err != nil || other != id {
		return syncStatus{}, errSyncBridge
	}
	var n uint32
	if syscall.WriteFile(h, []byte{cmd}, &n, nil) != nil || n != 1 {
		return syncStatus{}, errSyncBridge
	}

	// A synchronous read is safe only once the byte is queued. An unresponsive
	// peer must never hold the manager open, and commands are never re-sent.
	deadline = time.Now().Add(1800 * time.Millisecond)
	peek := kernel.NewProc("PeekNamedPipe")
	for time.Now().Before(deadline) {
		ok, _, _ := peek.Call(uintptr(h), 0, 0, 0, uintptr(unsafe.Pointer(&n)), 0)
		if ok == 0 || n > 1 {
			break
		}
		if n == 1 {
			var b [1]byte
			if syscall.ReadFile(h, b[:], &n, nil) == nil && n == 1 {
				return syncReply(b[0])
			}
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	return syncStatus{}, errors.New("心狐同步未响应，请刷新状态")
}
