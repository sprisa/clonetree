//go:build darwin || linux

package clonetree

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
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

func expectMissing(t *testing.T, path string) {
	t.Helper()
	if _, err := os.Lstat(path); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("%s exists: %v", path, err)
	}
}

// project returns a project on a filesystem that can clone, or skips the test.
// With CLONETREE_TEST_REQUIRE set, it fails instead. Its files are 12 bytes in
// total, and it has 4 entries.
func project(t *testing.T) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), "project")
	write(t, filepath.Join(dir, "README"), "read me")
	write(t, filepath.Join(dir, "src", "main"), "main!")
	if err := os.Symlink("README", filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	probe := t.TempDir()
	_, err := New(t.Context(), dir, "probe", &NewOptions{Dir: probe}, nil)
	if errors.Is(err, errors.ErrUnsupported) && os.Getenv("CLONETREE_TEST_REQUIRE") == "" {
		t.Skip(err)
	} else if err != nil {
		t.Fatal(err)
	}
	return dir
}

// large adds enough files to a project to take a while. They are not in a
// directory, as macOS would clone that in one call.
func large(t *testing.T, project string, files int) {
	t.Helper()
	for i := range files {
		write(t, filepath.Join(project, fmt.Sprint("file-", i)), "x")
	}
	interval := progressInterval
	progressInterval = time.Millisecond
	t.Cleanup(func() { progressInterval = interval })
}

func TestSnapshots(t *testing.T) {
	dir := project(t)
	for _, custom := range []bool{false, true} {
		var options NewOptions
		given, snapshots := dir, filepath.Join(dir, "clonetree")
		if custom {
			snapshots = filepath.Join(t.TempDir(), "a", "b")
			given, options.Dir = snapshots, snapshots
		}
		want := make([]Snapshot, 2)
		for i, id := range []string{"one", "two"} {
			want[i] = Snapshot{Id: id, Path: filepath.Join(snapshots, id+".clonetree")}
			created, err := New(t.Context(), dir, id, &options, nil)
			if err != nil {
				t.Fatal(err)
			}
			// The project also has its clonetree directory, after the first.
			if created.Snapshot != want[i] || created.Entries != 5 || created.Size != 12 {
				t.Errorf("created %+v, want %+v with 5 entries", created, want[i])
			}
			expectFile(t, filepath.Join(created.Path, "src", "main"), "main!")
		}
		write(t, filepath.Join(want[0].Path, "README"), "changed!")
		expectFile(t, filepath.Join(dir, "README"), "read me")

		if got, err := List(given, nil); err != nil || !slices.Equal(got, want) {
			t.Errorf("listed %+v, %v; want %+v", got, err, want)
		}
		for _, sizeOnly := range []bool{false, true} {
			infos, err := Info(t.Context(), given, &InfoOptions{SizeOnly: sizeOnly}, nil)
			if err != nil || len(infos) != 2 {
				t.Fatalf("%+v, %v", infos, err)
			}
			for i, info := range infos {
				size := uint64(12)
				if i == 0 {
					size++
				}
				if info.Snapshot != want[i] || info.State != StateDone || info.Size != size ||
					info.Entries != 5 || info.ElapsedNs == 0 || (info.PrivateSize == nil) != sizeOnly {
					t.Errorf("measured %+v, want %+v with %d bytes", info, want[i], size)
				}
			}
		}
		for _, id := range []string{"one", "two"} {
			if err := Delete(t.Context(), given, id, nil, nil); err != nil {
				t.Fatal(err)
			}
		}
		if got, err := List(given, nil); err != nil || len(got) != 0 {
			t.Errorf("listed %+v, %v", got, err)
		}
		if infos, err := Info(t.Context(), given, nil, nil); err != nil || len(infos) != 0 {
			t.Errorf("measured %+v, %v", infos, err)
		}
	}
}

