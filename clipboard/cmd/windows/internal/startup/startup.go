// Package startup manages only the current executable's login entry. The MSI
// owns first-install defaults; starting the program never turns it back on.
package startup

import (
	"errors"
	"strings"
	"unicode/utf16"
)

const background = "--background"

var (
	ErrOther = errors.New("登录启动项已由其他版本使用")
	ErrPath  = errors.New("程序路径无效或过长")
)

func Background(args []string) bool {
	return len(args) == 1 && args[0] == background
}

func Command(exe string) (string, error) {
	// Windows Run commands are limited to 260 characters. Quote even paths
	// without spaces, matching the canonical command produced by the MSI.
	cmd := `"` + exe + `" ` + background
	if exe == "" || strings.ContainsAny(exe, "\"\x00\r\n") || len(utf16.Encode([]rune(cmd))) > 260 {
		return "", ErrPath
	}
	return cmd, nil
}

type Entry interface {
	Read() (value string, present bool, err error)
	Set(value string) error
	Remove() error
}

func Enabled(entry Entry, command string) (bool, error) {
	value, present, err := entry.Read()
	if err != nil || !present {
		return false, err
	}
	if !strings.EqualFold(value, command) {
		return false, ErrOther
	}
	return true, nil
}

// Re-read the actual value on every click. A portable copy must not rewrite
// or remove a different installation's login command, even after a UI refresh.
func SetEnabled(entry Entry, command string, want bool) error {
	on, err := Enabled(entry, command)
	if err != nil || on == want {
		return err
	}
	if want {
		return entry.Set(command)
	}
	return entry.Remove()
}
