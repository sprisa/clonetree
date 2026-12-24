package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/sprisa/clonetree/lib/clonetree"
)

func TestInRoot(t *testing.T) {
	for missing, want := range map[uint64]string{
		100: "missing", 95: "missing", 94: "94% missing", 6: "6% missing", 5: "differs", 0: "differs",
	} {
		if got := inRoot(clonetree.UsageEntry{PrivateSize: 100, MissingSize: &missing}); got != want {
			t.Errorf("%d%%: %q, want %q", missing, got, want)
		}
	}
	if got := inRoot(clonetree.UsageEntry{PrivateSize: 100}); got != "" {
		t.Errorf("unknown: %q", got)
	}
}

func TestPrintUsage(t *testing.T) {
	size := func(n uint64) *uint64 { return &n }
	var output strings.Builder
	printUsage(&output, clonetree.SnapshotUsage{PrivateSize: 10 << 30, Entries: []clonetree.UsageEntry{
		{Path: "a/build", Directory: true, PrivateSize: 6 << 30, MissingSize: size(6 << 30)},
		{Path: "src", Directory: true, PrivateSize: 2 << 30, MissingSize: size(1 << 30)},
		{Path: "data.db", PrivateSize: 1 << 30, MissingSize: size(0)},
	}})
	want := " DISK USED   IN ROOT       PATH\n" +
		"   6.0 GiB   missing       a/build/\n" +
		"   2.0 GiB   50% missing   src/\n" +
		"   1.0 GiB   differs       data.db\n" +
		"   1.0 GiB                 everything else\n"
	if output.String() != want {
		t.Errorf("got:\n%s\nwant:\n%s", output.String(), want)
	}
}

func TestUsage(t *testing.T) {
	root := fixture(t)
	requireCloning(t, root)
	write(t, filepath.Join(root, "src", "main"), "main")
	t.Chdir(root)
	if _, err := runCLI(t, "new", "mine"); err != nil {
		t.Fatal(err)
	}
	snapshot := filepath.Join(root, "clonetree", "mine.clonetree")
	write(t, filepath.Join(snapshot, "build", "out"), strings.Repeat("o", 3<<20))
	write(t, filepath.Join(snapshot, "src", "main"), strings.Repeat("m", 1<<20))
	syscall.Sync()

	want := " DISK USED   IN ROOT       PATH\n" +
		"   3.0 MiB   missing       build/out\n" +
		"   1.0 MiB   differs       src/main\n"
	if output, err := runCLI(t, "usage", "mine"); err != nil || !strings.HasPrefix(output, want) {
		t.Errorf("%v:\n%s", err, output)
	}

	// Many small files, a name with a control character, and no root to compare with.
	for i := range 60 {
		write(t, filepath.Join(snapshot, "build", "small", fmt.Sprint(i)), strings.Repeat("s", 32<<10))
	}
	if err := os.Rename(filepath.Join(snapshot, "build", "out"), filepath.Join(snapshot, "build", "o\x1b[31mut")); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(root, "clonetree"), filepath.Join(root, "other")); err != nil {
		t.Fatal(err)
	}
	syscall.Sync()
	want = " DISK USED   PATH\n   3.0 MiB   build/o"
	output, err := runCLI(t, "--dir", "other", "usage", "mine")
	if err != nil || !strings.HasPrefix(output, want) || !strings.Contains(output, "   1.9 MiB   build/small/\n") ||
		strings.Contains(output, "\x1b[31m") || strings.Contains(output, "IN ROOT") {
		t.Errorf("%v:\n%q", err, output)
	}
	if output, err := runCLI(t, "usage", "gone"); err == nil || !strings.Contains(err.Error(), "no snapshot gone in clonetree") {
		t.Errorf("%v:\n%s", err, output)
	}
}
