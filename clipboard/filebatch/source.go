// Package filebatch streams ordinary files in selection order. Paths are local
// IPC only. The authenticated peer receives a list of leaf names and sizes.
package filebatch

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	MaxFiles    = 128
	MaxBytes    = 1 << 30
	MaxManifest = 64 << 10
	maxPaths    = 1 << 20
)

var (
	errInvalid = errors.New("仅支持复制本机普通文件，不能包含文件夹、链接或特殊文件")
	errName    = errors.New("文件名不适合跨平台传输，请重命名后再复制")
	errLimit   = errors.New("一次最多同步 128 个文件，合计不超过 1 GiB")
	errRead    = errors.New("文件不可读或内容已变化，请重新复制")
	errWire    = errors.New("文件传输不完整或格式无效")
	errWrite   = errors.New("无法写入文件缓存，请检查磁盘空间和访问权限")
	errFull    = errors.New("接收文件缓存已满，请稍后重试")
)

type entry struct {
	Name string `json:"name"`
	Size int64  `json:"size"`
}

// Check both operating systems' rules regardless of the sender's platform.
// Windows devices are reserved with any extension, even on a Mac sender.
func safeName(s string) bool {
	if len(s) == 0 || len(s) > 255 || !utf8.ValidString(s) || strings.HasSuffix(s, ".") || strings.HasSuffix(s, " ") ||
		strings.ContainsAny(s, "<>:\"/\\|?*") || strings.ContainsFunc(s, unicode.IsControl) ||
		strings.EqualFold(s, receipt) {
		return false
	}
	base, _, _ := strings.Cut(strings.ToUpper(s), ".")
	base = strings.TrimRight(base, " ")
	switch base {
	case "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CLOCK$":
		return false
	}
	if strings.HasPrefix(base, "COM") || strings.HasPrefix(base, "LPT") {
		r, n := utf8.DecodeRuneInString(base[3:])
		if n == len(base)-3 && strings.ContainsRune("0123456789¹²³", r) {
			return false
		}
	}
	return true
}

func parse(raw []byte) ([]entry, int64, error) {
	if len(raw) == 0 || len(raw) > MaxManifest || !utf8.Valid(raw) {
		return nil, 0, errWire
	}
	var incoming []struct {
		Name string `json:"name"`
		Size *int64 `json:"size"`
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&incoming) != nil || decoder.Decode(new(any)) != io.EOF || len(incoming) == 0 {
		return nil, 0, errWire
	}
	if len(incoming) > MaxFiles {
		return nil, 0, errLimit
	}
	var total int64
	entries := make([]entry, 0, len(incoming))
	for _, v := range incoming {
		if v.Size == nil {
			return nil, 0, errWire
		}
		if !safeName(v.Name) {
			return nil, 0, errName
		}
		if *v.Size < 0 || *v.Size > MaxBytes-total {
			return nil, 0, errLimit
		}
		total += *v.Size
		entries = append(entries, entry{v.Name, *v.Size})
	}
	return entries, total, nil
}

type Source struct {
	tempDir  string
	paths    []string
	initial  []os.FileInfo
	manifest []byte
	index    int
	current  *os.File
	left     int64
	terminal error
}

func regular(info os.FileInfo) bool {
	return info != nil && info.Mode().IsRegular() && !reparse(info)
}

func matches(old, now os.FileInfo) bool {
	return regular(now) && os.SameFile(old, now) && old.Size() == now.Size() && old.ModTime().Equal(now.ModTime())
}

// Open accepts only local, absolute clipboard paths. All entries are
// preflighted so a mixed selection never silently transfers a partial list.
func Open(pathsJSON []byte) (*Source, error) {
	s := new(Source)
	if len(pathsJSON) > maxPaths || !utf8.Valid(pathsJSON) || json.Unmarshal(pathsJSON, &s.paths) != nil || len(s.paths) == 0 {
		return nil, errInvalid
	}
	if len(s.paths) > MaxFiles {
		return nil, errLimit
	}
	var entries []entry
	var total int64
	for _, p := range s.paths {
		if !filepath.IsAbs(p) || p != filepath.Clean(p) || !localPath(p) {
			return nil, errInvalid
		}
		name := filepath.Base(p)
		if !safeName(name) {
			return nil, errName
		}
		info, err := os.Lstat(p)
		if err != nil {
			return nil, errRead
		}
		if !regular(info) {
			return nil, errInvalid
		}
		// On Windows Lstat loads the file ID lazily. Resolve it now so a
		// replacement during negotiation cannot impersonate the original file.
		if !os.SameFile(info, info) {
			return nil, errRead
		}
		if info.Size() < 0 || info.Size() > MaxBytes-total {
			return nil, errLimit
		}
		total += info.Size()
		s.initial = append(s.initial, info)
		entries = append(entries, entry{name, info.Size()})
	}
	s.manifest, _ = json.Marshal(entries)
	if len(s.manifest) > MaxManifest {
		return nil, errLimit
	}
	return s, nil
}

func (s *Source) Manifest() []byte { return bytes.Clone(s.manifest) }

func (s *Source) Close() error {
	if s.tempDir != "" {
		defer os.RemoveAll(s.tempDir)
		s.tempDir = ""
	}
	if s.terminal == nil {
		s.terminal = errRead
	}
	if s.current != nil {
		err := s.current.Close()
		s.current = nil
		if err != nil {
			return errRead
		}
	}
	return nil
}

func (s *Source) fail() (int, error) {
	s.Close()
	return 0, errRead
}

// Read keeps only one source file open, checks the opened identity against
// preflight, and checks the whole selection once more before reporting EOF.
func (s *Source) Read(p []byte) (int, error) {
	if s.terminal != nil {
		return 0, s.terminal
	}
	if len(p) == 0 {
		return 0, nil
	}
	for s.index < len(s.paths) {
		want := s.initial[s.index]
		if s.current == nil {
			f, err := openSource(s.paths[s.index])
			if err != nil {
				return s.fail()
			}
			s.current = f
			info, err := f.Stat()
			if err != nil || !matches(want, info) {
				return s.fail()
			}
			s.left = want.Size()
		}
		if s.left > 0 {
			n, err := s.current.Read(p[:min(int64(len(p)), s.left)])
			if err != nil || n == 0 {
				return s.fail()
			}
			s.left -= int64(n)
			return n, nil
		}
		info, err := s.current.Stat()
		if err != nil || !matches(want, info) || s.current.Close() != nil {
			return s.fail()
		}
		s.current = nil
		s.index++
	}
	for i, p := range s.paths {
		info, err := os.Lstat(p)
		if err != nil || !matches(s.initial[i], info) {
			return s.fail()
		}
	}
	s.terminal = io.EOF
	return 0, io.EOF
}
