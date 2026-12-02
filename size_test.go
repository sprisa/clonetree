package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/charmbracelet/x/ansi"
	"github.com/sprisa/clonetree/lib/clonetree"
)

func TestSkipPrivateSize(t *testing.T) {
	parent := fixture(t)
	write(t, filepath.Join(parent, "clonetree", "snapshot.clonetree", "data"), "hello")
	t.Chdir(parent)
	for _, flag := range []string{"--size-only", "--skip-private-size"} {
		output, err := runCLI(t, "info", flag)
		if err != nil || !strings.Contains(output, "snapshot") || !strings.Contains(output, "5 B") ||
			!strings.Contains(output, "SIZE") || strings.Contains(output, "DISK USED") {
			t.Fatalf("info %s: %q, %v", flag, output, err)
		}
	}
	output, err := runCLI(t, "info")
	lines := strings.Split(strings.TrimSpace(output), "\n")
	if err != nil || len(lines) != 2 || !strings.Contains(lines[0], "DISK USED") || !strings.Contains(lines[0], "SAVED") ||
		!strings.Contains(lines[0], "FULL COPY") || !strings.HasSuffix(lines[1], "5 B") {
		t.Fatalf("info: %q, %v", output, err)
	}
	help, err := runCLI(t, "info", "--help")
	if err != nil || !strings.Contains(help, "--size-only") || !strings.Contains(help, "less CPU") {
		t.Fatalf("size-only flag help: %q, %v", help, err)
	}
}

func TestSavedPercent(t *testing.T) {
	for _, tc := range []struct {
		used, full uint64
		want       string
	}{
		{0, 0, "—"}, {0, 100, "100%"}, {1, 1000, "99.9%"}, {1, 100000, "99.9%"},
		{50, 100, "50.0%"}, {100, 100, "0%"}, {4096, 10, "0%"},
	} {
		if got := savedPercent(tc.used, tc.full); got != tc.want {
			t.Errorf("savedPercent(%d, %d) = %q, want %q", tc.used, tc.full, got, tc.want)
		}
	}
}

func TestListDoesNotMeasure(t *testing.T) {
	parent := fixture(t)
	t.Chdir(parent)
	output, err := runCLI(t, "ls")
	if err != nil || !strings.Contains(output, "No snapshots in clonetree\n") {
		t.Fatalf("empty list: %q, %v", output, err)
	}
	write(t, filepath.Join(parent, "clonetree", "beta.clonetree", "data"), "hello")
	write(t, filepath.Join(parent, "clonetree", "alpha.clonetree", "data"), "hello")
	write(t, filepath.Join(parent, "clonetree", "notes", "data"), "not a snapshot")
	locked := filepath.Join(parent, "clonetree", "beta.clonetree")
	if err := os.Chmod(locked, 0); err != nil { // Listing must not read snapshot contents.
		t.Fatal(err)
	}
	defer os.Chmod(locked, 0755)
	for _, name := range []string{"list", "ls"} {
		output, err := runCLI(t, name)
		lines := strings.Split(strings.TrimSpace(output), "\n")
		if err != nil || len(lines) != 3 || !strings.HasPrefix(lines[0], "ID") || !strings.Contains(lines[0], "PATH") ||
			!strings.HasPrefix(lines[1], "alpha") || !strings.Contains(lines[1], "clonetree/alpha.clonetree") ||
			!strings.HasPrefix(lines[2], "beta") || strings.ContainsAny(output, "\x1b") {
			t.Fatalf("%s: %q, %v", name, output, err)
		}
	}
}

