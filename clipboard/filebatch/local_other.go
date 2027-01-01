//go:build !darwin && !windows

package filebatch

func dropLocal(p string) bool { return localPath(p) }
