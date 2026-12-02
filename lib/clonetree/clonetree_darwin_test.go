package clonetree

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// The other workers are busy when one fails. Stopping them must not look like
// being canceled.
func TestFailureStopsOthers(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "x.clonetree")
	for range 10 {
		var held []string
		for i := range 8 {
			for j := range 300 {
				write(t, filepath.Join(path, fmt.Sprint(i), fmt.Sprint(j)), "")
			}
			held = append(held, filepath.Join(path, fmt.Sprint(i), "150"))
		}
		flag := func(flags int) {
			for _, path := range held {
				if err := syscall.Chflags(path, flags); err != nil {
					t.Error(err)
				}
			}
		}
		flag(2) // UF_IMMUTABLE
		var d Diagnostics
		err := Delete(t.Context(), dir, "x", nil, &d)
		flag(0)
		if !errors.Is(err, ErrPermissionDenied) || filepath.Base(d.Path) != "150" || !d.LeftBehind {
			t.Errorf("%v, %+v", err, d)
		}
		if err := os.RemoveAll(path); err != nil {
			t.Fatal(err)
		}
	}
}
