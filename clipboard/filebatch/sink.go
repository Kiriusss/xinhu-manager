package filebatch

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

const receipt = ".xinhu-receipt"

type destination struct {
	entry
	file    *os.File
	created os.FileInfo
}

type Sink struct {
	base        *os.Root
	root        *os.Root
	id          string
	paths       []string
	files       []destination
	receipt     *os.File
	receiptInfo os.FileInfo
	index       int
	left        int64
	failed      bool
}

// Resolve duplicate names without ever replacing a previous file. O_EXCL also
// catches Unicode aliases that compare equal only on the local filesystem.
func (s *Sink) create(v entry, used map[string]bool) error {
	for n := 1; n <= MaxFiles; n++ {
		name := v.Name
		if n > 1 {
			ext := filepath.Ext(name)
			if ext == name {
				ext = ""
			}
			stem := strings.TrimSuffix(name, ext)
			suffix := fmt.Sprintf(" (%d)%s", n, ext)
			for len(stem)+len(suffix) > 255 && len(stem) > 0 {
				_, w := utf8.DecodeLastRuneInString(stem)
				stem = stem[:len(stem)-w]
			}
			name = stem + suffix
		}
		if !safeName(name) {
			return errName
		}
		key := strings.ToUpper(name)
		if used[key] {
			continue
		}
		f, err := s.root.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if errors.Is(err, os.ErrExist) {
			continue
		}
		if err != nil {
			return errWrite
		}
		info, err := f.Stat()
		if err != nil || !regular(info) {
			f.Close()
			return errWrite
		}
		used[key] = true
		v.Name = name
		s.files = append(s.files, destination{v, f, info})
		s.paths = append(s.paths, filepath.Join(s.root.Name(), name))
		return nil
	}
	return errName
}

// Begin validates the entire batch before reserving space. The receiver always
// constructs the local paths. No network-supplied path leaves this package.
func Begin(manifest []byte) (*Sink, error) {
	entries, total, err := parse(manifest)
	if err != nil {
		return nil, err
	}
	cacheMu.Lock()
	defer cacheMu.Unlock()
	base, err := openCache(true)
	if err != nil {
		return nil, errWrite
	}
	used, count, err := sweep(base)
	if err != nil || used+total > maxCache || count >= maxBatches {
		base.Close()
		return nil, errFull
	}
	var token [16]byte
	rand.Read(token[:])
	id := "xh-" + hex.EncodeToString(token[:])
	if err = base.Mkdir(id, 0700); err != nil {
		base.Close()
		return nil, errWrite
	}
	root, err := base.OpenRoot(id)
	if err != nil {
		base.Remove(id)
		base.Close()
		return nil, errWrite
	}
	s := &Sink{base: base, root: root, id: id, left: entries[0].Size}
	committed := false
	defer func() {
		if !committed {
			s.abort()
		}
	}()
	names := map[string]bool{}
	var list []entry
	for _, v := range entries {
		if err := s.create(v, names); err != nil {
			return nil, err
		}
		list = append(list, s.files[len(s.files)-1].entry)
	}
	// The receipt reserves the full size (including partial transfers). Its final
	// newline is a completion mark, appended only after every file is closed.
	record, _ := json.Marshal(list)
	if len(record) > MaxManifest {
		return nil, errLimit
	}
	s.receipt, err = root.OpenFile(receipt, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return nil, errWrite
	}
	s.receiptInfo, err = s.receipt.Stat()
	if err != nil {
		return nil, errWrite
	}
	if _, err = s.receipt.Write(append([]byte(id+"\n"), record...)); err != nil {
		return nil, errWrite
	}
	active[id] = true
	committed = true
	return s, nil
}

// advance also finalizes leading, intervening and trailing zero-length files.
func (s *Sink) advance() error {
	for s.index < len(s.files) && s.left == 0 {
		v := &s.files[s.index]
		markReceived(v.file)
		err := v.file.Close()
		v.file = nil
		if err != nil {
			s.failed = true
			return errWrite
		}
		s.index++
		if s.index < len(s.files) {
			s.left = s.files[s.index].Size
		}
	}
	return nil
}

func (s *Sink) Write(data []byte) (int, error) {
	if s.root == nil || s.failed {
		return 0, errWire
	}
	var written int
	for len(data) > 0 {
		if err := s.advance(); err != nil {
			return written, err
		}
		if s.index == len(s.files) {
			s.failed = true
			return written, errWire
		}
		n, err := s.files[s.index].file.Write(data[:min(int64(len(data)), s.left)])
		written += n
		if err != nil || n == 0 {
			s.failed = true
			return written, errWrite
		}
		data = data[n:]
		s.left -= int64(n)
	}
	return written, nil
}

// Finish publishes no partial results, even if the last entry is truncated.
func (s *Sink) Finish() ([]byte, error) {
	if s.root == nil || s.failed {
		return nil, errWire
	}
	if err := s.advance(); err != nil {
		return nil, err
	}
	if s.index != len(s.files) {
		s.failed = true
		return nil, errWire
	}
	for i, v := range s.files {
		info, err := os.Lstat(s.paths[i])
		if err != nil || !regular(info) || !os.SameFile(info, v.created) || info.Size() != v.Size {
			s.failed = true
			return nil, errWrite
		}
	}
	paths, _ := json.Marshal(s.paths)
	if len(paths) > maxPaths {
		s.failed = true
		return nil, errLimit
	}
	if _, err := s.receipt.WriteString("\n"); err != nil {
		s.failed = true
		return nil, errWrite
	}
	if err := s.receipt.Close(); err != nil {
		s.failed = true
		return nil, errWrite
	}
	cacheMu.Lock()
	defer cacheMu.Unlock()
	s.release(false)
	return paths, nil
}

// Abort is safe to defer. Never delete a replacement, a sibling or a delivered file.
func (s *Sink) Abort() {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	s.abort()
}

func (s *Sink) abort() {
	if s.root == nil {
		return
	}
	if s.receipt != nil {
		s.receipt.Close()
	}
	removeIfSame(s.root, receipt, s.receiptInfo)
	for _, v := range s.files {
		if v.file != nil {
			v.file.Close()
		}
		removeIfSame(s.root, v.Name, v.created)
	}
	s.release(true)
}

func removeIfSame(root *os.Root, name string, original os.FileInfo) bool {
	if original == nil {
		return false
	}
	info, err := root.Lstat(name)
	if err == nil && regular(info) && os.SameFile(original, info) {
		return root.Remove(name) == nil
	}
	return false
}

func (s *Sink) release(drop bool) {
	delete(active, s.id)
	s.root.Close()
	if drop {
		s.base.Remove(s.id)
	}
	s.base.Close()
	s.root = nil
	s.base = nil
}
