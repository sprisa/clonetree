# Performance

Clonetree shares existing file data through native filesystem clones. Runtime
depends primarily on the number of entries and the filesystem's metadata work.
Large file contents stay shared until either copy changes.

Creating, measuring and deleting snapshots run in two Zig libraries in
[`lib/`](lib/README.md), which the CLI calls through generated Go packages,
without cgo. Clonetree 1.3.1 and earlier did this work in Go.

## Benchmarks

Measured December 2, 2026, on an Apple M4 Max with 128 GiB RAM, macOS 27.2.1,
and APFS. Each command ran alternately with clonetree 1.3.1's release build and
the current build, on the same input, with `--no-progress`.

### APFS cloning

The workload is a fixed snapshot of a local monorepo, including installed
dependencies, build output, hidden files, and repository metadata.

| Workload | Value |
| --- | ---: |
| Logical file bytes | 49,012,284,449 (**45.6 GiB**) |
| Regular files | 287,005 |
| Directories | 54,850 |
| Symlinks | 15,629 |

Results for `clonetree --no-progress new`, medians of four runs each:

| Measurement | Current | 1.3.1 |
| --- | ---: | ---: |
| Wall time | **8.15s** (8.14–8.19s) | 8.71s (8.66–8.73s) |
| User CPU time | 0.08s | 0.23s |
| System CPU time | 6.79s | 7.27s |
| Total process CPU time | **6.87s** | 7.50s |
| Peak resident memory (RSS) | **8.3 MiB** | 15.4 MiB |

CPU time is user plus system time for the process. It measures CPU work across
the command's lifetime, not peak utilization; cloning can occupy a core while
running. Wall time also includes time waiting for filesystem operations.

On October 26, 2026, the monorepo was larger: 57.1 GiB, 320,652 files, 59,778
directories, and 16,844 symlinks. The Go implementation cloned it in 9.8–10.0s,
with 8.4s of CPU time and 14.0 MiB peak RSS.

### Size listing

`info` walks every snapshot to calculate live sizes. It measures all snapshots
concurrently with six workers, which are tasks of the library's `std.Io`, on
goroutines. Workers take directories from the first unfinished snapshot and move
to later ones only when it has no directories ready, so rows finish in order
while the total work stays the same. Each directory is opened beneath its
snapshot's own, without following symlinks.

Measured December 2, 2026, on the same machine: the monorepo's 10 snapshots, with
494 GiB of logical file data in total, with warm caches. Medians of three runs
each:

| Command | Current | 1.3.1 | Process CPU, current (1.3.1) | Peak RSS, current (1.3.1) |
| --- | ---: | ---: | ---: | ---: |
| `info` | **10.8s** | 10.9s | 34.0s (35.2s) | **10.3 MiB** (21.4 MiB) |
| `info --size-only` | 8.9s | 8.8s | 26.1s (26.6s) | **10.4 MiB** (21.5 MiB) |

On two clones of the cloning workload, `info` took 1.34s (1.38s with 1.3.1), and
`info --size-only` 1.08s (1.01s), with ranges that overlap.

The concurrent walk uses more total CPU: most of `getattrlistbulk`'s work on APFS
runs under kernel locks, and contention grows with the number of readers. On
November 24, 2026, with 10 snapshots and 4.83 million entries, the Go
implementation's sequential walk took 120–126s, and six readers 17.8–18.7s.
Sweeping the reader count on that workload (disk usage included):

| Readers | Wall time | System CPU |
| ---: | ---: | ---: |
| 1 (previous sequential walk) | 120–126s | 36–37s |
| 4 | 22.7s | 47s |
| 6 | 17.8–18.4s | 58–59s |
| 8 | 17.3–18.3s | 90–93s |
| 12 | 28.5s | 273s |
| 16 | 34.7–36.0s | 429–445s |

Six readers is the knee: eight is no faster and costs half again as much CPU.
Beyond that, wall time gets worse as well. The contention is inside the metadata
reads themselves.

`--size-only` omits the disk-usage queries behind `DISK USED` and `SAVED`: APFS
private size on macOS, and opening each file for `FIEMAP` on Linux.
It still scans the files to calculate logical size.

`list` (`ls`) reads only the snapshot directory itself and returns immediately,
regardless of snapshot size.

### Disk used on Linux

XFS and Btrfs do not report a private size, and `du` counts shared blocks. On
Linux, `DISK USED` opens each regular file and sums the extents `FIEMAP` does
not flag as shared. Btrfs stores very small files inline with their metadata,
and clones copy that data; FIEMAP reports such extents as a whole block, so
they count only the file's bytes.

Measured with the Go implementation in the Ubuntu e2e container (kernel 7.2) on 1–3 GiB loop images: a
project with 60,000 small files and a 100 MiB file, cloned, with 20 MiB of the
large file rewritten in the clone. Warm caches.

| Filesystem | DISK USED | `du` of the clone | `info` | `info --size-only` |
| --- | ---: | ---: | ---: | ---: |
| XFS | 20.0 MiB | 338 MB | 0.11s | 0.03s |
| Btrfs | 20.8 MiB | 335 MB | 0.05s | 0.015s |

Btrfs's extra 0.8 MiB is the small files' inline data. Opening every file
costs three to four times the metadata-only scan; `--size-only` skips it.

### Deletion

`delete` removes a snapshot with four workers. Workers take directories, unlink
their files relative to the open directory, and remove each directory once
everything inside it is gone. Directories that copied permissions make read-only
are made writable first. A directory that is not empty afterwards, as some
filesystems skip entries while others are removed, is read again. Cleanup after
a cancelled or failed `new` uses the same path, and cannot itself be cancelled.

