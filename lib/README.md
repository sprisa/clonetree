# lib

clonetree's core as Zig libraries, and Go packages for them, which the clonetree
CLI uses.

## libclonefile

Copy-on-write clones of files and directories, on macOS (APFS) and on Linux
filesystems with reflinks, such as Btrfs and XFS. It never falls back to
copying data, never replaces anything, and removes what it created if it fails.

It has one function, `clone`, which clones a file or a directory.
[clonefile/clonefile.zig](clonefile/clonefile.zig) documents it and its errors.

## libclonetree

Creates, lists, measures and deletes snapshots.
[clonetree/clonetree.zig](clonetree/clonetree.zig) is where to start.

Listing is one call. Creating, measuring and deleting use several workers, which
are `std.Io` tasks, and stop when it is canceled. In Go, zigo runs them on
goroutines, and the context cancels them. Each is an operation, so that other
threads can get its progress meanwhile:

1. `Creator.create`, `Measurer.create` or `Remover.create` returns one.
2. Call its `clone`, `measure` or `delete` once, with a `std.Io`. It returns
   when it is done, fails or is canceled. Meanwhile, other threads can get its
   progress.
3. Call `destroy`.

Functions return Zig errors, with the names that Zig's standard library uses
where it has one. Callers can also pass `Diagnostics`, which then has the path
that a failure is about, and whether part of a snapshot was left behind. An
operation's path is valid until it is destroyed.

None of them follow symlinks out of a snapshot or a project, even if something
replaces directories with them meanwhile.

**New** clones everything in a project except snapshots, at any depth, with
modes and modification times. If it fails or is canceled, it removes what it
had created, which cannot be canceled. If that fails too, `left_behind` is set,
and deleting the snapshot removes the rest. One task clones, and several
remove. A special file, such as a FIFO, makes it fail.

On macOS, it clones whole directories in one call where it can, which is much
faster. It cannot for directories with any of these in them, at any depth:
snapshots, file flags, set-user-ID or set-group-ID, or more than 65,536 entries,
as a call cannot be canceled. It clones those one entry at a time, but their
other subdirectories whole. If there are more than 4,096 such directories, it
clones every file on its own. Directories only keep extended attributes
if they are cloned whole. After each call it reads the clone, to correct
modification times, and to remove snapshots that were added meanwhile.

**Info** measures each snapshot's logical size and, unless told not to, the
space that only it uses: APFS's private size on macOS, and the extents that
`FIEMAP` does not report as shared on Linux. It is the same as what `clonetree
info` shows. Where the filesystem does not say, or Linux cannot open a file,
that size is not known. Workers start with the first snapshot and move on to
later ones when it has nothing ready, so results are mostly in order. Files and
directories that are removed meanwhile are left out, but a snapshot that is
removed, or that cannot all be read, makes the whole operation fail.

**Delete** can be canceled or fail partway. Deleting the snapshot again then
removes the rest. If two deletes of one snapshot run at once, both succeed. On
macOS their progress can add up to too much, because macOS can tell both that
they removed the same file.

## Go

| Package | |
| --- | --- |
| `github.com/sprisa/clonetree/lib/clonefile` | `Clone` |
| `github.com/sprisa/clonetree/lib/clonetree` | `New`, `List`, `Info` and `Delete` |

```go
import "github.com/sprisa/clonetree/lib/clonetree"

var d clonetree.Diagnostics // Optional, like the options.
snapshot, err := clonetree.New(ctx, ".", "feature", nil, &d)
if errors.Is(err, fs.ErrExist) {
	// There is already a snapshot at d.Path.
}
fmt.Println(snapshot.Path) // clonetree/feature.clonetree

infos, err := clonetree.Info(ctx, ".", &clonetree.InfoOptions{
	Progress: func(infos []clonetree.SnapshotInfo) { /* Show them. */ },
}, nil)
err = clonetree.Delete(ctx, ".", "feature", nil, nil)
```

The packages are one module, `github.com/sprisa/clonetree/lib`, which only needs
the standard library, so it adds none of the CLI's dependencies. Its versions are
clonetree's.

They run the workers, and stop them when the context is done. They need no cgo,
and building them needs only Go. On other platforms than macOS and Linux, on
amd64 and arm64, they still compile, and return `errors.ErrUnsupported`.

**Notarized macOS programs need an entitlement**:
`com.apple.security.cs.allow-unsigned-executable-memory`. Without it, macOS on
Apple silicon stops them at the first call, with no error message. Programs
that `go build` makes do not need it.

[zigo](https://github.com/sprisa/zigo) builds the libraries for all four
platforms and generates the code that calls them. Each library's `go.zig` says
what Go gets. Zig's errors are Go errors too, such as
`clonefile.ErrUnsupportedFileType`, and some also match Go's own, such as
`fs.ErrNotExist`.

- All of package `clonefile` but its documentation is generated.
- So are package `clonetree`'s `List` and most of its types. `New`, `Info` and
  `Delete` have Go code to report progress while the operation runs, and return
  the context's error if it is done. The operations' functions are generated
  too, and private: names in `go.zig` that start with `_` are.

After changing any Zig code, do this and commit the result:

```sh
cd lib
go generate .
```

For now, this builds zigo from `../../zigo`, as in the monorepo, including any
changes there that are not committed.

## Files

| Path | Contents |
| --- | --- |
| `<library>/<library>.zig` | Its API |
| `<library>/darwin.zig`, `linux.zig` | What it does differently on each platform |
| `<library>/test/` | Its [tests](../TESTING.md#zig-libraries) |
| `<library>/go.zig` | What its Go package gets |
| `<library>/zigo.go`, `__zigo__/` | Generated Go code, and the built library |
| `__zigo__/zig/` | The Go code that both packages use to call their libraries, also generated |
| `<library>/*.go` | The rest of its Go package, and tests |
| `clonetree/FailedPath.zig` | The path that a failure is about |
| `clonetree/snapshots.zig` | Snapshot IDs, finding snapshots, and listing them |
| `clonetree/create.zig` | Creating them |
| `clonetree/measure.zig` | Measuring them |
| `clonetree/remove.zig` | Deleting them |
| `clonetree/nodes.zig` | The directories that measuring and deleting have to read |
| `clonetree/sys.zig` | Long paths and memory |
| `testing/` | What the tests share, and a script to run them on Linux |
