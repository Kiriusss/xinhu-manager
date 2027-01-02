package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestCompanionSchedule(t *testing.T) {
	for raw, want := range map[string]string{
		"{\"Enabled\":true,\"Url\":\"not displayed\",\"Adapter\":\"not displayed\"}": "自动检查已启用",
		"{\"Enabled\":false}":     "自动检查已暂停",
		"{\"Enabled\":\"false\"}": "",
		"{\"Enabled\":null}":      "",
		"{\"Other\":true}":        "",
		"broken":                  "",
	} {
		if got := scheduleLabel(raw); got != want {
			t.Fatalf("unexpected check status %q", got)
		}
	}
}

func TestCompanionPathGuards(t *testing.T) {
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	pid := uint32(os.Getpid())
	other := filepath.Join(filepath.Dir(self), "different", filepath.Base(self))
	if !companionProcess(pid, self) || companionProcess(pid, other) || companionProcess(0, self) {
		t.Fatal("process must match full executable path")
	}
	for _, path := range []string{"", "smooth.exe", "C:\\", "\\\\host\\share\\fake.exe", filepath.Dir(self), other} {
		if companionFile(path) {
			t.Fatalf("accepted non-local or invalid path %q", path)
		}
	}
}

// No launching, simulated input or changes to either companion.
func TestCompanionStatusReadOnly(t *testing.T) {
	apps := readCompanionApps()
	if apps.IME.Detail != "" {
		t.Fatal("input settings must stay private")
	}
	switch apps.Sync.Detail {
	case "", "自动检查已暂停", "自动检查已启用":
	default:
		t.Fatal("unexpected sync detail")
	}
	t.Logf("sync=%+v ime=%+v smooth=%v", apps.Sync, apps.IME, smoothBarRunning())
}
