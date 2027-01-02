package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestIMEFourSwitches(t *testing.T) {
	src := "\ufeff# heading\r\n[predict]  # keep\r\n\tenabled = true  # keep\r\nautomatic = false\r\napi_key = 'fake=enabled # true'\r\n[status_bar]\r\nenabled=false\r\n[general]\r\ncustom = [1, 2]\r\nspelling_correction = true"
	doc, err := parseIMEDocument([]byte(src))
	if err != nil || doc.flags() != (imeFlags{Enabled: true, Automatic: false, StatusBar: false, Correction: true}) {
		t.Fatal("unexpected flags", err)
	}
	for i, c := range []struct{ from, to string }{
		{"enabled = true", "enabled = false"},
		{"automatic = false", "automatic = true"},
		{"enabled=false", "enabled=true"},
		{"spelling_correction = true", "spelling_correction = false"},
	} {
		out, err := editIMEFlag([]byte(src), i, doc.value[i], !doc.value[i])
		if err != nil || string(out) != strings.Replace(src, c.from, c.to, 1) {
			t.Fatalf("field %d changed unrelated bytes: %v", i, err)
		}
	}
}

func TestIMEDefaultsAndInserts(t *testing.T) {
	const src = "[general]\nlearning = true\n[predict]"
	doc, err := parseIMEDocument([]byte(src))
	if err != nil || doc.flags() != (imeFlags{Automatic: true, Correction: true}) {
		t.Fatal("incorrect defaults", err)
	}
	out, err := editIMEFlag([]byte(src), 0, false, true)
	if err != nil || string(out) != src+"\nenabled = true\n" {
		t.Fatal("final header", err)
	}
	out, err = editIMEFlag(out, 1, true, false)
	if err != nil || string(out) != src+"\nautomatic = false\nenabled = true\n" {
		t.Fatal("missing option", err)
	}
	out, err = editIMEFlag([]byte(src), 2, false, true)
	if err != nil || string(out) != src+"\n[status_bar]\nenabled = true\n" {
		t.Fatal("missing table", err)
	}
	out, err = editIMEFlag([]byte("[general]\r\nlearning=false"), 3, true, false)
	if err != nil || string(out) != "[general]\r\nspelling_correction = false\r\nlearning=false" {
		t.Fatal("newline style", err)
	}
}

func TestIMERejectsAmbiguousOrChanged(t *testing.T) {
	for _, raw := range []string{"", "# empty", "[predict]\nenabled=1", "[predict]\nenabled = \"true\"", "[predict]\nenabled = false\nenabled = true", "[general]\n[general]", "x = '''\n[predict]\nenabled = false\n'''", "[predict]\n\"enabled\" = false", "predict.enabled=false", "[predict]\x00", "[predict\n"} {
		if _, err := editIMEFlag([]byte(raw), 0, false, true); err == nil {
			t.Fatal("expected rejection")
		}
	}
	for _, i := range []int{-1, 0, 1, 4} {
		if _, err := editIMEFlag([]byte("[predict]\nenabled = false\n"), i, true, false); err == nil {
			t.Fatalf("unexpected edit %d", i)
		}
	}
}

func TestIMEAtomicReplace(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "config.toml")
	before := []byte("[predict]\nenabled = true\napi_key='example'\n")
	after := []byte("[predict]\nenabled = false\napi_key='example'\n")
	if err := os.WriteFile(path, before, 0600); err != nil {
		t.Fatal(err)
	}
	ready := func() bool { return false }
	check := func(want []byte) {
		t.Helper()
		got, err := os.ReadFile(path)
		entries, listErr := os.ReadDir(dir)
		if err != nil || !bytes.Equal(want, got) || listErr != nil || len(entries) != 1 {
			t.Fatal("mismatched file or temporary remnants", err, listErr)
		}
	}
	if err := replaceIMEFile(path, before, after, func() bool { return true }); err == nil {
		t.Fatal("editor busy")
	}
	check(before)
	if err := replaceIMEFile(path, []byte("stale"), after, ready); err == nil {
		t.Fatal("overwrote a newer edit")
	}
	check(before)
	if err := replaceIMEFile(path, before, after, ready); err != nil {
		t.Fatal(err)
	}
	check(after)
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := replaceIMEFile(path, before, after, ready); err == nil {
		t.Fatal("restored a deleted file")
	}
}