func TestListMany(t *testing.T) {
	if !supported(t) {
		return
	}
	dir := t.TempDir()
	var want []Snapshot
	for i := range 100 {
		id := fmt.Sprintf("%03d-%s", i, strings.Repeat("x", i))
		want = append(want, Snapshot{Id: id, Path: filepath.Join(dir, id+".clonetree")})
		if err := os.Mkdir(want[i].Path, 0755); err != nil {
			t.Fatal(err)
		}
	}
	if got, err := List(dir, nil); err != nil || !slices.Equal(got, want) {
		t.Errorf("listed %d: %+v, %v", len(got), got, err)
	}
	if got, err := List(filepath.Join(dir, "missing"), nil); err != nil || len(got) != 0 {
		t.Errorf("listed %+v, %v", got, err)
	}
}

// supported skips the test on other platforms. Unlike project, the filesystem
// does not matter.
func supported(t *testing.T) bool {
	t.Helper()
	if _, err := List(t.TempDir(), nil); errors.Is(err, errors.ErrUnsupported) {
		t.Skip(err)
		return false
	}
	return true
}

func TestErrors(t *testing.T) {
	dir := project(t)
	snapshots := filepath.Join(dir, "clonetree")
	if _, err := New(t.Context(), dir, "taken", nil, nil); err != nil {
		t.Fatal(err)
	}
	create := func(project, id string) func(*Diagnostics) error {
		return func(d *Diagnostics) error {
			_, err := New(t.Context(), project, id, nil, d)
			return err
		}
	}
	remove := func(id string) func(*Diagnostics) error {
		return func(d *Diagnostics) error { return Delete(t.Context(), dir, id, nil, d) }
	}
	list := func(dir string) func(*Diagnostics) error {
		return func(d *Diagnostics) error { _, err := List(dir, d); return err }
	}
	info := func(dir string) func(*Diagnostics) error {
		return func(d *Diagnostics) error { _, err := Info(t.Context(), dir, nil, d); return err }
	}
	file := filepath.Join(dir, "README")
	long := strings.Repeat("a", 5000)
	fifo := filepath.Join(dir, "src", "fifo")
	for _, test := range []struct {
		name string
		call func(*Diagnostics) error
		want error
		path string
	}{
		{"existing", create(dir, "taken"), fs.ErrExist, filepath.Join(snapshots, "taken.clonetree")},
		{"bad ID", create(dir, "../x"), ErrInvalidId, "../x"},
		{"empty ID", create(dir, ""), ErrInvalidId, ""},
		{"missing project", create(dir+"-no", "x"), fs.ErrNotExist, dir + "-no"},
		{"project is a file", create(file, "x"), ErrNotDir, file},
		{"empty project", create("", "x"), fs.ErrNotExist, ""},
		{"zero byte", create("a\x00b", "x"), ErrBadPathName, "a\x00b"},
		{"long path", create(long, "x"), ErrNameTooLong, long},
		{"delete missing", remove("no"), fs.ErrNotExist, filepath.Join(dir, "no.clonetree")},
		{"delete bad ID", remove("a b"), ErrInvalidId, "a b"},
		{"list a file", list(file), ErrNotDir, file},
		{"list a long path", list(long), ErrNameTooLong, long},
		{"measure a file", info(file), ErrNotDir, file},
		{"list", list(dir), nil, ""},
		{"measure", info(dir), nil, ""},
		{"FIFO", create(dir, "fails"), ErrUnsupportedFileType, fifo},
	} {
		if test.path == fifo {
			if err := syscall.Mkfifo(fifo, 0644); err != nil {
				t.Fatal(err)
			}
		}
		d := Diagnostics{Path: "from before", LeftBehind: true}
		err := test.call(&d)
		if !errors.Is(err, test.want) || d != (Diagnostics{Path: test.path}) {
			t.Errorf("%s: %v, %+v; want %v on %s", test.name, err, d, test.want, test.path)
		}
		if err := test.call(nil); !errors.Is(err, test.want) {
			t.Errorf("%s, without diagnostics: %v, want %v", test.name, err, test.want)
		}
	}
	expectMissing(t, filepath.Join(snapshots, "fails.clonetree"))
}

