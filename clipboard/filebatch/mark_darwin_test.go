package filebatch

import (
	"os"
	"runtime"
	"syscall"
	"testing"
	"unsafe"
)

func TestQuarantine(t *testing.T) {
	tempCache(t)
	s := begin(t, entry{"file.txt", 0})
	path := finish(t, s)[0]
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	key := []byte("com.apple.quarantine\x00")
	var buf [256]byte
	n, _, e := syscall.Syscall6(syscall.SYS_FGETXATTR, f.Fd(), uintptr(unsafe.Pointer(&key[0])), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0, 0)
	runtime.KeepAlive(f)
	if e != 0 || n < 4 || string(buf[:4]) != "0081" {
		t.Fatal(n, e)
	}
}
