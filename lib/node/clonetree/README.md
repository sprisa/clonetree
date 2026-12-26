# @clonetree/clonetree

Copy-on-write snapshots of a project directory, on macOS (APFS) and Linux (XFS
and Btrfs). A snapshot is a full working copy that shares the project's data on
disk, so it's fast to make, and takes no new space until files change.

It's the library behind the [clonetree](https://github.com/sprisa/clonetree)
CLI, and makes the same snapshots as `clonetree new`. The snapshot `feature` of
a project is the directory `clonetree/feature.clonetree` inside it. To clone a
single file or directory, see
[`@clonetree/clonefile`](https://www.npmjs.com/package/@clonetree/clonefile).

```sh
npm install @clonetree/clonetree
```

```js
import * as clonetree from '@clonetree/clonetree'

// Snapshot the current directory into clonetree/feature.clonetree.
const created = await clonetree.new('.', 'feature')

// List, measure and delete snapshots.
const snapshots = await clonetree.list('.')
const infos = await clonetree.info('.')
await clonetree.delete('.', 'feature')
```

| Function | What it does | CLI command |
| --- | --- | --- |
| `new` | Clones the project, except other snapshots, into a new snapshot. If it fails or you cancel it, it removes the partial snapshot. | `clonetree new` |
| `list` | Returns the snapshots. It doesn't read them, so it's instant. | `clonetree ls` |
| `info` | Measures each snapshot: the size of its files, and the disk space that only it uses. | `clonetree info` |
| `usage` | Finds which files and directories in a snapshot use most of its disk space. | `clonetree usage` |
| `compact` | Frees space in snapshots, by sharing files that have come to be the same as the project's. | `clonetree compact` |
| `delete` | Removes a snapshot. If it stops partway, deleting it again removes the rest. | `clonetree delete` |

None of them follow symlinks out of a project or a snapshot. `new` and `delete`
are reserved words in JavaScript, so import the package as a namespace, as
above.

## Progress and canceling

The functions run on threads of their own, so they don't block the event loop.
`new`, `info` and `delete` take an `onProgress` callback, which runs about 20
times a second and once more at the end, and an `AbortSignal`:

```js
const controller = new AbortController()
await clonetree.new('.', 'feature', {
  onProgress: (p) => console.log(`${p.cloned} of ${p.total} entries cloned`),
  signal: controller.signal,
})
```

Aborting the signal makes the promise reject with code `'Canceled'`, after `new`
has removed the partial snapshot. If `onProgress` throws, the operation stops
the same way, and the promise rejects with what it threw.

## Errors

The functions reject with an `Error` whose `code` says why, such as
`'InvalidId'` or `'NoSpaceLeft'`. It also has the `path` that failed, if there
is one, and `leftBehind`, which says whether part of a snapshot remains. The
TypeScript types list every code.

```js
try {
  await clonetree.new('.', 'feature')
} catch (err) {
  if (err.code === 'PathAlreadyExists') console.log('feature already exists')
  else throw err
}
```

## Requirements

- macOS with APFS, or Linux with XFS (with reflinks) or Btrfs. Snapshots must be
  on the project's filesystem.
- x86_64 or arm64. On Linux, glibc or musl.
- Node 20 or later, or Bun.

The package includes the compiled addon for each of those platforms, so
installing it needs no build tools, and it has no dependencies. On other
platforms, the functions reject with `'OperationUnsupported'`.

## Documentation

- [`index.d.ts`](https://github.com/sprisa/clonetree/blob/main/lib/node/clonetree/index.d.ts)
  documents every function, option and error.
- [The library from Go, Zig and Rust](https://github.com/sprisa/clonetree/tree/main/lib)

<img src="https://pl.sprisa.com/Asts1wWV5" alt="" width="1" height="1">
