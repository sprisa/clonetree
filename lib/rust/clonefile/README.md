# clonefile

Copy-on-write clones of files and directories, on macOS (APFS) and Linux (XFS
and Btrfs). A clone shares the original's data on disk, so it's fast to make,
and takes no new space until either copy changes.

It's the library behind the [clonetree](https://github.com/sprisa/clonetree)
CLI's clones. For whole-project snapshots, see
[`libclonetree`](https://crates.io/crates/libclonetree).

```sh
cargo add clonefile
```

```rust
// Clone a file, or a directory with everything in it.
clonefile::clone("src", "src-copy")?;
```

- It never copies data. If the filesystem can't clone, it returns an error.
- It never replaces anything. The destination must not exist, but its parent
  must.
- If it fails partway, it removes what it created.
- You can call it from several threads at once.

Errors are a `clonefile::Error` enum, such as `Error::NoSpaceLeft`. They convert
to `std::io::Error`, so `?` works in functions that return `io::Result`.

## Requirements

- macOS with APFS, or Linux with XFS (with reflinks) or Btrfs. The source and
  the clone must be on the same filesystem.
- x86_64 or aarch64. On Linux, glibc or musl.
- Rust 1.88 or later.

The crate includes the compiled library, so you don't need Zig or a C
toolchain. On other targets it compiles, and `clone` returns
`Error::OperationUnsupported`.

## Documentation

- [docs.rs](https://docs.rs/clonefile) documents what a clone keeps on each
  platform, and every error.
- [The libraries from Go and Zig](https://github.com/sprisa/clonetree/tree/main/lib)

<img src="https://pl.sprisa.com/Asts1wWV5" alt="" width="1" height="1">
