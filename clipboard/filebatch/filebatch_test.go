package filebatch

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func tempCache(t *testing.T) string {
	t.Helper()
	tmp := t.TempDir()
	t.Setenv("HOME", tmp)
	t.Setenv("LOCALAPPDATA", tmp)
	t.Setenv("XDG_CACHE_HOME", tmp)
	dir, err := os.UserCacheDir()
	if err != nil || !strings.HasPrefix(dir, tmp) {
		t.Fatal("not isolated", err)
	}
	return filepath.Join(dir, "XinhuClipboard", "Transfers")
}

func jsonData(t *testing.T, v any) []byte {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func put(t *testing.T, path string, data []byte) string {
	t.Helper()
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

func begin(t *testing.T, v ...entry) *Sink {
	t.Helper()
	s, err := Begin(jsonData(t, v))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Abort)
	return s
}

func finish(t *testing.T, s *Sink) []string {
	t.Helper()
	value, err := s.Finish()
	if err != nil {
		t.Fatal(err)
	}
	var dest []string
	if err := json.Unmarshal(value, &dest); err != nil {
		t.Fatal(err)
	}
	return dest
}

func assertContent(t *testing.T, path string, want []byte) {
	t.Helper()
	got, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(want, got) {
		t.Fatalf("%q: %v, got %d bytes, want %d", path, err, len(got), len(want))
	}
}

func TestFiles(t *testing.T) {
	base := tempCache(t)
	input := [][]byte{nil, []byte("🦊\nhello"), bytes.Repeat([]byte("123\x00\xff"), 1<<19), nil, []byte("same name"), nil}
	names := []string{"empty", "心狐 🦊.txt", "a.bin", "empty", "A.bin", "END"}
	var paths []string
	for i, name := range names {
		paths = append(paths, put(t, filepath.Join(t.TempDir(), name), input[i]))
	}
	src, err := Open(jsonData(t, paths))
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	if bytes.Contains(src.Manifest(), []byte(filepath.Dir(paths[0]))) || bytes.Contains(src.Manifest(), []byte("/")) {
		t.Fatal("source path leaked")
	}
	dst, err := Begin(src.Manifest())
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Abort()
	if _, err := io.CopyBuffer(dst, src, make([]byte, 32749)); err != nil {
		t.Fatal(err)
	}
	received := finish(t, dst)
	dst.Abort()
	if len(received) != len(paths) {
		t.Fatal("wrong number of output files")
	}
	for i, path := range received {
		if filepath.Dir(filepath.Dir(path)) != base {
			t.Fatal("escaped base")
		}
		assertContent(t, path, input[i])
		assertContent(t, paths[i], input[i])
		fi, err := os.Stat(path)
		if err != nil || runtime.GOOS != "windows" && fi.Mode().Perm() != 0600 {
			t.Fatal("permissions")
		}
	}
	if filepath.Base(received[1]) != names[1] || filepath.Base(received[3]) != "empty (2)" || filepath.Base(received[4]) != "A (2).bin" {
		t.Fatal(received)
	}
	if _, err := dst.Finish(); err == nil {
		t.Fatal("double finish")
	}
}

func TestInvalidManifest(t *testing.T) {
	base := tempCache(t)
	for _, s := range []string{"../escape", "..", ".", "/tmp/abs", `C:\\x`, "a.b:stream", "CON", "aux.txt", "Nul. ", "COM².ini", "lPt9", "trailing.", "trailing ", "a?b", receipt, "", "a\x00b", strings.Repeat("a", 256)} {
		if _, err := Begin(jsonData(t, []entry{{s, 0}})); err == nil {
			t.Errorf("accepted %q", s)
		}
	}
	for _, s := range []string{"[]", "null", "{}", "{", "[null]", `[{"name":"a"}]`, `[{"name":"a","size":null}]`, `[{"name":"a","size":-1}]`, `[{"name":"a","size":1,"path":"/a"}]`, `[{"name":"a","size":1}] []`, strings.Repeat("x", MaxManifest+1)} {
		if _, err := Begin([]byte(s)); err == nil {
			t.Error("accepted invalid manifest")
		}
	}
	for _, v := range [][]entry{{{"a", MaxBytes}, {"b", 1}}, {{"b", 1 << 62}}, make([]entry, MaxFiles+1)} {
		if _, err := Begin(jsonData(t, v)); err != errLimit {
			t.Errorf("limit: %v", err)
		}
	}
	if _, err := os.Stat(base); !os.IsNotExist(err) {
		t.Fatal("cache touched before validation")
	}
}

func TestAbortAndLength(t *testing.T) {
	tempCache(t)
	for _, v := range []string{"", "ab", "abcd"} {
		s := begin(t, entry{"a", 3})
		dir := s.root.Name()
		_, _ = s.Write([]byte(v))
		if paths, err := s.Finish(); err == nil || paths != nil {
			t.Fatal("wrong length published")
		}
		s.Abort()
		s.Abort()
		if _, err := os.Stat(dir); !os.IsNotExist(err) {
			t.Fatal("partial not removed")
		}
	}
	files := make([]entry, MaxFiles)
	for i := range files {
		files[i] = entry{"copy.txt", 0}
	}
	s := begin(t, files...)
	if len(finish(t, s)) != MaxFiles {
		t.Fatal("all empty")
	}
}

func TestUnsafeOrChangingSource(t *testing.T) {
	tempCache(t)
	dir := t.TempDir()
	p := put(t, filepath.Join(dir, "a.txt"), []byte("abc"))
	unsafe := []string{"relative.txt", dir, filepath.Join(dir, "absent"), dir + string(os.PathSeparator) + ".." + string(os.PathSeparator) + "file"}
	if runtime.GOOS != "windows" {
		link := filepath.Join(dir, "link.txt")
		if err := os.Symlink(p, link); err != nil {
			t.Fatal(err)
		}
		unsafe = append(unsafe, link)
	}
	for _, name := range unsafe {
		if _, err := Open(jsonData(t, []string{p, name})); err == nil || strings.Contains(err.Error(), name) {
			t.Errorf("source accepted or logged %q", name)
		}
	}
	for _, content := range []string{"a", "longer", "abc"} {
		put(t, p, []byte("abc"))
		s, err := Open(jsonData(t, []string{p}))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := io.ReadFull(s, make([]byte, 3)); err != nil {
			t.Fatal(err)
		}
		put(t, p, []byte(content))
		old := time.Now().Add(-time.Hour)
		if err := os.Chtimes(p, old, old); err != nil {
			t.Fatal(err)
		}
		if _, err := s.Read(make([]byte, 8)); err != errRead {
			t.Fatal("change undetected", err)
		}
		s.Close()
	}
}

func TestCacheBoundAndExpiry(t *testing.T) {
	base := tempCache(t)
	var transfers []*Sink
	for i := 0; i < maxCache/MaxBytes; i++ {
		transfers = append(transfers, begin(t, entry{"quota", MaxBytes}))
	}
	if _, err := Begin(jsonData(t, []entry{{"one", 1}})); err != errFull {
		t.Fatal("no upper bound", err)
	}
	for _, s := range transfers {
		s.Abort()
	}
	cache := begin(t, entry{"test", 0})
	dir := cache.root.Name()
	received := finish(t, cache)
	unknown := put(t, filepath.Join(dir, "foreign"), []byte("keep"))
	orphan := filepath.Join(base, "xh-"+strings.Repeat("a", 32))
	if err := os.Mkdir(orphan, 0700); err != nil {
		t.Fatal(err)
	}
	extra := put(t, filepath.Join(orphan, "user"), []byte("untouched"))
	Cleanup()
	assertContent(t, received[0], nil)
	old := time.Now().Add(-48 * time.Hour)
	for _, p := range []string{received[0], filepath.Join(dir, receipt)} {
		if err := os.Chtimes(p, old, old); err != nil {
			t.Fatal(err)
		}
	}
	Cleanup()
	assertContent(t, unknown, []byte("keep"))
	assertContent(t, extra, []byte("untouched"))
	if _, err := os.Stat(received[0]); !os.IsNotExist(err) {
		t.Fatal("expired still present")
	}
}

func TestCacheLinksAndReplacements(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("requires symlink privilege")
	}
	base := tempCache(t)
	s := begin(t, entry{"file", 0})
	path := s.paths[0]
	if err := os.Rename(path, path+".old"); err != nil {
		t.Fatal(err)
	}
	put(t, path, []byte("survivor"))
	if _, err := s.Finish(); err == nil {
		t.Fatal("accepted replacement")
	}
	s.Abort()
	assertContent(t, path, []byte("survivor"))
	if err := os.Rename(base, base+".old"); err != nil {
		t.Fatal(err)
	}
	outside := t.TempDir()
	if err := os.Symlink(outside, base); err != nil {
		t.Fatal(err)
	}
	if _, err := Begin(jsonData(t, []entry{{"a", 0}})); err == nil {
		t.Fatal("cache symlink accepted")
	}
	files, _ := os.ReadDir(outside)
	if len(files) > 0 {
		t.Fatal(fmt.Sprint(files))
	}
}
