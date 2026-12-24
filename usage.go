package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"math"
	"path/filepath"
	"slices"
	"time"

	"github.com/sprisa/clonetree/lib/clonetree"
	"github.com/urfave/cli/v3"
)

// showUsage shows where the disk space that only one snapshot uses is.
func showUsage(ctx context.Context, cmd *cli.Command) error {
	if err := arguments(cmd, 1); err != nil {
		return err
	}
	directory, err := snapshotDirectory(cmd)
	if err != nil {
		return err
	}
	id, started := cmd.Args().First(), time.Now()
	view := startLive(ctx, cmd.Root().ErrWriter, cmd.Bool("no-progress"), func(now time.Time, _ int) liveFrame {
		return liveFrame{content: spinnerFrame(started, now) + " " + styleBold.Render("Measuring ") +
			styleMuted.Render(safeText(id)) + dot + styleMuted.Render(stopwatch(now.Sub(started)))}
	})
	var d clonetree.Diagnostics
	usage, err := clonetree.Usage(ctx, directory, id, &d)
	view.stop()
	if errors.Is(err, fs.ErrNotExist) && filepath.Base(d.Path) == id+treeSuffix {
		return fmt.Errorf("no snapshot %s in %s (see clonetree ls)", id, cmd.String("dir"))
	}
	if err != nil {
		return describe(err, &d, "")
	}

	w := cmd.Root().Writer
	if len(usage.Entries) > 0 {
		printUsage(w, usage)
	}
	if isTerminalWriter(w) || len(usage.Entries) == 0 {
		printf(w, "\n%s\n", styleMuted.Render(bytesString(usage.PrivateSize)+" used only by "+id+" · measured in "+stopwatch(time.Since(started))))
	}
	return nil
}

func printUsage(w io.Writer, usage clonetree.SnapshotUsage) {
	columns := []column{{title: "DISK USED", width: sizeWidth, right: true}, {title: "PATH"}}
	compared := usage.Entries[0].MissingSize != nil
	row := func(size, root, path string) {
		cells := []string{size, path}
		if compared {
			cells = slices.Insert(cells, 1, styleMuted.Render(root))
		}
		printf(w, "%s\n", tableRow(columns, cells...))
	}
	if compared {
		columns = slices.Insert(columns, 1, column{title: "IN ROOT", width: len("99% missing")})
	}
	printf(w, "%s\n", tableHeader(columns))
	rest := usage.PrivateSize
	for _, entry := range usage.Entries {
		rest -= min(rest, entry.PrivateSize)
		path := safeText(entry.Path)
		if entry.Directory {
			path += "/"
		}
		row(bytesString(entry.PrivateSize), inRoot(entry), path)
	}
	if rest > 0 {
		row(styleMuted.Render(bytesString(rest)), "", styleMuted.Render("everything else"))
	}
}

// inRoot says whether the root is missing what uses the space, such as build
// output, or has it with other contents.
func inRoot(entry clonetree.UsageEntry) string {
	if entry.MissingSize == nil || entry.PrivateSize == 0 {
		return ""
	}
	switch share := float64(*entry.MissingSize) / float64(entry.PrivateSize); {
	case share >= 0.95:
		return "missing"
	case share <= 0.05:
		return "differs"
	default:
		return fmt.Sprintf("%.0f%% missing", math.Round(share*100))
	}
}
