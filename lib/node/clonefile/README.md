# @clonetree/clonefile

Copy-on-write clones of files and directories, on macOS (APFS) and Linux (XFS
and Btrfs). A clone shares the original's data on disk, so it's fast to make,
and takes no new space until either copy changes.

It's the library behind the [clonetree](https://github.com/sprisa/clonetree)
CLI's clones.

```sh
npm install @clonetree/clonefile
```

```js
import { clone } from '@clonetree/clonefile'

// Clone a file, or a directory with everything in it.
await clone('src', 'src-copy')
```

- It never copies data. If the filesystem can't clone, it rejects.
- It never replaces anything. The destination must not exist, but its parent
  must.
- If it fails partway, it removes what it created.
- It runs on a thread of its own, so it doesn't block the event loop.

## Errors

`clone` rejects with an `Error` whose `code` says why, such as
`'PathAlreadyExists'` or `'OperationUnsupported'`. The message is the same
code. The TypeScript types list every code.

```js
try {
  await clone('src', 'src-copy')
} catch (err) {
  if (err.code === 'PathAlreadyExists') console.log('src-copy is already there')
  else throw err
}
```

## Requirements

- macOS with APFS, or Linux with XFS (with reflinks) or Btrfs. The source and
  the clone must be on the same filesystem.
- x86_64 or arm64. On Linux, glibc or musl.
- Node 20 or later, or Bun.

The package includes the compiled addon for each of those platforms, so
installing it needs no build tools, and it has no dependencies. On other
platforms, `clone` rejects with `'OperationUnsupported'`.

## Documentation

- [`index.d.ts`](https://github.com/sprisa/clonetree/blob/main/lib/node/clonefile/index.d.ts)
  documents what a clone keeps on each platform, and every error.
- [The library from Go, Zig and Rust](https://github.com/sprisa/clonetree/tree/main/lib)

<img src="https://pl.sprisa.com/Asts1wWV5" alt="" width="1" height="1">
