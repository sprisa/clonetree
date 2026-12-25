# clonetree libraries

The clonetree CLI is built on two libraries, libclonefile and libclonetree. You
can use them in your own programs, from Go, Zig, Rust, Node or Python, to make the same
copy-on-write clones and snapshots without running the CLI.

## Contents

- [What the libraries do](#what-the-libraries-do)
  - [libclonefile](#libclonefile)
  - [libclonetree](#libclonetree)
  - [Requirements](#requirements)
- [Go](#go)
- [Zig](#zig)
- [Rust](#rust)
- [Node](#node)
- [Python](#python)

## What the libraries do

### libclonefile

libclonefile clones a file, or a directory with everything in it. It uses the
filesystem's copy-on-write clones, so the clone shares the original's data on
disk. Only data that changes later in either copy takes new space.

- It never copies data. If the filesystem cannot clone, it returns an error.
- It never replaces anything. The destination must not exist.
- If it fails partway, it removes what it created.

### libclonetree

libclonetree manages snapshots: full working copies of a project directory, the
same ones `clonetree new` makes. The snapshot `feature` of a project is the
directory `clonetree/feature.clonetree` inside it.

| Operation | What it does | CLI command |
| --- | --- | --- |
| New | Clones the project, except other snapshots, into a new snapshot. If it fails or you cancel it, it removes the partial snapshot. | `clonetree new` |
| List | Returns the snapshots. It does not read them, so it is instant. | `clonetree ls` |
| Info | Measures each snapshot: the size of its files, and the disk space that only it uses. | `clonetree info` |
| Usage | Finds which files and directories in a snapshot use most of its disk space. | `clonetree usage` |
| Compact | Frees space in snapshots, by sharing files that have come to be the same as the project's. | `clonetree compact` |
| Delete | Removes a snapshot. If it stops partway, deleting it again removes the rest. | `clonetree delete` |

New, Info and Delete use several threads, report progress while they run, and
you can cancel them. None of the operations follow symlinks out of a project or a
snapshot.

### Requirements

The libraries need the same filesystems as the CLI: APFS on macOS, or XFS with
reflinks or Btrfs on Linux. The source and the clone must be on the same
filesystem. They run on amd64 and arm64.

## Go

The Go packages need no cgo, so `go build` and cross-compiling work as usual.
Add the module to your project:

```sh
go get github.com/sprisa/clonetree/lib
```

```go
import (
	"github.com/sprisa/clonetree/lib/clonefile"
	"github.com/sprisa/clonetree/lib/clonetree"
)

// Clone one file or directory. The copies share their data until either one changes.
err := clonefile.Clone("src", "src-copy")

// Snapshot the current directory into clonetree/feature.clonetree.
created, err := clonetree.New(ctx, ".", "feature", nil, nil)

// List, measure and delete snapshots.
snapshots, err := clonetree.List(".", nil)
infos, err := clonetree.Info(ctx, ".", nil, nil)
err = clonetree.Delete(ctx, ".", "feature", nil, nil)
```

pkg.go.dev documents every function, with its options, such as progress
callbacks, and its errors:

- [`github.com/sprisa/clonetree/lib/clonefile`](https://pkg.go.dev/github.com/sprisa/clonetree/lib/clonefile)
- [`github.com/sprisa/clonetree/lib/clonetree`](https://pkg.go.dev/github.com/sprisa/clonetree/lib/clonetree)

Notes:

- Errors work with `errors.Is`, including Go's own, such as `fs.ErrNotExist`.
  Pass a `Diagnostics` to also get the path that failed.
- On platforms other than macOS and Linux, the packages compile, and every call
  returns `errors.ErrUnsupported`.
- **Notarized macOS apps need the
  `com.apple.security.cs.allow-unsigned-executable-memory` entitlement.**
  Without it, macOS on Apple silicon stops the program at its first call, with
  no error message. Programs that `go build` makes do not need it.

## Zig

The repository is a Zig package with two modules, `clonefile` and `clonetree`.
It needs Zig 0.17.1. Zig has no package registry, so add a release from its
tag. Releases after 1.4.0 include the package.

```sh
zig fetch --save git+https://github.com/sprisa/clonetree#v<version>
```

In `build.zig`, import the modules:

```zig
const clonetree = b.dependency("clonetree", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("clonefile", clonetree.module("clonefile"));
exe.root_module.addImport("clonetree", clonetree.module("clonetree"));
```

```zig
const std = @import("std");
const clonefile = @import("clonefile");
const clonetree = @import("clonetree");

pub fn main(init: std.process.Init) !void {
    // Clone one file or directory. The copies share their data until either one changes.
    try clonefile.clone("src", "src-copy");

    // Snapshot the current directory into clonetree/feature.clonetree.
    const creator = try clonetree.Creator.create();
    defer creator.destroy();
    try creator.clone(init.io, ".", "feature", .{}, null);

    // List snapshots.
    const snapshots = try clonetree.list(init.arena.allocator(), ".", null);
    for (snapshots) |snapshot| std.debug.print("{s} {s}\n", .{ snapshot.id, snapshot.path });
}
```

New, Info and Delete are objects, so that other threads can read their progress
while they run: `Creator`, `Measurer` and `Remover`. Create one, call its
`clone`, `measure` or `delete` once, then `destroy` it.

Zig has no documentation site for packages. Each module's source starts with its
documentation:

- [`clonefile/clonefile.zig`](clonefile/clonefile.zig)
- [`clonetree/clonetree.zig`](clonetree/clonetree.zig)

[`testing/package`](testing/package) is a small project that uses the package.

## Rust

There is a crate for each library:
[`clonefile`](https://crates.io/crates/clonefile) and
[`libclonetree`](https://crates.io/crates/libclonetree).

```sh
cargo add clonefile
cargo add libclonetree
```

Your code refers to `libclonetree` as `clonetree`:

```rust
use clonetree::{DeleteOptions, InfoOptions, NewOptions};

// Clone one file or directory. The copies share their data until either one changes.
clonefile::clone("src", "src-copy")?;

// Snapshot the current directory into clonetree/feature.clonetree.
let created = clonetree::new(".", "feature", NewOptions::default())?;

// List, measure and delete snapshots.
let snapshots = clonetree::list(".")?;
let infos = clonetree::info(".", InfoOptions::default())?;
clonetree::delete(".", "feature", DeleteOptions::default())?;
```

`new`, `info` and `delete` block until they are done. Their options can take a
progress callback, and a `Cancel` that stops them from another thread. docs.rs
documents every function and type:

- [`clonefile`](https://docs.rs/clonefile)
- [`libclonetree`](https://docs.rs/libclonetree)

Notes:

- The crates include the libraries, built for macOS and Linux on x86_64 and
  aarch64, with glibc or musl, so building them needs no Zig. On other targets
  they compile, and every call returns `OperationUnsupported`.
- Errors convert to `std::io::Error`. libclonetree's errors also have the path
  that failed.
- They need Rust 1.88 or later.

## Node

There is a package for each library:
[`@clonetree/clonefile`](https://www.npmjs.com/package/@clonetree/clonefile)
and [`@clonetree/clonetree`](https://www.npmjs.com/package/@clonetree/clonetree).
They work in Node and Bun, have no dependencies, and installing them needs no
build tools.

```sh
npm install @clonetree/clonefile
npm install @clonetree/clonetree
```

`new` and `delete` are reserved words in JavaScript, so import
`@clonetree/clonetree` as a namespace:

```js
import { clone } from '@clonetree/clonefile'
import * as clonetree from '@clonetree/clonetree'

// Clone one file or directory. The copies share their data until either one changes.
await clone('src', 'src-copy')

// Snapshot the current directory into clonetree/feature.clonetree.
const created = await clonetree.new('.', 'feature')

// List, measure and delete snapshots.
const snapshots = await clonetree.list('.')
const infos = await clonetree.info('.')
await clonetree.delete('.', 'feature')
```

Every function returns a promise, and runs on a thread of its own, so it
doesn't block the event loop. `new`, `info` and `delete` take an `onProgress`
callback, and an `AbortSignal` that cancels them. If they fail, they reject
with an `Error` whose `code` is the error's name, such as `'PathAlreadyExists'`.
Their TypeScript types document every function and error:

- [`@clonetree/clonefile`](node/clonefile/index.d.ts)
- [`@clonetree/clonetree`](node/clonetree/index.d.ts)

Notes:

- The packages include the addons, built for macOS and Linux on x86_64 and
  arm64, with glibc or musl. On other platforms, every function rejects with
  `'OperationUnsupported'`.
- They need Node 20 or later, or Bun.

## Python

There is a package for each library:
[`clonefile`](https://pypi.org/project/clonefile/) and
[`clonetree`](https://pypi.org/project/clonetree/). They have no dependencies,
and installing them needs no build tools.

```sh
pip install clonefile
pip install clonetree
```

```python
import clonefile
import clonetree

# Clone one file or directory. The copies share their data until either one changes.
clonefile.clone("src", "src-copy")

# Snapshot the current directory into clonetree/feature.clonetree.
created = clonetree.new(".", "feature")

# List, measure and delete snapshots.
snapshots = clonetree.list(".")
infos = clonetree.info(".")
clonetree.delete(".", "feature")
```

The functions return once they are done, and let other Python threads run
meanwhile. `new`, `info` and `delete` take a `progress` callback, and a
`clonetree.Cancel` that stops them from another thread. Ctrl-C stops them too.
If they fail, they raise an `OSError` whose `code` is the error's name, such
as `"PathAlreadyExists"`. Their docstrings and type hints document every
function and error:

- [`clonefile`](python/clonefile/clonefile/__init__.py)
- [`clonetree`](python/clonetree/clonetree/__init__.py)

Notes:

- pip installs the wheel for your platform, which includes the library, built
  for macOS and Linux on x86_64 and arm64, with glibc or musl. On other
  platforms, every function raises with code `"OperationUnsupported"`.
- They need Python 3.11 or later.
