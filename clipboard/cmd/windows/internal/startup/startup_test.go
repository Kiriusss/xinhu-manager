package startup

import (
	"errors"
	"strings"
	"testing"
)

const exe = `C:\Users\心 狐\AppData\Local\Programs\XinhuClipboard\XinhuClipboard.exe`
const expected = `"C:\Users\心 狐\AppData\Local\Programs\XinhuClipboard\XinhuClipboard.exe" --background`

type fakeEntry struct {
	value   string
	present bool
	err     error
	writes  int
}

func (f *fakeEntry) Read() (string, bool, error) { return f.value, f.present, f.err }
func (f *fakeEntry) Set(s string) error {
	f.value, f.present = s, true
	f.writes++
	return nil
}
func (f *fakeEntry) Remove() error {
	f.present, f.value = false, ""
	f.writes++
	return nil
}

func TestCommandAndBackground(t *testing.T) {
	if command, err := Command(exe); command != expected || err != nil {
		t.Fatalf("incorrect login command %q, %v", command, err)
	}
	for _, invalid := range []string{"", exe + "\x00", exe + `" --other`, exe + "\r", strings.Repeat("🦊", 130)} {
		if _, err := Command(invalid); !errors.Is(err, ErrPath) {
			t.Fatal("invalid path accepted")
		}
	}
	if !Background([]string{"--background"}) {
		t.Fatal("login flag not recognized")
	}
	for _, args := range [][]string{nil, {""}, {"--background", "other"}, {"-background"}, {"--foreground"}} {
		if Background(args) {
			t.Fatal("manual launch treated as background")
		}
	}
}

func TestLoginToggleRespectsRegistry(t *testing.T) {
	f := &fakeEntry{}
	if on, err := Enabled(f, expected); err != nil || on || f.writes != 0 {
		t.Fatal("an absent setting must stay off")
	}
	if err := SetEnabled(f, expected, true); err != nil || f.value != expected || f.writes != 1 {
		t.Fatal("enable failed")
	}
	f.value = strings.ToLower(expected)
	if on, err := Enabled(f, expected); err != nil || !on {
		t.Fatal("path case difference should be harmless")
	}
	if err := SetEnabled(f, expected, true); err != nil || f.writes != 1 {
		t.Fatal("unnecessary rewrite")
	}
	if err := SetEnabled(f, expected, false); err != nil || f.present || f.writes != 2 {
		t.Fatal("disable failed")
	}
	if err := SetEnabled(f, expected, false); err != nil || f.writes != 2 {
		t.Fatal("unnecessary delete")
	}
}

func TestOtherCopyAndReadFailureAreUntouched(t *testing.T) {
	for _, value := range []string{"", `"D:\Other\XinhuClipboard.exe" --background`, expected + " --other", expected + "\x00other"} {
		f := &fakeEntry{present: true, value: value}
		for _, want := range []bool{true, false} {
			if err := SetEnabled(f, expected, want); !errors.Is(err, ErrOther) || f.writes != 0 {
				t.Fatal("foreign login entry was modified")
			}
		}
	}
	f := &fakeEntry{err: errors.New("denied")}
	if err := SetEnabled(f, expected, true); !errors.Is(err, f.err) || f.writes != 0 {
		t.Fatal("changed an unreadable value")
	}
}
