package filebatch

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"
)

func reparse(info os.FileInfo) bool {
	data, ok := info.Sys().(*syscall.Win32FileAttributeData)
	return !ok || data.FileAttributes&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0
}

func localPath(path string) bool {
	volume := filepath.VolumeName(path)
	if len(volume) != 2 || volume[1] != ':' || strings.ContainsAny(path[2:], ":/") {
		return false
	}
	for parent := filepath.Dir(path); parent != filepath.Dir(parent); parent = filepath.Dir(parent) {
		info, err := os.Lstat(parent)
		if err != nil || !info.IsDir() || reparse(info) {
			return false
		}
	}
	return true
}

func openSource(path string) (*os.File, error) {
	f, err := os.Lstat(path)
	if err != nil || !regular(f) || !localPath(path) {
		return nil, errRead
	}
	return os.Open(path)
}

func markReceived(file *os.File) {
	// On NTFS, mark content as downloaded. Never overwrite another stream.
	stream, err := os.OpenFile(file.Name()+":Zone.Identifier", os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err == nil {
		_, _ = stream.WriteString("[ZoneTransfer]\r\nZoneId=3\r\n")
		stream.Close()
	}
}

func dropLocal(p string) bool {
	if !localPath(p) {
		return false
	}
	root, err := syscall.UTF16PtrFromString(filepath.VolumeName(p) + "\\")
	if err != nil {
		return false
	}
	typ, _, _ := driveType.Call(uintptr(unsafe.Pointer(root)))
	return typ == 2 || typ == 3 || typ == 5 || typ == 6
}

var driveType = syscall.NewLazyDLL("kernel32.dll").NewProc("GetDriveTypeW")
