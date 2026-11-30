//go:build darwin || linux

package clonefile

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0644); err != nil {
		t.Fatal(err)
	}
}

func expectFile(t *testing.T, path, want string) {
	t.Helper()
	if got, err := os.ReadFile(path); err != nil || string(got) != want {
		t.Errorf("%s: %q, %v; want %q", path, got, err, want)
	}
}

// tempDir returns a directory on a filesystem that can clone, or skips the
// test. With CLONETREE_TEST_REQUIRE set, it fails instead.
func tempDir(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	probe := filepath.Join(dir, "probe")
	write(t, probe, "probe")
	err := Clone(probe, probe+"-clone")
	if errors.Is(err, errors.ErrUnsupported) && os.Getenv("CLONETREE_TEST_REQUIRE") == "" {
		t.Skip(err)
	} else if err != nil {
		t.Fatal(err)
	}
	os.Remove(probe)
	os.Remove(probe + "-clone")
	return dir
}

func TestClone(t *testing.T) {
	dir := tempDir(t)
	src, dst := filepath.Join(dir, "src"), filepath.Join(dir, "dst")
	write(t, filepath.Join(src, "sub", "héllo"), "original")
	write(t, filepath.Join(src, "script"), "#!/bin/sh")
	when := time.Unix(1700000000, 123456789)
	for _, err := range []error{
		os.Chmod(filepath.Join(src, "script"), 0751),
		os.Chtimes(filepath.Join(src, "script"), when, when),
		os.Symlink("sub/héllo", filepath.Join(src, "link")),
	} {
		if err != nil {
			t.Fatal(err)
		}
	}

	if err := Clone(src, dst); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dst, "sub", "héllo")
	expectFile(t, file, "original")
	write(t, file, "changed")
	expectFile(t, filepath.Join(src, "sub", "héllo"), "original")
	if to, err := os.Readlink(filepath.Join(dst, "link")); err != nil || to != "sub/héllo" {
		t.Errorf("link: %q, %v", to, err)
	}

	script := filepath.Join(dir, "script")
	if err := Clone(filepath.Join(src, "script"), script); err != nil {
		t.Fatal(err)
	}
	expectFile(t, script, "#!/bin/sh")
	info, err := os.Stat(script)
	if err != nil || info.Mode() != 0751 || !info.ModTime().Equal(when) {
		t.Errorf("metadata: %v, %v", info, err)
	}
}

func TestErrors(t *testing.T) {
	dir := tempDir(t)
	path := func(name string) string { return filepath.Join(dir, name) }
	write(t, path("file"), "file")
	write(t, path("tree/file"), "file")
	if err := os.Symlink("file", path("link")); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(path("fifo"), 0644); err != nil {
		t.Fatal(err)
	}
	long := path(strings.Repeat("a", 5000))
	for _, test := range []struct {
		src, dst string
		want     error
	}{
		{path("missing"), path("new"), ErrFileNotFound},
		{path("missing"), path("new"), fs.ErrNotExist},
		{path("file"), path("no/new"), fs.ErrNotExist},
		{path("file"), path("file/new"), ErrNotDir},
		{path("file"), path("link"), ErrPathAlreadyExists},
		{path("tree"), path("file"), fs.ErrExist},
		{path("link"), path("new"), ErrUnsupportedFileType},
		{path("fifo"), path("new"), ErrUnsupportedFileType},
		{path("tree"), path("tree/new"), ErrDestinationInsideSource},
		{"", path("new"), ErrFileNotFound},
		{path("file"), "", ErrFileNotFound},
		{path("file"), path("a\x00b"), ErrBadPathName},
		{long, path("new"), ErrNameTooLong},
	} {
		if err := Clone(test.src, test.dst); !errors.Is(err, test.want) {
			t.Errorf("Clone(%.40q, %.40q): %v, want %v", test.src, test.dst, err, test.want)
		}
		if _, err := os.Lstat(path("new")); !errors.Is(err, fs.ErrNotExist) {
			t.Fatalf("created %s: %v", path("new"), err)
		}
	}
}

func TestPermission(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read anything")
	}
	dir := tempDir(t)
	src := filepath.Join(dir, "src")
	write(t, src, "secret")
	if err := os.Chmod(src, 0); err != nil {
		t.Fatal(err)
	}
	err := Clone(src, filepath.Join(dir, "dst"))
	if !errors.Is(err, ErrAccessDenied) || !errors.Is(err, fs.ErrPermission) {
		t.Error(err)
	}
}

func TestOtherFilesystem(t *testing.T) {
	dir, other := tempDir(t), os.Getenv("CLONEFILE_TEST_OTHER")
	if other == "" {
		t.Skip("CLONEFILE_TEST_OTHER is not set")
	}
	write(t, filepath.Join(dir, "file"), "file")
	err := Clone(filepath.Join(dir, "file"), filepath.Join(other, "clonefile-go"))
	if !errors.Is(err, ErrCrossDevice) {
		os.Remove(filepath.Join(other, "clonefile-go"))
		t.Fatal(err)
	}
}

// Go's garbage collector and stacks must not affect what the library uses.
func TestConcurrent(t *testing.T) {
	dir := tempDir(t)
	write(t, filepath.Join(dir, "src"), "data")
	stop := make(chan struct{})
	var collector, workers sync.WaitGroup
	collector.Go(func() {
		for {
			select {
			case <-stop:
				return
			default:
				runtime.GC()
			}
		}
	})
	for g := range 16 {
		workers.Go(func() {
			for i := range 25 {
				dst := filepath.Join(dir, fmt.Sprintf("%d-%d", g, i))
				if err := Clone(filepath.Join(dir, "src"), dst); err != nil {
					t.Error(err)
					return
				}
				expectFile(t, dst, "data")
				missing := filepath.Join(dir, fmt.Sprintf("missing-%d-%d", g, i))
				if err := Clone(missing, dst+"-new"); !errors.Is(err, fs.ErrNotExist) {
					t.Errorf("%v, want %v", err, fs.ErrNotExist)
				}
			}
		})
	}
	workers.Wait()
	close(stop)
	collector.Wait()
}
