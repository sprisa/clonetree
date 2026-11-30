package clonetree

import "context"

// SnapshotInfo is a snapshot and its sizes.
type SnapshotInfo struct {
	Snapshot
	Measured
}

// InfoOptions are options for Info.
type InfoOptions struct {
	// SizeOnly leaves out private sizes, which is faster.
	SizeOnly bool
	// Progress is called about 20 times a second, and at the end, from the
	// goroutine that called Info. Info waits for it to return. It can keep the
	// slice, which has every snapshot.
	Progress func([]SnapshotInfo)
}

// Info measures the snapshots that List returns, in that order. It mostly
// finishes them in order too. If measuring one fails, or ctx is done, it
// returns an error and no snapshots. Options and diagnostics can be nil.
func Info(ctx context.Context, dir string, options *InfoOptions, diagnostics *Diagnostics) ([]SnapshotInfo, error) {
	clearDiagnostics(diagnostics)
	if options == nil {
		options = new(InfoOptions)
	}
	ptr, err := measurerCreate()
	if err != nil {
		return nil, err
	}
	measurer := pointer(ptr)
	defer measurerDestroy(measurer)
	// Once there are any, they do not change.
	var snapshots []Snapshot
	infos := func() []SnapshotInfo {
		if len(snapshots) == 0 {
			snapshots = measurerFound(measurer)
		}
		infos := make([]SnapshotInfo, len(snapshots))
		for i, snapshot := range snapshots {
			infos[i] = SnapshotInfo{snapshot, measurerMeasured(measurer, uint(i))}
		}
		return infos
	}
	var report func(bool)
	if options.Progress != nil {
		report = func(last bool) {
			// Not before they have been found.
			if infos := infos(); len(infos) > 0 || last {
				options.Progress(infos)
			}
		}
	}
	err = withProgress(ctx, func(ctx context.Context) error {
		return measurerMeasure(ctx, measurer, dir, measureOptions{SizeOnly: options.SizeOnly}, diagnostics)
	}, report)
	if err != nil {
		return nil, err
	}
	return infos(), nil
}
