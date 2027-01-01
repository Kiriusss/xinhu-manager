package filebatch

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestFolderDropBoundaries(t *testing.T) {
	dir := t.TempDir()
	root := filepath.Join(dir, "models")
	if e := os.MkdirAll(filepath.Join(root, "中文", "empty"), 0700); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile(filepath.Join(root, "中文", "test.txt"), []byte("abc"), 0600); e != nil {
		t.Fatal(e)
	}
	paths, _ := json.Marshal([]string{root})
	if _, err := Open(paths); err == nil {
		t.Fatal("clipboard must not implicitly recurse")
	}
	src, err := PrepareDrop(context.Background(), paths)
	if err != nil {
		t.Fatal(err)
	}
	name := src.tempDir
	b, err := io.ReadAll(src)
	if err != nil {
		t.Fatal(err)
	}
	src.Close()
	if _, err = os.Stat(name); !os.IsNotExist(err) {
		t.Fatal("temporary folder not removed")
	}
	r, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil {
		t.Fatal(err)
	}
	if len(r.File) != 4 {
		t.Fatal("missing entries")
	}
	for i, f := range r.File {
		if !filepath.IsLocal(filepath.FromSlash(f.Name)) {
			t.Fatal("unsafe name")
		}
		if i == 3 {
			if f.Name != "models/中文/test.txt" {
				t.Fatal("path")
			}
			g, err := f.Open()
			if err != nil {
				t.Fatal(err)
			}
			x, err := io.ReadAll(g)
			g.Close()
			if err != nil || string(x) != "abc" {
				t.Fatal("bad contents")
			}
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err = PrepareDrop(ctx, paths); err == nil {
		t.Fatal("cancellation ignored")
	}
	if os.Symlink(dir, filepath.Join(root, "shortcut")) == nil {
		if _, err = PrepareDrop(context.Background(), paths); err == nil {
			t.Fatal("accepted symlink")
		}
	}
}
