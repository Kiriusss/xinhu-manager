package filebatch

import (
	"path/filepath"
	"strings"
	"syscall"
)

func dropLocal(p string) bool {
	const mntLocal = 0x1000 // MNT_LOCAL in sys/mount.h
	if strings.HasPrefix(p, "/var/") || strings.HasPrefix(p, "/tmp/") {
		p = "/private" + p
	}
	var s syscall.Statfs_t
	resolved, e := filepath.EvalSymlinks(p)
	return e == nil && resolved == p && syscall.Statfs(p, &s) == nil && s.Flags&mntLocal != 0
}
