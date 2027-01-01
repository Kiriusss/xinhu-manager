package filebatch

import (
	"bytes"
	"encoding/hex"
	"io"
	"os"
	"path/filepath"
	"sync"
	"time"
)

const (
	maxCache   = 4 * MaxBytes
	maxBatches = 512
)

var (
	cacheMu sync.Mutex
	active  = map[string]bool{}
)

func openCache(create bool) (*os.Root, error) {
	path, err := os.UserCacheDir()
	if err != nil || !filepath.IsAbs(path) {
		return nil, errWrite
	}
	if create {
		if os.MkdirAll(path, 0700) != nil {
			return nil, errWrite
		}
	}
	root, err := os.OpenRoot(path)
	if err != nil {
		return nil, errWrite
	}
	for _, name := range []string{"XinhuClipboard", "Transfers"} {
		if create {
			if err := root.Mkdir(name, 0700); err != nil && !os.IsExist(err) {
				root.Close()
				return nil, errWrite
			}
		}
		info, err := root.Lstat(name)
		if err != nil || !info.IsDir() || reparse(info) || info.Mode().Perm()&0022 != 0 && filepath.Separator != '\\' {
			root.Close()
			return nil, errWrite
		}
		next, err := root.OpenRoot(name)
		root.Close()
		if err != nil {
			return nil, errWrite
		}
		root = next
	}
	return root, nil
}

// Cleanup only considers app-generated batches with a matching receipt.
func Cleanup() {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	base, err := openCache(false)
	if err != nil {
		return
	}
	defer base.Close()
	sweep(base)
}

func sweep(base *os.Root) (int64, int, error) {
	dir, err := base.Open(".")
	if err != nil {
		return 0, 0, err
	}
	defer dir.Close()
	var total int64
	count := 0
	for {
		names, err := dir.Readdirnames(64)
		if err == io.EOF {
			break
		}
		if err != nil {
			return 0, 0, err
		}
		for _, id := range names {
			if len(id) != 35 || id[:3] != "xh-" {
				continue
			}
			if _, err := hex.DecodeString(id[3:]); err != nil {
				continue
			}
			info, err := base.Lstat(id)
			if err != nil || !info.IsDir() || reparse(info) {
				continue
			}
			root, err := base.OpenRoot(id)
			if err != nil {
				continue
			}
			size, drop := inspect(root, id)
			root.Close()
			if drop {
				base.Remove(id)
				continue
			}
			count++
			total += size
		}
	}
	return total, count, nil
}

func inspect(root *os.Root, id string) (int64, bool) {
	marker, err := root.Lstat(receipt)
	if err != nil || !regular(marker) || marker.Size() > MaxManifest+64 {
		return 0, false
	}
	f, err := root.Open(receipt)
	if err != nil {
		return 0, false
	}
	raw, err := io.ReadAll(io.LimitReader(f, MaxManifest+64))
	f.Close()
	if err != nil || !bytes.HasPrefix(raw, []byte(id+"\n")) {
		return 0, false
	}
	complete := bytes.HasSuffix(raw, []byte("\n"))
	entries, size, err := parse(bytes.TrimSuffix(raw[len(id)+1:], []byte("\n")))
	if err != nil {
		return 0, false
	}
	age := time.Since(marker.ModTime())
	if active[id] || age < time.Hour || complete && age < 24*time.Hour {
		return size, false
	}
	// Don't recurse. Only delete the files listed in our original receipt.
	// Leave unexpected, linked, replaced or edited files alone.
	files := make(map[string]os.FileInfo)
	for _, v := range entries {
		info, err := root.Lstat(v.Name)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil || !regular(info) || info.Size() > v.Size || complete && (info.Size() != v.Size || info.ModTime().After(marker.ModTime())) || !os.SameFile(info, info) {
			return size, false
		}
		files[v.Name] = info
	}
	for name, info := range files {
		if !removeIfSame(root, name, info) {
			return size, false
		}
	}
	return 0, removeIfSame(root, receipt, marker)
}
