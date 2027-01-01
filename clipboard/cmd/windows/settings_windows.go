package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"unsafe"
)

const (
	pairFile  = "pair.dpapi"
	prefsFile = "settings.json"
)

type preferences struct {
	MediaKey     bool   `json:"mediaKey,omitempty"`
	EdgeSwitch   bool   `json:"edgeSwitch,omitempty"`
	SideChord    bool   `json:"sideChord,omitempty"`
	MotionHz     int    `json:"motionHz,omitempty"`
	WheelPercent int    `json:"wheelPercent,omitempty"`
	Shortcut     string `json:"shortcut,omitempty"`
	DuplexPair   string `json:"duplexPair,omitempty"`
	Edge         string `json:"edge,omitempty"`
	Display      string `json:"display,omitempty"`
	Paused       bool   `json:"paused"`
	Text         bool   `json:"text"`
	Images       bool   `json:"images"`
	Files        bool   `json:"files"`
}

type store string

func openStore() (store, error) {
	dir := os.Getenv("LOCALAPPDATA")
	if !filepath.IsAbs(dir) {
		return "", errors.New("找不到本机用户数据目录")
	}
	dir = filepath.Join(dir, "XinhuClipboard")
	return store(dir), os.MkdirAll(dir, 0700)
}

func (s store) path(name string) string { return filepath.Join(string(s), name) }

func (s store) readPrefs() (preferences, error) {
	p := preferences{Text: true, Images: true, Files: true}
	data, err := os.ReadFile(s.path(prefsFile))
	if errors.Is(err, os.ErrNotExist) {
		return p, nil
	}
	if err == nil {
		err = json.Unmarshal(data, &p)
	}
	return p, err
}

func (s store) writePrefs(p preferences) error {
	data, err := json.Marshal(p)
	if err != nil {
		return err
	}
	return s.write(prefsFile, data)
}

func (s store) write(name string, data []byte) error {
	f, err := os.CreateTemp(string(s), ".new-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), s.path(name))
}

type blob struct {
	length uint32
	ptr    *byte
}

var (
	crypt32   = systemDLL("crypt32.dll")
	protect   = crypt32.NewProc("CryptProtectData")
	unprotect = crypt32.NewProc("CryptUnprotectData")
)

// Without CRYPTPROTECT_LOCAL_MACHINE only the current user can decrypt the
// pairing record. No plaintext key material is ever written to disk.
func dpapi(op *syscall.LazyProc, data []byte) ([]byte, error) {
	const forbidUI = 1
	if len(data) == 0 || len(data) > 1024*1024 {
		return nil, errors.New("配对记录异常")
	}
	in := blob{uint32(len(data)), &data[0]}
	var out blob
	ok, _, err := op.Call(uintptr(unsafe.Pointer(&in)), 0, 0, 0, 0, forbidUI, uintptr(unsafe.Pointer(&out)))
	runtime.KeepAlive(data)
	if ok == 0 {
		return nil, err
	}
	defer syscall.LocalFree(syscall.Handle(unsafe.Pointer(out.ptr)))
	if out.ptr == nil || out.length == 0 {
		return nil, errors.New("配对记录为空")
	}
	raw := unsafe.Slice(out.ptr, out.length)
	defer clear(raw)
	return append([]byte(nil), raw...), nil
}

func (s store) load() ([]byte, error) {
	data, err := os.ReadFile(s.path(pairFile))
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return dpapi(unprotect, data)
}

func (s store) save(data []byte) error {
	if data == nil {
		err := os.Remove(s.path(pairFile))
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	encrypted, err := dpapi(protect, data)
	if err != nil {
		return err
	}
	return s.write(pairFile, encrypted)
}
