package winmedia

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"
)

func localDisk(path string) bool {
	if !localPath(path) {
		return false
	}
	root, err := syscall.UTF16PtrFromString(path[:3])
	if err != nil {
		return false
	}
	kind, _, _ := kernel.NewProc("GetDriveTypeW").Call(uintptr(unsafe.Pointer(root)))
	return kind == 3 || kind == 2 // fixed or removable, never a mapped share
}

// Reject junctions and other reparse points as well as symlinks. Do not
// follow paths into folders populated by incoming file transfers.
func plainPath(path string, directory bool) bool {
	if !localDisk(path) {
		return false
	}
	for ; len(path) > 3; path = filepath.Dir(path) {
		p, err := syscall.UTF16PtrFromString(path)
		if err != nil {
			return false
		}
		attr, err := syscall.GetFileAttributes(p)
		if err != nil || attr&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0 || (attr&syscall.FILE_ATTRIBUTE_DIRECTORY != 0) != directory {
			return false
		}
		directory = true
	}
	return true
}

func localDir(create bool) (string, error) {
	root, err := os.UserCacheDir()
	if err != nil || !plainPath(root, true) {
		return "", errSettings
	}
	dir := filepath.Join(root, "XinhuClipboard")
	if create {
		if err := os.Mkdir(dir, 0700); err != nil && !os.IsExist(err) {
			return "", errSettings
		}
	}
	if !plainPath(dir, true) {
		return "", errSettings
	}
	return dir, nil
}

func readSettings() (settings, error) {
	dir, err := localDir(false)
	if err != nil {
		return settings{}, err
	}
	path := filepath.Join(dir, "apps.json")
	if _, err := os.Lstat(path); os.IsNotExist(err) {
		return defaults, nil
	}
	if !plainPath(path, false) {
		return settings{}, errSettings
	}
	f, err := os.Open(path)
	if err != nil {
		return settings{}, errSettings
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, 16385))
	if err != nil || len(b) > 16384 {
		return settings{}, errSettings
	}
	return parseSettings(b)
}

func launch(ctx context.Context, path string, args ...string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if !filepath.IsAbs(path) || !interactiveDesktop() {
		return errLaunch
	}
	cmd := exec.Command(path, args...)
	cmd.Dir = filepath.Dir(path)
	if err := ctx.Err(); err != nil {
		return err
	}
	if cmd.Start() != nil {
		return errLaunch
	}
	return cmd.Process.Release()
}

// ConfigureApps is called only from the local settings UI, never via Action.
func ConfigureApps() error {
	dir, err := localDir(true)
	if err != nil {
		return err
	}
	config := filepath.Join(dir, "apps.json")
	f, err := os.OpenFile(config, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err == nil {
		enc := json.NewEncoder(f)
		enc.SetIndent("", "  ")
		e := enc.Encode(defaults)
		if f.Close() != nil || e != nil {
			return errSettings
		}
	} else if !os.IsExist(err) {
		return errSettings
	}
	if !plainPath(config, false) {
		return errSettings
	}
	sys := windowsDirectory("GetSystemDirectoryW")
	if sys == "" {
		return errSettings
	}
	return launch(context.Background(), filepath.Join(sys, "notepad.exe"), config)
}

// Detect vendor installs under Program Files when no explicit path is set.
// An explicit path never silently falls back to a different installation.
func findApp(name string, s settings) string {
	base := programFiles()
	var explicit, folder, prefix, sub string
	switch name {
	case "blender":
		explicit, folder, prefix, sub = s.Blender, "Blender Foundation", "Blender ", "blender.exe"
	case "ue":
		explicit, folder, prefix, sub = s.UE, "Epic Games", "UE_", `Engine\Binaries\Win64\UnrealEditor.exe`
	case "mmd":
		explicit = s.MMD
		if explicit == "" {
			explicit = filepath.Join(base, "MikuMikuDance", "MikuMikuDance.exe")
		}
	default:
		return ""
	}
	if explicit != "" {
		return explicit
	}
	dir := filepath.Join(base, folder)
	if !plainPath(dir, true) {
		return ""
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	for i := len(entries) - 1; i >= 0; i-- {
		e := entries[i]
		if e.IsDir() && strings.HasPrefix(e.Name(), prefix) {
			path := filepath.Join(dir, e.Name(), sub)
			if validProgram(name, path) && plainPath(path, false) {
				return path
			}
		}
	}
	return ""
}

// Action is called only after a fresh, local confirmation on the paired
// Windows desktop. The peer supplies an identifier, never a path or argument.
func Action(ctx context.Context, name string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	switch name {
	case "lock":
		if !interactiveDesktop() {
			return errors.New("当前桌面不可用")
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		ok, _, _ := user.NewProc("LockWorkStation").Call()
		if ok == 0 {
			return errors.New("Windows 锁屏请求失败")
		}
		return nil
	case "inbox":
		dir, err := localDir(true)
		if err != nil {
			return err
		}
		inbox := filepath.Join(dir, "Transfers")
		if err := os.Mkdir(inbox, 0700); err != nil && !os.IsExist(err) {
			return errSettings
		}
		root := windowsDirectory("GetWindowsDirectoryW")
		if root == "" || !plainPath(inbox, true) {
			return errSettings
		}
		return launch(ctx, filepath.Join(root, "explorer.exe"), inbox)
	case "blender", "ue", "mmd":
		s, err := readSettings()
		if err != nil {
			return err
		}
		exe := findApp(name, s)
		if !validProgram(name, exe) || !plainPath(exe, false) || !filepath.IsLocal(exe[3:]) {
			return errLaunch
		}
		return launch(ctx, exe)
	}
	return errCommand
}
