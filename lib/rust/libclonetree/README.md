# libclonetree

Copy-on-write snapshots of a project directory, on macOS (APFS) and Linux (XFS
and Btrfs). A snapshot is a full working copy that shares the project's data on
disk, so it's fast to make, and takes no new space until files change.

It's the library behind the [clonetree](https://github.com/sprisa/clonetree)
CLI, and makes the same snapshots as `clonetree new`. The snapshot `feature` of
a project is the directory `clonetree/feature.clonetree` inside it. To clone a
single file or directory, see [`clonefile`](https://crates.io/crates/clonefile).

```sh
cargo add libclonetree
```

Your code refers to it as `clonetree`:

```rust
use clonetree::{DeleteOptions, InfoOptions, NewOptions};

// Snapshot the current directory into clonetree/feature.clonetree.
let created = clonetree::new(".", "feature", NewOptions::default())?;

// List, measure and delete snapshots.
let snapshots = clonetree::list(".")?;
let infos = clonetree::info(".", InfoOptions::default())?;
clonetree::delete(".", "feature", DeleteOptions::default())?;
```

| Function | What it does | CLI command |
| --- | --- | --- |
| `new` | Clones the project, except other snapshots, into a new snapshot. If it fails or you cancel it, it removes the partial snapshot. | `clonetree new` |
| `list` | Returns the snapshots. It doesn't read them, so it's instant. | `clonetree ls` |
| `info` | Measures each snapshot: the size of its files, and the disk space that only it uses. | `clonetree info` |
| `usage` | Finds which files and directories in a snapshot use most of its disk space. | `clonetree usage` |
| `compact` | Frees space in snapshots, by sharing files that have come to be the same as the project's. | `clonetree compact` |
| `delete` | Removes a snapshot. If it stops partway, deleting it again removes the rest. | `clonetree delete` |

None of them follow symlinks out of a project or a snapshot.

## Progress and canceling

`new`, `info` and `delete` use several threads and block until they're done.
Their options take a progress callback, which runs on your thread about 20
times a second, and a `Cancel` that stops them from any other thread:

```rust
use clonetree::{Cancel, NewOptions};

let cancel = Cancel::new(); // Clone it, and call cancel() from any thread.
let mut progress = |p: &clonetree::Progress| println!("{} entries cloned", p.cloned);
clonetree::new(".", "feature", NewOptions {
    progress: Some(&mut progress),
    cancel: Some(&cancel),
    ..Default::default()
})?;
```

## Errors

A `clonetree::Error` has a `kind()`, such as `ErrorKind::NoSpaceLeft`, the path
that failed, and whether part of a snapshot was left behind. It converts to
`std::io::Error`, so `?` works in functions that return `io::Result`.

## Requirements

- macOS with APFS, or Linux with XFS (with reflinks) or Btrfs. Snapshots must be
  on the project's filesystem.
- x86_64 or aarch64. On Linux, glibc or musl.
- Rust 1.88 or later.

The crate includes the compiled library, so you don't need Zig or a C
toolchain. On other targets it compiles, and every function returns
`ErrorKind::OperationUnsupported`.

## Documentation

- [docs.rs](https://docs.rs/libclonetree) documents every function, option and
  error.
- [The libraries from Go and Zig](https://github.com/sprisa/clonetree/tree/main/lib)

<img src="https://pl.sprisa.com/Asts1wWV5" alt="" width="1" height="1">
