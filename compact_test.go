package main

import (
	"context"
	"errors"
	"io"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/sprisa/clonetree/lib/clonetree"
)

func TestConfirm(t *testing.T) {
	for input, want := range map[string]struct {
		yes     bool
		details int
	}{
		"y\n": {true, 0}, "YES\n": {true, 0}, "n\n": {false, 0}, "\n": {false, 0}, "": {false, 0}, "yep\n": {false, 0},
		"d\nd\ny\n": {true, 2}, "d\n\n": {false, 1}, "d": {false, 1},
	} {
		shown := 0
		yes, err := confirm(t.Context(), io.Discard, strings.NewReader(input), "Go on?", func() { shown++ })
		if yes != want.yes || shown != want.details || err != nil {
			t.Errorf("%q: %v, %d details, %v", input, yes, shown, err)
		}
	}
	// Ctrl+C, while it waits for an answer.
	ctx, cancel := context.WithCancel(t.Context())
	r, w := io.Pipe()
	defer w.Close()
	cancel()
	if yes, err := confirm(ctx, io.Discard, r, "Go on?", nil); yes || !errors.Is(err, context.Canceled) {
		t.Errorf("%v, %v", yes, err)
	}
}

func TestPrintCompacted(t *testing.T) {
	snapshots := []clonetree.CompactedSnapshot{
		{Id: "one", Files: 1234, Size: 3 << 30, Entries: []clonetree.CompactedEntry{{Path: "a/b", Directory: true, Size: 2 << 30}, {Path: "f", Size: 1 << 29}}},
		{Id: "two", Files: 5},
	}
	var output strings.Builder
	printCompacted(&output, snapshots)
	printCompactedEntries(&output, snapshots)
	want := "WOULD FREE     FILES   ID\n" +
		"   3.0 GiB     1,234   one\n" +
		"    shared         5   two\n" +
		"\nAbout 3.0 GiB in total. Snapshots can share a file with each other, which counts for the first one\n" +
		"\none\n" +
		"   2.0 GiB   a/b/\n" +
		" 512.0 MiB   f\n" +
		" 512.0 MiB   everything else\n"
	if output.String() != want {
		t.Errorf("got:\n%s\nwant:\n%s", output.String(), want)
	}
}

func TestCompact(t *testing.T) {
	root := fixture(t)
	requireCloning(t, root)
	t.Chdir(root)
	if _, err := runCLI(t, "new", "mine"); err != nil {
		t.Fatal(err)
	}
	if output, err := runCLI(t, "compact"); err != nil || !strings.HasPrefix(output, "Nothing to free") {
		t.Fatalf("%v:\n%s", err, output)
	}
	content := strings.Repeat("same", 1<<18)
	copied := filepath.Join(root, "clonetree", "mine.clonetree", "same")
	write(t, filepath.Join(root, "same"), content)
	write(t, copied, content)
	syscall.Sync()

	want := "   1.0 MiB         1   mine\n"
	// Without a terminal, it only shows what it would do.
	for _, args := range [][]string{{"compact"}, {"compact", "--dry-run", "--yes"}, {"compact"}} {
		output, err := runCLI(t, args...)
		if err != nil || !strings.Contains(output, want) || strings.Contains(output, "Freed") {
			t.Fatalf("%v: %v:\n%s", args, err, output)
		}
	}
	if output, err := runCLI(t, "compact", "--yes", "--details"); err != nil || !strings.Contains(output, "   1.0 MiB   same\n") ||
		!strings.Contains(output, "Freed about 1.0 MiB") || !strings.Contains(output, "1 file in 1 snapshot") {
		t.Fatalf("%v:\n%s", err, output)
	}
	if output, err := runCLI(t, "compact"); err != nil || !strings.HasPrefix(output, "Nothing to free") || read(t, copied) != content {
		t.Fatalf("%v:\n%s", err, output)
	}

	write(t, filepath.Join(root, "elsewhere", "x.clonetree", "f"), content)
	if output, err := runCLI(t, "--dir", "elsewhere", "compact"); err == nil || !strings.Contains(err.Error(), "elsewhere is not a project's clonetree folder") {
		t.Errorf("%v:\n%s", err, output)
	}
}