func TestInfoFrameResolvesRowsIndependently(t *testing.T) {
	started := time.Now()
	private := uint64(1 << 20)
	row := func(id string, state clonetree.State, size, entries uint64, elapsed time.Duration) clonetree.SnapshotInfo {
		return clonetree.SnapshotInfo{
			Snapshot: clonetree.Snapshot{Id: id, Path: "/s/" + id},
			Measured: clonetree.Measured{State: state, Size: size, Entries: entries, ElapsedNs: uint64(elapsed)},
		}
	}
	infos := []clonetree.SnapshotInfo{
		row("done", clonetree.StateDone, 5<<30, 0, 2*time.Second),
		row("estimated", clonetree.StateMeasuring, 3<<30, 250, 19900*time.Millisecond),
		row("unknown", clonetree.StateMeasuring, 0, 1500, 19900*time.Millisecond),
		row("waiting", clonetree.StateWaiting, 0, 0, 0),
	}
	infos[0].PrivateSize = &private
	estimates := map[string]uint64{"/s/estimated": 1000}
	snapshots := []clonetree.Snapshot{infos[0].Snapshot, infos[1].Snapshot, infos[2].Snapshot, infos[3].Snapshot}
	frame := infoFrame(context.Background(), infoColumns(snapshots, true), infos, estimates, started, started.Add(19900*time.Millisecond))
	lines := strings.Split(ansi.Strip(frame.content), "\n")
	if len(lines) < 5 || !strings.Contains(lines[0], "DISK USED") ||
		!strings.Contains(lines[1], "1.0 MiB") || !strings.Contains(lines[1], "99.9%") || !strings.Contains(lines[1], "5.0 GiB") || !strings.Contains(lines[1], "✓") ||
		!strings.Contains(lines[2], " 25%") || !strings.Contains(lines[2], "3.0 GiB") || !strings.Contains(lines[2], "19.9s") ||
		strings.Contains(lines[3], "%") || !strings.Contains(lines[3], "1.5k entries") ||
		!strings.Contains(lines[4], "Waiting") {
		t.Fatalf("info frame:\n%s", strings.Join(lines, "\n"))
	}
	// Values stay right-aligned under their headers whether a row is done or running.
	column := func(line, text string) int {
		return utf8.RuneCountInString(line[:strings.LastIndex(line, text)+len(text)])
	}
	fullEnd := column(lines[0], "FULL COPY")
	for _, line := range lines[1:3] {
		if end := column(line, " GiB"); end != fullEnd {
			t.Fatalf("FULL COPY misaligned (%d, header ends at %d):\n%s", end, fullEnd, strings.Join(lines, "\n"))
		}
	}
	if !strings.Contains(lines[len(lines)-1], "Measuring 3 of 4") || frame.progress == nil {
		t.Fatalf("info footer: %q", lines[len(lines)-1])
	}
}

// snapshotSizes measures the only snapshot in dir.
func snapshotSizes(t *testing.T, dir string) clonetree.SnapshotInfo {
	t.Helper()
	infos, err := clonetree.Info(t.Context(), dir, nil, nil)
	if err != nil || len(infos) != 1 {
		t.Fatalf("info: %+v, %v", infos, err)
	}
	return infos[0]
}

func TestInfoSizeGrowsWhenOriginalChanges(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("XFS frees what a removed file used a little later")
	}
	for _, operation := range []string{"overwrite", "delete"} {
		t.Run(operation, func(t *testing.T) {
			root := fixture(t)
			requireCloning(t, root)
			if err := initProject(root); err != nil {
				t.Fatal(err)
			}
			source := filepath.Join(root, "nested", "data")
			if err := os.Mkdir(filepath.Dir(source), 0755); err != nil {
				t.Fatal(err)
			}
			data := make([]byte, 1024*1024)
			if err := os.WriteFile(source, data, 0644); err != nil {
				t.Fatal(err)
			}
			if _, err := newTree(context.Background(), root, root, "snapshot", nil); err != nil {
				t.Fatal(err)
			}
			tree := filepath.Join(root, "snapshot.clonetree")
			before := snapshotSizes(t, root)
			if before.PrivateSize == nil {
				t.Fatal("private size unavailable")
			}
			if operation == "delete" {
				if err := os.Remove(source); err != nil {
					t.Fatal(err)
				}
			} else {
				data[0] = 1
				if err := os.WriteFile(source, data, 0644); err != nil {
					t.Fatal(err)
				}
			}
			after := snapshotSizes(t, root)
			if after.PrivateSize == nil || *after.PrivateSize <= *before.PrivateSize {
				t.Fatalf("snapshot did not acquire private storage: before %+v, after %+v", before, after)
			}
			if after.Size != before.Size || read(t, filepath.Join(tree, "nested", "data"))[0] != 0 {
				t.Fatal("original change altered snapshot content or logical size")
			}
		})
	}
}

