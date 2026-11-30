package clonetree

import "context"

// DeleteOptions are options for Delete.
type DeleteOptions struct {
	// Progress is called about 20 times a second, and at the end, with how
	// many files, directories and others were removed, from the goroutine that
	// called Delete. Delete waits for it to return.
	Progress func(removed uint64)
}

// Delete deletes the snapshot with this ID, and any changes in it. It can be in
// dir or in its clonetree directory. Options and diagnostics can be nil.
//
// If it fails, or ctx is done, it can have removed part of it. Deleting it
// again removes the rest.
func Delete(ctx context.Context, dir, id string, options *DeleteOptions, diagnostics *Diagnostics) error {
	clearDiagnostics(diagnostics)
	ptr, err := removerCreate()
	if err != nil {
		return err
	}
	remover := pointer(ptr)
	defer removerDestroy(remover)
	var report func(bool)
	if options != nil && options.Progress != nil {
		report = func(bool) { options.Progress(removerProgress(remover)) }
	}
	return withProgress(ctx, func(ctx context.Context) error {
		return removerDelete(ctx, remover, dir, id, diagnostics)
	}, report)
}
