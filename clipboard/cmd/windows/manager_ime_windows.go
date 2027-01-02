package main

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"unicode/utf8"
	"unsafe"
)

// Qingjian 0.4 reads this file on idle. Its API keys and unrelated settings
// must never enter the panel, application logs, IPC or persistent backups.
type imeFlags struct {
	Enabled, Automatic, StatusBar, Correction bool
}

var imeFields = [...]struct {
	section, key string
	def          bool
}{
	{"predict", "enabled", false},
	{"predict", "automatic", true},
	{"status_bar", "enabled", false},
	{"general", "spelling_correction", true},
}

var (
	imeWrite       sync.Mutex
	imeUnavailable = errors.New("无法读取输入法设置")
	imeUnsupported = errors.New("请在输入法设置中调整此配置")
	imeChanged     = errors.New("输入法设置已变化，请刷新后重试")
	imeSaveFailed  = errors.New("无法保存输入法设置")
	imeSection     = regexp.MustCompile(`^\[([a-zA-Z0-9_-]+)\][ \t]*(#.*)?$`)
	imeSetting     = regexp.MustCompile(`^([a-zA-Z0-9_-]+)[ \t]*=[ \t]*(.+)$`)
	imeBoolean     = regexp.MustCompile(`^(true|false)[ \t]*(#.*)?$`)
)

type imeDocument struct {
	value [len(imeFields)]bool
	// Byte offset of a literal, or an insertion immediately under the table
	// header. Missing tables are appended without rewriting the original.
	start, end [len(imeFields)]int
}

func (d imeDocument) flags() imeFlags {
	return imeFlags{d.value[0], d.value[1], d.value[2], d.value[3]}
}

// Only the simple, single-line TOML written by the settings application is
// editable here. Reject complex keys, multiline strings and ambiguous tables
// rather than guessing whether a line belongs to a value or to a section.
func parseIMEDocument(data []byte) (imeDocument, error) {
	var d imeDocument
	if !utf8.Valid(data) || bytes.IndexByte(data, 0) >= 0 {
		return d, imeUnsupported
	}
	for i, field := range imeFields {
		d.value[i], d.start[i] = field.def, -1
	}
	seen := make(map[string]bool)
	section := ""
	for off := len(data) - len(bytes.TrimPrefix(data, []byte("\ufeff"))); off < len(data); {
		raw, _, more := bytes.Cut(data[off:], []byte{'\n'})
		next := off + len(raw)
		if more {
			next++
		}
		line := bytes.TrimLeft(raw, " \t")
		start := off + len(raw) - len(line)
		off = next
		line = bytes.TrimSuffix(line, []byte{'\r'})
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		if bytes.IndexByte(line, '\r') >= 0 || bytes.Contains(line, []byte("\"\"\"")) || bytes.Contains(line, []byte("'''")) {
			return d, imeUnsupported
		}
		if table := imeSection.FindSubmatch(line); table != nil {
			section = string(table[1])
			if seen[section] || seen["."+section] {
				return d, imeUnsupported
			}
			seen[section] = true
			for i, field := range imeFields {
				if field.section == section {
					d.start[i], d.end[i] = next, next
				}
			}
			continue
		}
		pair := imeSetting.FindSubmatchIndex(line)
		if pair == nil {
			return d, imeUnsupported
		}
		key := string(line[pair[2]:pair[3]])
		name := section + "." + key
		if seen[name] {
			return d, imeUnsupported
		}
		seen[name] = true
		for i, field := range imeFields {
			if section != field.section || key != field.key {
				continue
			}
			token := imeBoolean.FindSubmatch(line[pair[4]:])
			if token == nil {
				return d, imeUnsupported
			}
			d.value[i] = token[1][0] == 't'
			d.start[i] = start + pair[4]
			d.end[i] = d.start[i] + len(token[1])
		}
	}
	if len(seen) == 0 {
		return d, imeUnsupported
	}
	return d, nil
}

