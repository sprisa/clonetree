# Performance

Clonetree shares existing file data through native filesystem clones. Runtime
depends mostly on the number of entries and the filesystem's metadata work.
Large file contents stay shared until either copy changes.

Creating, measuring and deleting snapshots happen in two Zig libraries in
[`lib/`](lib/README.md). The CLI calls them through generated Go packages,
without cgo.

## Benchmarks

Measured December 2, 2026, on an Apple M4 Max with 128 GiB RAM, macOS 27.2.1,
and APFS. Commands ran with `--no-progress`.

### APFS cloning

The workload is a fixed snapshot of a local monorepo, including installed
dependencies, build output, hidden files, and repository metadata.

| Workload | Value |
| --- | ---: |
| Logical file bytes | 49,012,284,449 (**45.6 GiB**) |
| Regular files | 287,005 |
| Directories | 54,850 |
| Symlinks | 15,629 |

Results for `clonetree --no-progress new`, medians of four runs:

| Measurement | Result |
| --- | ---: |
| Wall time | **8.15s** (8.14–8.19s) |
| User CPU time | 0.08s |
| System CPU time | 6.79s |
| Total process CPU time | **6.87s** |
| Peak resident memory (RSS) | **8.3 MiB** |

CPU time is user plus system time for the process. It measures CPU work across
the command's lifetime, not peak utilization. Cloning can occupy a core while it
runs. Wall time also includes time waiting for filesystem operations.

### Size listing

`info` walks every snapshot to calculate live sizes. Six workers measure all
snapshots at once. Workers take directories from the first unfinished snapshot,
and move to later ones only when it has none ready. Rows finish in order, and
the total work stays the same. Clonetree opens each directory beneath its
snapshot's own, without following symlinks.

On the monorepo's 10 snapshots, with 494 GiB of logical file data in total and
warm caches, medians of three runs:

| Command | Wall time | Process CPU | Peak RSS |
| --- | ---: | ---: | ---: |
| `info` | **10.8s** | 34.0s | 10.3 MiB |
| `info --size-only` | **8.9s** | 26.1s | 10.4 MiB |

On two clones of the cloning workload, `info` took 1.34s and `info --size-only`
1.08s.

Measuring in parallel uses more total CPU than one reader would. Most of
`getattrlistbulk`'s work on APFS runs under kernel locks, and contention grows
with the number of readers. Six is where it levels off: more readers are no
faster, and use much more CPU.

`--size-only` skips the disk-usage queries behind `DISK USED` and `SAVED`: APFS
private size on macOS, and opening each file for `FIEMAP` on Linux. It still
scans the files to calculate logical size.

`list` (`ls`) reads only the snapshot directory itself and returns immediately,
regardless of snapshot size.

### Disk used on Linux

XFS and Btrfs do not report a private size, and `du` counts shared blocks. On
Linux, `DISK USED` opens each regular file and sums the extents `FIEMAP` does
not flag as shared. Btrfs stores very small files inline with their metadata,
and clones copy that data. FIEMAP reports such extents as a whole block, so they
count only the file's bytes.

To check it, we cloned a project with 60,000 small files and a 100 MiB file, and
rewrote 20 MiB of the large file in the clone. This ran in the Ubuntu e2e
container (kernel 7.2), on 1–3 GiB loop images.

| Filesystem | DISK USED | `du` of the clone |
| --- | ---: | ---: |
| XFS | 20.0 MiB | 338 MB |
| Btrfs | 20.8 MiB | 335 MB |

Btrfs's extra 0.8 MiB is the small files' inline data. Opening every file costs
several times the metadata-only scan, and `--size-only` skips it.

### Deletion

`delete` removes a snapshot with four workers. Workers take directories, unlink
their files relative to the open directory, and remove each directory once
everything inside it is gone. If copied permissions make a directory
read-only, clonetree makes it writable first. If a directory is not empty
afterwards, clonetree reads it again, as some filesystems skip entries while
others disappear. Cleanup after a cancelled or failed `new` works the same way,
and you cannot cancel it.

Deleting a clone of the cloning workload took 8.05s (medians of four), with
23.4s of CPU time, nearly all in the kernel. Peak RSS was 8.8 MiB.

As with reads, APFS serializes much of the work. Past four workers, contention
costs more than the extra workers save.

From macOS 14, a directory that is empty is removed by its path in the snapshot,
following no symlinks. Before, and on Linux, the directory that it is in is
opened again for that. On a tree with 611 directories and 4,000 files, this
halved how many are opened, and took 6–8% fewer instructions. The times above are
from before this.

### Usage and compaction

