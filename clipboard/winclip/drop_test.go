package winclip

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"unicode/utf16"
)

func allowLocal(s string) bool { return s[0] != 'Z' }

// Build independent samples using a non-default pFiles offset and alignment
// padding after the terminator, as an HGLOBAL allocator can return.
func hdrop(paths ...string) []byte {
	b := make([]byte, 24)
	le.PutUint32(b, 24)
	le.PutUint32(b[16:], 1)
	for _, p := range paths {
		for _, unit := range utf16.Encode([]rune(p)) {
			b = le.AppendUint16(b, unit)
		}
		b = le.AppendUint16(b, 0)
	}
	return le.AppendUint16(b, 0)
}

func TestWideFileDrop(t *testing.T) {
	paths := []string{`C:\Users\心 狐\Work\草稿.txt`, `D:\共享\🦊.pdf`, `D:\folder\empty`}
	wire, _ := json.Marshal(paths)
	drop, err := windowsDrop(wire, allowLocal)
	if err != nil {
		t.Fatal(err)
	}
	if len(drop) < 24 || le.Uint32(drop) != 20 || le.Uint32(drop[16:]) != 1 ||
		!bytes.Equal(drop[20:], hdrop(paths...)[24:]) {
		t.Fatal("unexpected DROPFILES layout")
	}
	for _, sample := range [][]byte{drop, hdrop(paths...), append(hdrop(paths...), 1, 2, 3)} {
		if !bytes.Equal(dropPaths(sample, allowLocal), wire) {
			t.Fatal("Unicode path roundtrip failed")
		}
	}
	for _, effect := range []uint32{0, 1, 2, 3, 4, 5, 6, 0x80000001} {
		if copyEffect(le.AppendUint32(nil, effect)) != (effect == 1 || effect == 5) {
			t.Fatal("unsafe drop effect", effect)
		}
	}
	if copyEffect([]byte{1}) {
		t.Fatal("short effect")
	}
}

func TestMalformedFileDrop(t *testing.T) {
	base := hdrop(`C:\work\a`)
	for i := 0; i < len(base); i++ {
		if dropPaths(base[:i], allowLocal) != nil {
			t.Fatalf("truncated drop accepted at %d", i)
		}
	}
	for _, offset := range []uint32{0, 16, 19, 21, 25, 0xffffffff} {
		b := bytes.Clone(base)
		le.PutUint32(b, offset)
		if dropPaths(b, allowLocal) != nil {
			t.Fatal("bad offset accepted", offset)
		}
	}
	for _, u := range []uint16{0xd800, 0xdfff} {
		b := bytes.Clone(base)
		le.PutUint16(b[len(b)-6:], u)
		if dropPaths(b, allowLocal) != nil {
			t.Fatal("unpaired surrogate accepted")
		}
	}
	le.PutUint32(base[16:], 0)
	if dropPaths(base, allowLocal) != nil {
		t.Fatal("ANSI file drop decoded as Unicode")
	}
	for _, s := range []string{"", "null", "[]", "{}", "[false]", "\xff", strings.Repeat(" ", maxPathBytes+1)} {
		if _, err := windowsDrop([]byte(s), allowLocal); err == nil {
			t.Fatal("accepted malformed path JSON")
		}
	}
}

func TestFileDropPolicy(t *testing.T) {
	for _, bad := range []string{`a`, `X:`, `C:\`, `x:/one`, `2:\no`, `C:\doc\folder\..\x`, `C:\work\a.`, `C:\a \b`,
		`C:\doc:secret`, `C:\a?b`, `C:\a/b`, `Z:\mapped`, `\\server\file`, `\\?\C:\file`, `\\.\pipe\x`,
		"C:\\work\\a\nb", `C:\` + strings.Repeat("a", maxPathUnits)} {
		mixed := []string{`C:\ok.txt`, bad}
		d, _ := json.Marshal(mixed)
		if _, err := windowsDrop(d, allowLocal); err == nil || dropPaths(hdrop(mixed...), allowLocal) != nil {
			t.Fatalf("unsafe batch accepted %.20q", bad)
		}
	}
	paths := make([]string, maxPaths+1)
	for i := range paths {
		paths[i] = `C:\a`
	}
	wire, _ := json.Marshal(paths)
	if _, err := windowsDrop(wire, allowLocal); err == nil || dropPaths(hdrop(paths...), allowLocal) != nil {
		t.Fatal("too many files")
	}
	wire, _ = json.Marshal(paths[:maxPaths])
	if _, err := windowsDrop(wire, allowLocal); err != nil || !bytes.Equal(wire, dropPaths(hdrop(paths[:maxPaths]...), allowLocal)) {
		t.Fatal("maximum batch rejected")
	}
	if dropPaths(make([]byte, maxPathBytes+1), allowLocal) != nil {
		t.Fatal("unbounded allocation")
	}
}
