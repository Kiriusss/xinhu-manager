package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	"xinhu/clipboard/link"
)

func TestCredentialStore(t *testing.T) {
	s := store(t.TempDir())
	if data, err := s.load(); err != nil || data != nil {
		t.Fatal("missing config should be unpaired")
	}
	path, err := s.path()
	if err != nil {
		t.Fatal(err)
	}
	for _, blob := range [][]byte{[]byte("first"), []byte("replacement")} {
		if err := s.save(blob); err != nil {
			t.Fatal(err)
		}
		if data, err := s.load(); err != nil || !bytes.Equal(data, blob) {
			t.Fatal("credential roundtrip failed")
		}
		for file, want := range map[string]os.FileMode{filepath.Dir(path): 0700, path: 0600} {
			if info, err := os.Stat(file); err != nil || info.Mode().Perm() != want {
				t.Fatal("incorrect credential permissions")
			}
		}
	}
	if err := os.Chmod(path, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err := s.load(); err == nil {
		t.Fatal("accepted world-readable credentials")
	}
	if err := s.save(nil); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("target", path); err != nil {
		t.Fatal(err)
	}
	if _, err := s.load(); err == nil {
		t.Fatal("followed credential symlink")
	}
}

func TestParentPipe(t *testing.T) {
	s := store(t.TempDir())
	input, send := io.Pipe()
	results, out := io.Pipe()
	defer input.Close()
	defer results.Close()
	done := make(chan struct{})
	go func() { defer close(done); serve(input, out, s) }()
	dec := json.NewDecoder(results)
	command := func(op, status string) {
		t.Helper()
		if err := json.NewEncoder(send).Encode(link.Command{Op: op}); err != nil {
			t.Fatal(err)
		}
		var ev link.Event
		if err := dec.Decode(&ev); err != nil {
			t.Fatal(err)
		}
		if ev.Event != "state" || ev.Status != status || ev.Data != nil || ev.Code != "" {
			t.Fatalf("unexpected state %q", ev.Status)
		}
	}
	command("start", "unpaired")
	command("stop", "paused")
	if err := s.save([]byte("broken config")); err != nil {
		t.Fatal(err)
	}
	command("start", "error")
	command("forget", "unpaired")
	command("start", "unpaired")
	send.Close()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("helper did not stop on EOF")
	}
}
