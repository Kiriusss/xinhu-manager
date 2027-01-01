package filebatch

import (
	"fmt"
	"os"
	"runtime"
	"syscall"
	"time"
	"unsafe"
)

func markReceived(file *os.File) {
	// Mark the open descriptor, without a path lookup or spawning xattr.
	name := []byte("com.apple.quarantine\x00")
	value := []byte(fmt.Sprintf("0081;%x;XinhuClipboard;", time.Now().Unix()))
	_, _, _ = syscall.Syscall6(syscall.SYS_FSETXATTR, file.Fd(), uintptr(unsafe.Pointer(&name[0])), uintptr(unsafe.Pointer(&value[0])), uintptr(len(value)), 0, 0)
	runtime.KeepAlive(file)
}