`usage` reads one snapshot with one reader, and `compact` reads every snapshot
with four, each taking a whole snapshot at a time. Both keep what they find in
arrays with one field each, and names in one buffer, which double in size as
needed. They reuse one path buffer and one read buffer. So all 7 snapshots below
take 140 allocations.

On a monorepo with 7 snapshots and 370 GiB of logical file data, on December 24,
2026, with warm caches:

| Command | Wall time | Process CPU | Instructions | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| `usage`, 307,000 entries | **1.9s** | 1.7s | 27 billion | 14 MiB |
| `compact`, before it asks | **11s** | 21s | 251 billion | 33 MiB |

- A C program that only lists the same snapshot, with private sizes, takes
  1.8–1.9s. So nearly all of `usage` is the kernel's work.
- With caches that are not warm, `usage` took 10–15s.
- One reader took 22–28s for `compact`. Eight took 9s, or 18s in another run, with
  27–36s of CPU time.
- Snapshots often share a file that differs in place from the root's. `compact`
  compares each such pair once, whichever snapshot it finds it in first. Comparing
  them for every snapshot took 46s of CPU time.

Allocating room for a whole snapshot at the start took 135 MiB for `compact`, as
safe builds of Zig write to all the memory they allocate, used or not.

These did not help, so clonetree does not do them: asking `getattrlistbulk` for
fewer attributes, a 256 KiB buffer instead of 64 KiB, opening directories from
their open parent instead of by path, and skipping directories that the root does
not have.

### Live progress estimates

Interactive `info` runs record each snapshot's entry count in the user cache
directory (`~/Library/Caches/clonetree/entries.json` on macOS,
`$XDG_CACHE_HOME/clonetree/entries.json` on Linux). The next interactive run uses
those counts as the denominator for per-snapshot progress bars, capped at 99%
until a snapshot finishes. Snapshots without a previous count show a live entry
count instead. Clonetree always measures sizes live, and the cache only drives
the progress display. If clonetree cannot read it, it shows no percentages.

## Filesystem operations

### APFS directory cloning

First, clonetree scans the source for subtrees that need per-entry handling.
Excluded directories, set-ID permissions, BSD flags, and unavailable flag
information keep the containing subtree from using native directory cloning.
Eligible children can still use it when their parent needs per-entry work.

Clonetree clones eligible subtrees with up to 65,536 entries in one APFS call.
For larger subtrees, it clones their smaller eligible children, or one file at a
time, so it can check for cancellation between calls. Then it scans each clone
to add up its logical size, restore directory timestamps, and remove excluded
directories that appeared meanwhile. If the filesystem cannot clone
directories, clonetree clones files one at a time. It never falls back to
copying.

Progress shows native cloning separately from checking. Checked entries count
up during the scan that follows each call, and native batches show no per-file
rate or ETA. Clonetree checks for cancellation before and after each call and
during scans. The first interrupt starts cleanup, and a second exits without
waiting for it. A normal cancel removes the partial clone.

### Metadata traversal and memory bounds

On macOS, `getattrlistbulk` reads metadata into reusable 64 KiB buffers, and
clonetree copies names out of them. For mount points, firmlinks, missing
attributes, and filesystems without bulk reads, it reads each entry on its own.
Linux reads directories with `getdents64` into 16 KiB buffers and `statx`, and
clones each file with `FICLONE`.

Cloning keeps the directories above the current one, and up to 4,096 paths that
it cannot clone whole. Past that limit, it clones every entry on its own.
Measuring and deleting keep a small record for each directory that they have
found and not yet finished, but none for files. Runtime scales with the number
of entries.

## Measurement method

- Binaries were built with `go build -trimpath -ldflags='-s -w'`, as releases
  are. `GOGC`, `GOMEMLIMIT`, and `GODEBUG` were unset.
- Each command had a warm-up run first.
- Commands used a prepared input snapshot, without `.clonetree` directories,
  and wrote outside it on the same APFS filesystem.
- Wall time surrounds `/usr/bin/time -l <command>`. CPU time and peak RSS come
  from the timing tool, with RSS in MiB.
- Clone timings include eligibility scanning, native cloning, output inspection,
  and timestamp restoration. Fixture creation and deletion are outside the
  timings. Filesystem caches were not cleared.
- The tests check the output: the e2e tests check the CLI's clones on APFS, XFS,
  and Btrfs.

## Run benchmarks

From this module, run the filesystem fixtures and build a local binary:

```sh
go test -run '^$' -bench . -benchmem
go build -trimpath -ldflags='-s -w' -o /tmp/clonetree .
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