func TestPermission(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can read anything")
	}
	dir := project(t)
	closed := filepath.Join(dir, "src")
	if err := os.Chmod(closed, 0); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(closed, 0755)
	for name, call := range map[string]func(*Diagnostics) error{
		"new":  func(d *Diagnostics) error { _, err := New(t.Context(), dir, "x", nil, d); return err },
		"list": func(d *Diagnostics) error { _, err := List(closed, d); return err },
	} {
		var d Diagnostics
		if err := call(&d); !errors.Is(err, fs.ErrPermission) || d != (Diagnostics{Path: closed}) {
			t.Errorf("%s: %v, %+v; want %v on %s", name, err, d, fs.ErrPermission, closed)
		}
	}
	expectMissing(t, filepath.Join(dir, "clonetree", "x.clonetree"))
}

func TestProgress(t *testing.T) {
	dir := project(t)
	large(t, dir, 4000)

	var clones []Progress
	created, err := New(t.Context(), dir, "x", &NewOptions{Progress: func(p Progress) {
		if len(clones) > 0 && p.Cloned < clones[len(clones)-1].Cloned {
			t.Errorf("%+v is after %+v", p, clones[len(clones)-1])
		}
		clones = append(clones, p)
	}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	last := clones[len(clones)-1]
	if len(clones) < 2 || last.Total == nil || *last.Total != 4005 || last.Cloned != *last.Total ||
		last.ClonedSize != 4012 || last.Phase != PhaseCloning || last.Current != "" || last.Removed != 0 {
		t.Errorf("%d updates, last %+v", len(clones), last)
	}
	if created.Entries != last.Cloned || created.Size != last.ClonedSize {
		t.Errorf("%+v, want %+v", created, last)
	}

	var infos [][]SnapshotInfo
	got, err := Info(t.Context(), dir, &InfoOptions{Progress: func(i []SnapshotInfo) { infos = append(infos, i) }}, nil)
	if err != nil || len(got) != 1 || len(infos) == 0 || !reflect.DeepEqual(infos[len(infos)-1], got) {
		t.Errorf("%+v, %v; last update of %d: %+v", got, err, len(infos), infos[len(infos)-1:])
	}
	for i, info := range infos {
		if len(info) != 1 || info[0].Id != "x" || info[0].Entries > 4005 {
			t.Errorf("update %d: %+v", i, info)
		}
	}

	var removed []uint64
	if err := Delete(t.Context(), dir, "x", &DeleteOptions{Progress: func(n uint64) { removed = append(removed, n) }}, nil); err != nil {
		t.Fatal(err)
	}
	// The snapshot itself is one too.
	if len(removed) < 2 || !slices.IsSorted(removed) || removed[len(removed)-1] != 4006 {
		t.Errorf("%d updates: %v", len(removed), removed)
	}
}

func TestUsage(t *testing.T) {
	dir := project(t)
	if _, err := New(t.Context(), dir, "x", nil, nil); err != nil {
		t.Fatal(err)
	}
	other := t.TempDir()
	if _, err := New(t.Context(), dir, "x", &NewOptions{Dir: other}, nil); err != nil {
		t.Fatal(err)
	}
	for _, snapshots := range []string{filepath.Join(dir, "clonetree"), other} {
		snapshot := filepath.Join(snapshots, "x.clonetree")
		for i := range 12 {
			write(t, filepath.Join(snapshot, "out", fmt.Sprint(i)), strings.Repeat("n", 256<<10))
		}
		write(t, filepath.Join(snapshot, "README"), strings.Repeat("r", 1<<20))
	}
	syscall.Sync()

	size := func(n uint64) *uint64 { return &n }
	for given, want := range map[string][]UsageEntry{
		dir: {{"out", true, 3 << 20, size(3 << 20)}, {"README", false, 1 << 20, size(0)}},
		// It is not known where the project is.
		other: {{"out", true, 3 << 20, nil}, {"README", false, 1 << 20, nil}},
	} {
		usage, err := Usage(t.Context(), given, "x", nil)
		if err != nil || usage.PrivateSize < 4<<20 || !reflect.DeepEqual(usage.Entries, want) {
			t.Errorf("%s: %+v, %v", given, usage, err)
		}
	}
	var d Diagnostics
	if _, err := Usage(t.Context(), dir, "y", &d); !errors.Is(err, fs.ErrNotExist) || filepath.Base(d.Path) != "y.clonetree" {
		t.Errorf("%v, %+v", err, d)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := Usage(ctx, dir, "x", nil); !errors.Is(err, context.Canceled) {
		t.Error(err)
	}
}

func TestCancel(t *testing.T) {
	dir := project(t)
	large(t, dir, 6000)
	snapshot := filepath.Join(dir, "clonetree", "x.clonetree")

	// Before it starts, nothing is created.
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	d := Diagnostics{Path: "from before", LeftBehind: true}
	_, err := New(ctx, dir, "x", nil, &d)
	if err != context.Canceled || d != (Diagnostics{}) {
		t.Errorf("%v, %+v", err, d)
	}
	expectMissing(t, filepath.Dir(snapshot))
	if _, err := Info(ctx, dir, nil, nil); !errors.Is(err, context.Canceled) {
		t.Error(err)
	}
	if err := Delete(ctx, dir, "x", nil, nil); !errors.Is(err, context.Canceled) {
		t.Error(err)
	}

	// Partway through, New removes what it created.
	ctx, cancel = context.WithCancel(t.Context())
	var last Progress
	_, err = New(ctx, dir, "x", &NewOptions{Progress: func(p Progress) {
		if p.Cloned > 0 {
			cancel()
		}
		last = p
	}}, &d)
	if err != context.Canceled || d != (Diagnostics{Path: snapshot}) ||
		last.Phase != PhaseRemoving || last.Total == nil || last.Cloned >= *last.Total {
		t.Errorf("%v, %+v, after %+v", err, d, last)
	}
	// And itself. Its directories may have been created, but do not count as
	// cloned until everything in them is.
	if last.Removed <= last.Cloned || last.Removed > last.Cloned+3 {
		t.Errorf("removed %d, after cloning %d", last.Removed, last.Cloned)
	}
	expectMissing(t, snapshot)

	ctx, cancel = context.WithTimeout(t.Context(), 5*time.Millisecond)
	defer cancel()
	if _, err = New(ctx, dir, "x", nil, nil); !errors.Is(err, context.DeadlineExceeded) {
		t.Error(err)
	}
	expectMissing(t, snapshot)

	// Deleting it again removes the rest.
	if _, err := New(t.Context(), dir, "x", nil, nil); err != nil {
		t.Fatal(err)
	}
	// Info stops partway too.
	ctx, cancel = context.WithCancel(t.Context())
	infos, err := Info(ctx, dir, &InfoOptions{Progress: func(infos []SnapshotInfo) {
		if len(infos) > 0 && infos[0].Entries > 0 {
			cancel()
		}
	}}, &d)
	if err != context.Canceled || infos != nil || d.Path != filepath.Dir(snapshot) {
		t.Errorf("%v, %d, %+v", err, len(infos), d)
	}
	ctx, cancel = context.WithCancel(t.Context())
	err = Delete(ctx, dir, "x", &DeleteOptions{Progress: func(removed uint64) {
		if removed > 0 {
			cancel()
		}
	}}, &d)
	if err != context.Canceled || d != (Diagnostics{Path: snapshot, LeftBehind: true}) {
		t.Errorf("%v, %+v", err, d)
	}
	if err := Delete(t.Context(), dir, "x", nil, nil); err != nil {
		t.Error(err)
	}
	expectMissing(t, snapshot)
}

// A panic in a caller's function must not leave workers running, or anything
// that they use.
func TestProgressPanics(t *testing.T) {
	dir := project(t)
	large(t, dir, 3000)
	before := runtime.NumGoroutine()
	panics := func(f func()) {
		t.Helper()
		defer func() {
			if got := recover(); got != "from progress" {
				t.Errorf("recovered %v", got)
			}
		}()
		f()
	}
	panics(func() {
		New(t.Context(), dir, "x", &NewOptions{Progress: func(p Progress) {
			if p.Cloned > 0 {
				panic("from progress")
			}
		}}, nil)
	})
	expectMissing(t, filepath.Join(dir, "clonetree", "x.clonetree"))
	if _, err := New(t.Context(), dir, "x", nil, nil); err != nil {
		t.Fatal(err)
	}
	panics(func() {
		Info(t.Context(), dir, &InfoOptions{Progress: func([]SnapshotInfo) { panic("from progress") }}, nil)
	})
	panics(func() {
		Delete(t.Context(), dir, "x", &DeleteOptions{Progress: func(uint64) { panic("from progress") }}, nil)
	})
	for range 100 {
		if runtime.NumGoroutine() <= before {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Errorf("%d goroutines, from %d", runtime.NumGoroutine(), before)
}

// A panic in Zig must reach the caller, rather than end the program.
func TestZigPanics(t *testing.T) {
	for _, report := range []func(bool){nil, func(bool) {}} {
		func() {
			defer func() {
				if got := recover(); got != "from Zig" {
					t.Errorf("recovered %v", got)
				}
			}()
			withProgress(t.Context(), func(context.Context) error { panic("from Zig") }, report)
		}()
	}
}

// Go's garbage collector and stacks must not affect what the library uses.
func TestConcurrent(t *testing.T) {
	dir := project(t)
	large(t, dir, 50)
	// So that they do not count each other's.
	store := t.TempDir()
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
	for g := range 8 {
		workers.Go(func() {
			own := filepath.Join(store, fmt.Sprint(g))
			for i := range 4 {
				id := fmt.Sprintf("%d-%d", g, i)
				created, err := New(t.Context(), dir, id, &NewOptions{Dir: own, Progress: func(Progress) {}}, nil)
				if err != nil || created.Entries != 54 || created.Id != id {
					t.Errorf("created %+v, %v", created, err)
					return
				}
				infos, err := Info(t.Context(), own, &InfoOptions{Progress: func([]SnapshotInfo) {}}, nil)
				if err != nil || len(infos) != 1 || infos[0].Id != id || infos[0].Entries != 54 {
					t.Errorf("measured %+v, %v", infos, err)
				}
				if err := Delete(t.Context(), own, id, &DeleteOptions{Progress: func(uint64) {}}, nil); err != nil {
					t.Error(err)
				}
				var failed [3]Diagnostics
				missing := filepath.Join(own, id+".clonetree")
				long := strings.Repeat(id, 2000)
				_, newErr := New(t.Context(), missing, id, nil, &failed[0])
				deleteErr := Delete(t.Context(), own, id, nil, &failed[1])
				_, listErr := List(long, &failed[2])
				if !errors.Is(newErr, fs.ErrNotExist) || !errors.Is(deleteErr, fs.ErrNotExist) || !errors.Is(listErr, ErrNameTooLong) ||
					failed != [3]Diagnostics{{Path: missing}, {Path: missing}, {Path: long}} {
					t.Errorf("%v, %v, %v: %+v", newErr, deleteErr, listErr, failed)
				}
			}
		})
	}
	workers.Wait()
	close(stop)
	collector.Wait()
}
