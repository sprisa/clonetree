package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"runtime"
	"strings"
	"time"

	"github.com/sprisa/clonetree/lib/clonetree"
	"github.com/urfave/cli/v3"
)

// showCompact shows what compacting the snapshots would free, and compacts them
// if the answer is yes. Without a terminal to ask on, it needs --yes.
func showCompact(ctx context.Context, cmd *cli.Command) error {
	if err := arguments(cmd, 0); err != nil {
		return err
	}
	directory, err := snapshotDirectory(cmd)
	if err != nil {
		return err
	}
	compact := func(label string, dryRun bool) ([]clonetree.CompactedSnapshot, error) {
		view := startSpinner(ctx, cmd, label, "")
		var d clonetree.Diagnostics
		snapshots, err := clonetree.Compact(ctx, directory, clonetree.CompactOptions{DryRun: dryRun}, &d)
		view.stop()
		if errors.Is(err, clonetree.ErrOperationUnsupported) && d.Path == directory {
			return nil, fmt.Errorf("compact compares snapshots with the project they are in, but %s is not a project's %s folder",
				cmd.String("dir"), projectSnapshots)
		}
		if err != nil {
			return nil, describe(err, &d, "")
		}
		return snapshots, nil
	}

	planned, err := compact("Comparing with the root", true)
	if err != nil {
		return err
	}
	w := cmd.Root().Writer
	if len(planned) == 0 {
		printf(w, "%s\n", styleMuted.Render("Nothing to free: no file is the same as the root's but stored separately"))
		return nil
	}
	printCompacted(w, planned)
	details := func() { printCompactedEntries(w, planned) }
	if cmd.Bool("details") {
		details()
	}
	reader := cmd.Root().Reader
	switch file, ok := reader.(interface{ Fd() uintptr }); {
	case cmd.Bool("dry-run"):
		return nil
	case cmd.Bool("yes"):
	case !ok || !isTerminal(int(file.Fd())) || !isTerminalWriter(w):
		printCommand(w, "clonetree compact --yes")
		return nil
	default:
		if runtime.GOOS == "darwin" {
			printf(w, "\n%s\n", "Stop programs that are writing to these snapshots first. If one has a file open, what it writes there would be lost.")
		}
		if yes, err := confirm(ctx, w, reader, "Share these files with the root?", details); err != nil || !yes {
			return err
		}
	}

	done, err := compact("Compacting", false)
	if err != nil {
		return err
	}
	size, files := compactedTotal(done)
	printSuccess(w, "Freed about "+bytesString(size), countOf(files, "file")+" in "+snapshotCount(len(done))+" now shared with the root")
	return nil
}

func compactedTotal(snapshots []clonetree.CompactedSnapshot) (size, files uint64) {
	for _, s := range snapshots {
		size += s.Size
		files += s.Files
	}
	return size, files
}

func countOf(n uint64, name string) string {
	if n == 1 {
		return "1 " + name
	}
	return groupedCount(n) + " " + name + "s"
}

func printCompacted(w io.Writer, snapshots []clonetree.CompactedSnapshot) {
	columns := []column{{title: "WOULD FREE", width: sizeWidth, right: true}, {title: "FILES", width: 7, right: true}, {title: "ID"}}
	printf(w, "%s\n", tableHeader(columns))
	shared := false
	for _, s := range snapshots {
		size := bytesString(s.Size)
		if s.Size == 0 {
			size, shared = styleMuted.Render("shared"), true
		}
		printf(w, "%s\n", tableRow(columns, size, groupedCount(s.Files), styleBold.Render(safeText(s.Id))))
	}
	size, _ := compactedTotal(snapshots)
	summary := "About " + bytesString(size) + " in total"
	if shared {
		summary += ". Snapshots can share a file with each other, which counts for the first one"
	}
	printf(w, "\n%s\n", styleMuted.Render(summary))
}

// printCompactedEntries prints where the files are in each snapshot.
func printCompactedEntries(w io.Writer, snapshots []clonetree.CompactedSnapshot) {
	columns := []column{{width: sizeWidth, right: true}, {}}
	for _, s := range snapshots {
		if len(s.Entries) == 0 {
			continue
		}
		printf(w, "\n%s\n", styleBold.Render(safeText(s.Id)))
		rest := s.Size
		for _, entry := range s.Entries {
			rest -= min(rest, entry.Size)
			path := safeText(entry.Path)
			if entry.Directory {
				path += "/"
			}
			printf(w, "%s\n", tableRow(columns, bytesString(entry.Size), path))
		}
		if rest > 0 {
			printf(w, "%s\n", tableRow(columns, styleMuted.Render(bytesString(rest)), styleMuted.Render("everything else")))
		}
	}
}

// confirm asks until it gets an answer. Anything but y or yes means no, except
// d, which shows details.
func confirm(ctx context.Context, w io.Writer, r io.Reader, question string, details func()) (bool, error) {
	lines := make(chan string)
	next := make(chan struct{})
	defer close(next)
	go func() {
		defer close(lines)
		scanner := bufio.NewScanner(r)
		for range next {
			if !scanner.Scan() {
				return
			}
			lines <- scanner.Text()
		}
	}()
	for {
		printf(w, "\n%s %s ", styleBold.Render(question), styleMuted.Render("[y]es, [N]o, [d]etails:"))
		next <- struct{}{}
		select {
		case <-ctx.Done():
			return false, ctx.Err()
		case line := <-lines:
			switch strings.ToLower(strings.TrimSpace(line)) {
			case "y", "yes":
				return true, nil
			case "d", "details":
				details()
			default:
				return false, nil
			}
		}
	}
}

// startSpinner shows that something runs which does not say how far it is.
func startSpinner(ctx context.Context, cmd *cli.Command, label, id string) *live {
	started := time.Now()
	return startLive(ctx, cmd.Root().ErrWriter, cmd.Bool("no-progress"), func(now time.Time, _ int) liveFrame {
		text := styleBold.Render(label)
		if id != "" {
			text += " " + styleMuted.Render(safeText(id))
		}
		return liveFrame{content: spinnerFrame(started, now) + " " + text + dot + styleMuted.Render(stopwatch(now.Sub(started)))}
	})
}