On December 2, 2026, deleting a clone of the cloning workload took 8.05s, and
7.98s with 1.3.1 (medians of four), with the same CPU time: 23.4s, nearly all in
the kernel. Peak RSS was 8.8 MiB, and 16.0 MiB with 1.3.1.

The number of workers came from a sweep on November 25, 2026, with the Go
implementation: a fresh APFS clone of a sample project with 254,000 files
(`go run ./docs/demo/fixture`, 900 packages), one fresh clone per run, two runs
each.

| Removal | Wall time |
| --- | ---: |
| `os.RemoveAll` (previous) | 13.1–13.2s |
| 1 worker | 13.2–13.3s |
| 2 workers | 8.9–9.0s |
| 3 workers | 6.7–6.8s |
| **4 workers** | **6.2–6.8s** |
| 5 workers | 6.4s |
| 6 workers | 6.8–7.1s |
| 8 workers | 7.7–8.1s |
| 16 workers | 12.2–12.7s |

As with reads, APFS serializes much of the work, and contention outweighs the
gain past four workers. End to end, `clonetree --no-progress delete` on that
clone takes 6.1–6.2s, down from 12.4–12.5s.

### Live progress estimates

Interactive `info` runs record each snapshot's entry count in the user cache
directory (`~/Library/Caches/clonetree/entries.json` on macOS,
`$XDG_CACHE_HOME/clonetree/entries.json` on Linux). The next interactive run uses
those counts as the denominator for per-snapshot progress bars, capped at 99%
until a snapshot actually finishes. Snapshots without a previous count show a
live entry count instead. Sizes are always measured live; the cache only drives
the progress display, and an unreadable cache just means no percentages.

## Filesystem operations

### APFS directory cloning

A source scan identifies subtrees that require per-entry handling. Excluded
directories, set-ID permissions, BSD flags, and unavailable flag information
prevent the containing subtree from using native directory cloning. Eligible
children can use the native path even when their parent requires per-entry work.

Eligible subtrees with at most 65,536 planned descendants are cloned with native
APFS directory operations. Larger subtrees use smaller eligible children or the
per-file path, allowing cancellation checks between operations. The completed
subtree is scanned to calculate its logical size, restore directory timestamps,
and remove excluded directories that appeared during cloning. Unsupported
directory-clone operations use native per-file cloning. There is no full-copy
fallback.

Progress identifies native cloning separately from metadata checking. Checked
entries are reported during the final scan; native batches show no per-file rate
or ETA. Cancellation is checked before and after each operation and during scans.
The first interrupt acknowledges cancellation and starts cleanup; a second exits
without waiting for cleanup. Graceful cancellation removes the partial clone.

### Metadata traversal and memory bounds

On macOS, `getattrlistbulk` reads metadata into reusable 64 KiB buffers. Names are
owned independently of those buffers. Reading each entry on its own handles
unsupported bulk operations, mount points, firmlinks, and missing required
attributes. Linux reads directories with `getdents64` into 16 KiB buffers and
`statx`, and clones each file with `FICLONE`.

Native-clone eligibility tracks unsafe directory paths and their ancestors, with
a limit of 4,096 paths. Reaching that limit selects the per-entry path. Pending
late-exclusion records are capped too. Directory metadata is read when needed
during restoration. Traversal and cleanup enumerate entries in bounded batches.

Removal keeps a record for each directory that it has found and not yet
removed, but not for files.

Working memory therefore scales with traversal depth and fixed limits, rather
than total entry count. Runtime still scales with the entries being visited.

## Measurement method

- Binaries were built with `go build -trimpath -ldflags='-s -w'`, as releases are.
  The 1.3.1 binary is its release build. `GOGC`, `GOMEMLIMIT`, and `GODEBUG` were
  unset.
- The two versions alternated, with the first in each round alternating too,
  after a warm-up run of each.
- Commands used a prepared input snapshot and wrote outside it on the same APFS
  filesystem. Existing `.clonetree` directories were excluded from that input.
- Wall time surrounds `/usr/bin/time -l <command>`. CPU time and peak RSS come
  from the timing tool. RSS bytes are converted to MiB.
- Clone timings include eligibility scanning, native cloning, output inspection,
  and timestamp restoration. Fixture creation and deletion are outside the
  timings. Filesystem caches were not cleared.
- Outputs are checked by the tests instead: the libraries' results match the Go
  implementation's on random trees, and the e2e tests check the CLI on APFS,
  XFS, and Btrfs.

## Run benchmarks

From this module, run the filesystem fixtures and build a local binary:

```sh
GOWORK=off go test -run '^$' -bench . -benchmem
GOWORK=off go build -trimpath -ldflags='-s -w' -o /tmp/clonetree .
```

From the directory you want to clone, choose a temporary parent on the same
filesystem and measure each command:

```sh
BENCH=$(mktemp -d "${TMPDIR:-/tmp}/clonetree-bench.XXXXXX")
/usr/bin/time -l /tmp/clonetree --dir "$BENCH" --no-progress new sample
/usr/bin/time -l /tmp/clonetree --dir "$BENCH" --no-progress info
/usr/bin/time -l /tmp/clonetree --dir "$BENCH" --no-progress info --size-only
/usr/bin/time -l /tmp/clonetree --dir "$BENCH" list
/tmp/clonetree --dir "$BENCH" --no-progress delete sample
rmdir "$BENCH"
```
