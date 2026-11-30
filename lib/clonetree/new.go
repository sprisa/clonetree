package clonetree

import (
	"context"
	"path/filepath"
)

// NewOptions are options for New.
type NewOptions struct {
	// Dir is the directory to create the snapshot in, if not the project's
	// clonetree directory.
	Dir string
	// Progress is called about 20 times a second, and at the end, from the
	// goroutine that called New. New waits for it to return.
	Progress func(Progress)
}

// Created is a new snapshot.
type Created struct {
	Snapshot
	// Entries is how many files, directories and symlinks are in it.
	Entries uint64
	// Size is the size of its files.
	Size uint64
	// AddedSize is how much less free space there is than before, or nil if
	// that is not known. It is only an estimate, as it includes what
	// everything else did meanwhile.
	AddedSize *uint64
}

// New clones everything in project, except snapshots, to a new one with this
// ID. It creates the directory that it goes in if necessary. Options and
// diagnostics can be nil.
//
// If it fails, or ctx is done, it removes the new snapshot before it returns.
func New(ctx context.Context, project, id string, options *NewOptions, diagnostics *Diagnostics) (Created, error) {
	clearDiagnostics(diagnostics)
	if options == nil {
		options = new(NewOptions)
	}
	dir := filepath.Join(project, "clonetree")
	create := createOptions{Count: options.Progress != nil}
	if options.Dir != "" {
		dir = options.Dir
		create.Dir = &dir
	}
	ptr, err := creatorCreate()
	if err != nil {
		return Created{}, err
	}
	creator := pointer(ptr)
	defer creatorDestroy(creator)
	progress := func() Progress {
		return creatorProgress(creator, make([]byte, 256)) // The longest name is shorter.
	}
	var report func(bool)
	if options.Progress != nil {
		report = func(bool) { options.Progress(progress()) }
	}
	err = withProgress(ctx, func(ctx context.Context) error {
		return creatorClone(ctx, creator, project, id, create, diagnostics)
	}, report)
	if err != nil {
		return Created{}, err
	}
	last := progress()
	return Created{
		Snapshot:  Snapshot{Id: id, Path: filepath.Join(dir, id+".clonetree")},
		Entries:   last.Cloned,
		Size:      last.ClonedSize,
		AddedSize: last.AddedSize,
	}, nil
}
