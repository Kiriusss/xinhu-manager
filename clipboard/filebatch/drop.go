package filebatch

import (
	"archive/zip"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

var errFolder = errors.New("文件夹含链接、非本机文件、重名或不支持的文件名，未发送")
var errArchive = errors.New("打包失败。每批最多 128 项、目录内共 10000 项，打包前后均不得超过 1 GiB")

// Only an explicit drop or a native open panel can request recursion.
// Clipboard copies still use Open, which never traverses a directory.
// Keep the ZIP intact on the receiving side: no untrusted extraction.
func PrepareDrop(ctx context.Context, raw []byte) (*Source, error) {
	var paths []string
	if len(raw) > maxPaths || !utf8.Valid(raw) || json.Unmarshal(raw, &paths) != nil || len(paths) == 0 || len(paths) > MaxFiles {
		return nil, errInvalid
	}
	var dir string
	ok := false
	defer func() {
		if !ok && dir != "" {
			os.RemoveAll(dir)
		}
	}()
	remaining := int64(MaxBytes)
	count := 10000
	for i, p := range paths {
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if !filepath.IsAbs(p) || p != filepath.Clean(p) || !safeName(filepath.Base(p)) || !dropLocal(p) {
			return nil, errFolder
		}
		info, err := os.Lstat(p)
		if err != nil || reparse(info) {
			return nil, errFolder
		}
		if !info.IsDir() {
			if !regular(info) {
				return nil, errFolder
			}
			remaining -= info.Size()
			if remaining < 0 {
				return nil, errArchive
			}
			continue
		}
		if dir == "" {
			dir, err = os.MkdirTemp("", "Xinhu-Pack-*")
			if err != nil {
				return nil, errWrite
			}
		}
		name := filepath.Base(p) + ".zip"
		if !safeName(name) {
			return nil, errName
		}
		path := filepath.Join(dir, name)
		if err := archiveFolder(ctx, p, path, &remaining, &count); err != nil {
			return nil, err
		}
		paths[i] = path
	}
	data, _ := json.Marshal(paths)
	src, err := Open(data)
	if err != nil {
		return nil, err
	}
	src.tempDir = dir
	ok = true
	return src, nil
}
func archiveFolder(ctx context.Context, folder, out string, remaining *int64, count *int) error {
	f, err := os.OpenFile(out, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return errArchive
	}
	defer f.Close()
	root, err := os.OpenRoot(folder)
	if err != nil {
		return errFolder
	}
	defer root.Close()
	z := zip.NewWriter(f)
	used := map[string]bool{}
	buf := make([]byte, 256<<10)
	err = filepath.WalkDir(folder, func(path string, entry os.DirEntry, walkErr error) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if walkErr != nil || entry == nil || !safeName(entry.Name()) || !dropLocal(path) {
			return errFolder
		}
		*count--
		if *count < 0 {
			return errArchive
		}
		rel, err := filepath.Rel(folder, path)
		if err != nil || !filepath.IsLocal(rel) {
			return errFolder
		}
		info, err := root.Lstat(rel)
		if err != nil || reparse(info) || info.Mode()&os.ModeSymlink != 0 {
			return errFolder
		}
		name := filepath.ToSlash(filepath.Join(filepath.Base(folder), rel))
		if len(name) > 2048 || used[strings.ToUpper(name)] {
			return errFolder
		}
		used[strings.ToUpper(name)] = true
		if info.IsDir() {
			if !entry.IsDir() {
				return errFolder
			}
			_, err = z.CreateHeader(&zip.FileHeader{Name: name + "/", Method: zip.Store})
			if err != nil {
				return errArchive
			}
			return nil
		}
		if !regular(info) || info.Size() < 0 || info.Size() > *remaining {
			return errArchive
		}
		*remaining -= info.Size()
		input, err := root.Open(rel)
		if err != nil {
			return errRead
		}
		defer input.Close()
		current, err := input.Stat()
		if err != nil || !matches(info, current) {
			return errRead
		}
		dst, err := z.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store, Modified: info.ModTime()})
		if err != nil {
			return errArchive
		}
		for left := info.Size(); left > 0; {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			n, e := input.Read(buf[:min(left, int64(len(buf)))])
			if n <= 0 || e != nil && e != io.EOF {
				return errRead
			}
			if _, e = dst.Write(buf[:n]); e != nil {
				return errArchive
			}
			left -= int64(n)
		}
		current, err = input.Stat()
		if err != nil || !matches(info, current) {
			return errRead
		}
		return nil
	})
	if err != nil {
		return err
	}
	if z.Close() != nil || f.Close() != nil {
		return errArchive
	}
	return nil
}
