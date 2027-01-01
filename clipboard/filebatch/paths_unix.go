//go:build !windows

package filebatch

import (
	"os"
	"syscall"
)

func localPath(path string) bool    { return true }
func reparse(info os.FileInfo) bool { return false }
func openSource(path string) (*os.File, error) {
	// A symlink or FIFO swapped in after preflight must not be followed or hang.
	return os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
}
