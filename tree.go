package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/sprisa/clonetree/lib/clonetree"
)

const treeSuffix = ".clonetree"
const ignorePattern = "*" + treeSuffix + "/"

func validID(id string) bool {
	if id == "" {
		return false
	}
	for i := range len(id) {
		c := id[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {
			continue
		}
		if i == 0 || c != '-' && c != '_' {
			return false
		}
	}
	return true
}

func initProject(root string) error {
	path := filepath.Join(root, ".gitignore")
	if info, err := os.Lstat(path); err == nil && !info.Mode().IsRegular() {
		return errors.New(".gitignore must be a regular file")
	} else if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	data, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	for line := range strings.SplitSeq(string(data), "\n") {
		if strings.TrimSuffix(line, "\r") == ignorePattern {
			return nil
		}
	}
	if len(data) != 0 && data[len(data)-1] != '\n' {
		data = append(data, '\n')
	}
	return os.WriteFile(path, append(data, []byte(ignorePattern+"\n")...), 0644)
}

type cloneResult struct {
	Logical uint64
	Added   *uint64
	Elapsed time.Duration
}

// newTree clones root, except snapshots, to the snapshot id in directory. If
// report is not nil, it shows progress. If it fails or ctx is done, it removes
// what it created first.
func newTree(ctx context.Context, root, directory, id string, report *progress) (cloneResult, error) {
	options := &clonetree.NewOptions{Dir: directory}
	if report != nil {
		options.Progress = report.update
	}
	var d clonetree.Diagnostics
	started := time.Now()
	created, err := clonetree.New(ctx, root, id, options, &d)
	if err != nil {
		if errors.Is(err, ctx.Err()) && d.LeftBehind {
			return cloneResult{}, fmt.Errorf("%w; part of the snapshot remains, which clonetree delete %s removes", err, id)
		}
		return cloneResult{}, describe(err, &d, id)
	}
	return cloneResult{Logical: created.Size, Added: created.AddedSize, Elapsed: time.Since(started)}, nil
}

// deleteTree removes the snapshot id from root. removed, if not nil, counts
// entries as they are deleted. Cancelling ctx stops partway.
func deleteTree(ctx context.Context, root, id string, removed *atomic.Uint64) error {
	var options *clonetree.DeleteOptions
	if removed != nil {
		options = &clonetree.DeleteOptions{Progress: removed.Store}
	}
	var d clonetree.Diagnostics
	return describe(clonetree.Delete(ctx, root, id, options, &d), &d, id)
}

// libraryError is an error from package clonetree, as a message.
type libraryError struct {
	path, text string
	err        error
}

func (e *libraryError) Error() string {
	if e.path == "" {
		return e.text
	}
	return displayPath(e.path) + ": " + e.text
}

func (e *libraryError) Unwrap() error { return e.err }

// describe explains an error from package clonetree, with the path from its
// diagnostics, for the snapshot id. errors.Is still finds the original. Other
// errors, such as the context's, are returned as they are.
func describe(err error, d *clonetree.Diagnostics, id string) error {
	var name clonetree.Error
	if !errors.As(err, &name) {
		return err
	}
	if name == clonetree.ErrInvalidId {
		return &libraryError{text: "ID must start with a letter or digit and contain only letters, digits, hyphens or underscores", err: err}
	}
	e := &libraryError{path: d.Path, text: errorText(name), err: err}
	if d.LeftBehind {
		e.text += "; part of the snapshot remains, which clonetree delete " + id + " removes"
	}
	return e
}

func errorText(name clonetree.Error) string {
	switch name {
	case clonetree.ErrAccessDenied, clonetree.ErrPermissionDenied:
		return "permission denied"
	case clonetree.ErrFileNotFound:
		return "no such file or directory"
	case clonetree.ErrPathAlreadyExists:
		return "already exists"
	case clonetree.ErrNotDir:
		return "not a directory"
	case clonetree.ErrIsDir:
		return "is a directory"
	case clonetree.ErrNameTooLong:
		return "path too long"
	case clonetree.ErrBadPathName:
		return "invalid path"
	case clonetree.ErrUnsupportedFileType:
		return "unsupported file type: only files, directories and symlinks can be cloned"
	case clonetree.ErrOperationUnsupported:
		return "this filesystem cannot clone files (needs APFS, or XFS or Btrfs with reflinks)"
	case clonetree.ErrCrossDevice:
		return "on another filesystem: snapshots must be on the project's filesystem"
	case clonetree.ErrNoSpaceLeft:
		return "no space left on device"
	case clonetree.ErrDiskQuota:
		return "disk quota exceeded"
	case clonetree.ErrReadOnlyFileSystem:
		return "read-only file system"
	case clonetree.ErrSymLinkLoop:
		return "too many levels of symbolic links"
	}
	// Such as "ProcessFdQuotaExceeded", as "process fd quota exceeded".
	var b strings.Builder
	for i, r := range string(name) {
		if i > 0 && unicode.IsUpper(r) {
			b.WriteByte(' ')
		}
		b.WriteRune(unicode.ToLower(r))
	}
	return b.String()
}