func editIMEFlag(data []byte, index int, oldValue, newValue bool) ([]byte, error) {
	if index < 0 || index >= len(imeFields) {
		return nil, imeUnsupported
	}
	d, err := parseIMEDocument(data)
	if err != nil {
		return nil, err
	}
	if d.value[index] != oldValue || index == 1 && !d.value[0] {
		return nil, imeChanged
	}
	if oldValue == newValue {
		return data, nil
	}
	begin, end := d.start[index], d.end[index]
	literal := strconv.FormatBool(newValue)
	if begin < 0 || begin == end {
		nl := "\n"
		if bytes.Contains(data, []byte("\r\n")) {
			nl = "\r\n"
		}
		f := imeFields[index]
		literal = f.key + " = " + literal + nl
		if begin < 0 {
			begin, end = len(data), len(data)
			literal = "[" + f.section + "]" + nl + literal
		}
		if begin > 0 && data[begin-1] != '\n' {
			literal = nl + literal
		}
	}
	out := make([]byte, 0, len(data)+len(literal))
	out = append(out, data[:begin]...)
	out = append(out, literal...)
	out = append(out, data[end:]...)
	check, err := parseIMEDocument(out)
	d.value[index] = newValue
	if err != nil || check.value != d.value {
		return nil, imeUnsupported
	}
	return out, nil
}

func imeConfigPath() string {
	root := companionRoot(0x1a) // CSIDL_APPDATA
	if root == "" || !strings.EqualFold(filepath.Clean(os.Getenv("APPDATA")), root) || !companionFile(companionPath(true)) {
		return ""
	}
	return filepath.Join(root, "Qingjian", "config.toml")
}

const imeMaxSize = 1 << 20

func imeContents(path string) ([]byte, error) {
	if !companionFile(path) {
		return nil, imeUnavailable
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, imeUnavailable
	}
	defer f.Close()
	var info syscall.ByHandleFileInformation
	if syscall.GetFileInformationByHandle(syscall.Handle(f.Fd()), &info) != nil || info.NumberOfLinks != 1 {
		return nil, imeUnavailable
	}
	b, err := io.ReadAll(io.LimitReader(f, imeMaxSize+1))
	if err != nil || len(b) > imeMaxSize {
		return nil, imeUnavailable
	}
	return b, nil
}

func readIMEFlags() (imeFlags, error) {
	b, err := imeContents(imeConfigPath())
	if err != nil {
		return imeFlags{}, err
	}
	defer clear(b)
	d, err := parseIMEDocument(b)
	if err != nil {
		return imeFlags{}, err
	}
	return d.flags(), nil
}

// The regular and legacy editors keep a cached copy. Avoid competing with
// either. The server itself can also save preferences, so recheck the entire
// original immediately before the atomic replacement.
func imeEditorBusy() bool {
	for _, name := range []string{`Local\QingjianSettings`, `Local\QingjianSettingsLegacy`} {
		h, _, err := kernel.NewProc("OpenMutexW").Call(0x100000, 0, uintptr(unsafe.Pointer(str(name))))
		if h != 0 {
			syscall.CloseHandle(syscall.Handle(h))
			return true
		}
		if err != syscall.ERROR_FILE_NOT_FOUND {
			return true
		}
	}
	return false
}

func setIMEFlag(index int, oldValue, newValue bool) error {
	imeWrite.Lock()
	defer imeWrite.Unlock()
	path := imeConfigPath()
	data, err := imeContents(path)
	if err != nil {
		return err
	}
	defer clear(data)
	updated, err := editIMEFlag(data, index, oldValue, newValue)
	if err != nil || oldValue == newValue {
		return err
	}
	defer clear(updated)
	if len(updated) > imeMaxSize {
		return imeSaveFailed
	}
	return replaceIMEFile(path, data, updated, imeEditorBusy)
}

func replaceIMEFile(path string, before, after []byte, busy func() bool) error {
	if busy() {
		return errors.New("请先关闭输入法设置窗口")
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".xinhu-ime-*.tmp")
	if err != nil {
		return imeSaveFailed
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	_, err = f.Write(after)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil || closeErr != nil {
		return imeSaveFailed
	}
	current, err := imeContents(path)
	defer clear(current)
	if err != nil || !bytes.Equal(current, before) || busy() {
		return imeChanged
	}
	// ReplaceFileW also carries over the original access control list.
	ok, _, _ := kernel.NewProc("ReplaceFileW").Call(uintptr(unsafe.Pointer(str(path))), uintptr(unsafe.Pointer(str(tmp))), 0, 0, 0, 0)
	if ok == 0 {
		return imeSaveFailed
	}
	saved, err := imeContents(path)
	defer clear(saved)
	if err != nil || !bytes.Equal(saved, after) {
		return imeChanged
	}
	return nil
}