func TestEntryEstimatesRoundTrip(t *testing.T) {
	cache := t.TempDir()
	t.Setenv("HOME", cache)
	t.Setenv("XDG_CACHE_HOME", cache)
	directory := filepath.Join(cache, "snapshots")
	other := filepath.Join(cache, "elsewhere", "kept.clonetree")
	saveEstimates(filepath.Dir(other), map[string]uint64{other: 7})
	saveEstimates(directory, map[string]uint64{filepath.Join(directory, "old.clonetree"): 3})
	saveEstimates(directory, map[string]uint64{filepath.Join(directory, "new.clonetree"): 42})
	got := loadEstimates()
	want := map[string]uint64{other: 7, filepath.Join(directory, "new.clonetree"): 42}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("estimates: %v, want %v", got, want)
	}
	path, _ := estimatesPath()
	if err := os.WriteFile(path, []byte("not json"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := loadEstimates(); len(got) != 0 {
		t.Fatalf("corrupt cache: %v", got)
	}
}

func TestBytesString(t *testing.T) {
	for n, want := range map[uint64]string{
		0: "0 B", 1023: "1023 B", 1024: "1.0 KiB", 64 << 20: "64.0 MiB", 40 << 30: "40.0 GiB",
	} {
		if got := bytesString(n); got != want {
			t.Errorf("%d: %s, want %s", n, got, want)
		}
	}
}

// --dir may name the project instead of its clonetree/ folder for commands
// that read existing snapshots, as running from the project without --dir does.
func TestDirAcceptsProjectFolder(t *testing.T) {
	project := fixture(t)
	write(t, filepath.Join(project, "clonetree", "feature.clonetree", "data"), "hello")
	write(t, filepath.Join(project, "clonetree", "other.clonetree", "data"), "hi")
	t.Chdir(filepath.Join(project, "clonetree"))

	output, err := runCLI(t, "--dir", "..", "ls")
	if err != nil || !strings.Contains(output, "feature") || !strings.Contains(output, "../clonetree/feature.clonetree") {
		t.Fatalf("ls with project --dir: %q, %v", output, err)
	}
	output, err = runCLI(t, "--dir", "..", "info", "--size-only")
	if err != nil || !strings.Contains(output, "feature") || !strings.Contains(output, "5 B") {
		t.Fatalf("info with project --dir: %q, %v", output, err)
	}
	output, err = runCLI(t, "--dir", "..", "delete", "feature")
	if err != nil || !strings.Contains(output, "../clonetree/feature.clonetree") {
		t.Fatalf("delete with project --dir: %q, %v", output, err)
	}
	if _, err := os.Stat(filepath.Join(project, "clonetree", "feature.clonetree")); !os.IsNotExist(err) {
		t.Fatal("snapshot not deleted through the project folder")
	}
	if _, err := runCLI(t, "--dir", "..", "delete", "missing"); err == nil || !strings.Contains(err.Error(), "no snapshot missing in ..") {
		t.Fatalf("delete of a missing ID: %v", err)
	}

	// A snapshot directly in --dir wins over the project's clonetree/ folder.
	write(t, filepath.Join(project, "direct.clonetree", "data"), "direct")
	output, err = runCLI(t, "--dir", "..", "ls")
	if err != nil || !strings.Contains(output, "direct") || strings.Contains(output, "other") {
		t.Fatalf("ls with snapshots directly in --dir: %q, %v", output, err)
	}

	// Without snapshots anywhere, the empty state names the folder plainly.
	empty := fixture(t)
	if output, err := runCLI(t, "--dir", empty, "ls"); err != nil || !strings.Contains(output, "No snapshots in "+empty+"\n") {
		t.Fatalf("empty --dir: %q, %v", output, err)
	}
}
