package main

import (
	"bytes"
	"os"
	"testing"
	"unsafe"
)

// Run on a Windows host. Neither test accesses the actual pairing directory
// or the system clipboard.
func TestLocalPreferencesAndPairing(t *testing.T) {
	s := store(t.TempDir())
	p, err := s.readPrefs()
	if err != nil || p.Paused || !p.Text || !p.Images || !p.Files {
		t.Fatal("incorrect first-run settings", err)
	}
	if err := s.write(prefsFile, []byte(`{"paused":true,"text":true,"images":false}`)); err != nil {
		t.Fatal(err)
	}
	if old, err := s.readPrefs(); err != nil || !old.Paused || old.Images || !old.Files || !old.Text {
		t.Fatal("lost legacy settings", err)
	}
	p.SideChord = true
	p.EdgeSwitch = true
	p.MotionHz = 250
	p.WheelPercent = 150
	p.Shortcut = "f13"
	p.Paused = true
	p.Files = false
	p.Images = false
	if err = s.writePrefs(p); err != nil {
		t.Fatal(err)
	}
	if got, err := s.readPrefs(); err != nil || got != p {
		t.Fatal("settings round trip failed", err)
	}
	record := []byte("synthetic-pair-data-for-dpapi-test")
	if err = s.save(record); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(s.path(pairFile))
	if err != nil || bytes.Contains(raw, record) {
		t.Fatal("missing or exposed pairing data", err)
	}
	if got, err := s.load(); err != nil || !bytes.Equal(record, got) {
		t.Fatal("DPAPI round trip failed", err)
	}
	if err := s.save(nil); err != nil {
		t.Fatal(err)
	}
	if got, err := s.load(); err != nil || got != nil {
		t.Fatal("record not removed", err)
	}
}

func TestWindowsABI(t *testing.T) {
	if unsafe.Sizeof(windowClass{}) != 80 || unsafe.Sizeof(notifyIcon{}) != 976 || unsafe.Sizeof(msg{}) != 48 || unsafe.Sizeof(blob{}) != 16 {
		t.Fatal("unexpected 64-bit Win32 structure layout")
	}
}

func TestEdgeAndSideActivationOptIn(t *testing.T) {
	s := store(t.TempDir())
	for _, legacy := range []string{"", `{"edge":"right","shortcut":"f8"}`, `{"edge":"right","disableSideChord":true}`} {
		if legacy != "" {
			if err := s.write(prefsFile, []byte(legacy)); err != nil {
				t.Fatal(err)
			}
		}
		p, err := s.readPrefs()
		if err != nil || p.EdgeSwitch || p.SideChord || lookupShortcut(p.Shortcut).name != "f8" {
			t.Fatal("implicit edge or mouse binding", p, err)
		}
		p.Shortcut = "ctrl-alt-shift-f9"
		for _, edge := range []bool{true, false} {
			p.EdgeSwitch = edge
			if err := s.writePrefs(p); err != nil {
				t.Fatal(err)
			}
			if again, err := s.readPrefs(); err != nil || again != p {
				t.Fatal("lost independent mouse settings", err)
			}
		}
	}
}
