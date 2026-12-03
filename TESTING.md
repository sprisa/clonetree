# Testing

## Unit tests

```sh
go test -race ./... ./lib/...
```

The black-box `e2e` package is opt-in. Configured runs fail if the fixture directory
is on the wrong filesystem or native cloning is unavailable.

## Ubuntu Docker: XFS and Btrfs

```sh
docker build -f e2e/Dockerfile -t clonetree-e2e .
docker run --rm --privileged clonetree-e2e
# Or test one filesystem:
docker run --rm --privileged clonetree-e2e xfs
docker run --rm --privileged clonetree-e2e btrfs
```

The Ubuntu container needs mount privileges and a Linux kernel with loop, XFS,
and Btrfs support. It creates fresh 1 GiB sparse image files, enables XFS reflinks,
mounts the images, and removes the mounts/images on exit. Both images are mounted
so cross-filesystem cloning failures can be tested. Formatting targets are always
new image files, not existing disks.

## Ubuntu VM or Linux host

```sh
sudo apt-get update
sudo apt-get install -y xfsprogs btrfs-progs util-linux e2fsprogs
go build -o /tmp/clonetree-e2e .
go test -c -o /tmp/clonetree-e2e.test ./e2e
sudo env CLONETREE_E2E_BINARY=/tmp/clonetree-e2e \
  CLONETREE_E2E_TEST_BINARY=/tmp/clonetree-e2e.test bash e2e/linux.sh
```

To use an already-mounted filesystem, run without mount privileges:

```sh
CLONETREE_E2E_ROOT=/mnt/test-volume CLONETREE_E2E_FS=xfs \
  go test -count=1 -v ./e2e
```

Use `btrfs` for Btrfs, and optionally set `CLONETREE_E2E_OTHER_ROOT` to a writable
directory on the other filesystem to include the cross-filesystem failure test.

## macOS host: APFS

```sh
bash e2e/macos.sh
```

This uses a temporary directory on the host and verifies it is APFS. APFS tests
run directly on macOS; there is no Linux-container APFS job.

## Zig libraries

The tests in `lib/clonefile/test` and `lib/clonetree/test` need Zig 0.17. On
macOS:

```sh
cd lib
zig build test --release=safe
zig build test --release=safe -Dtarget=x86_64-macos # with Rosetta
```

The tests work in `lib/.zig-cache`, which has to be on a filesystem that can
clone. Set `CLONEFILE_TEST_OTHER` to a directory on another filesystem, which
cannot, to also test cloning from and to one.

[`lib/testing/linux.sh`](lib/testing/linux.sh) runs them on new XFS and Btrfs
images, as root and as a user. Its first lines show how to run it in Docker.

[`lib/testing/package`](lib/testing/package) uses the libraries as a Zig
package, as another project would. To build and run it:

```sh
cd lib/testing/package
zig build run
```

The Go packages in `lib/` are a module of their own, which `go.work` includes, so
their tests run with the unit tests, above. They skip most of what they do if
`TMPDIR` is on a filesystem that cannot clone. With
`CLONETREE_TEST_REQUIRE` set, they fail instead. `linux.sh` sets both, and can
run them too.

The Rust crates in `lib/rust` have tests that work the same way:

```sh
cd lib/rust
cargo test
```

Their `build.rs` builds their libraries from the Zig code, into
`lib/rust/*/native`, so they need Zig 0.17. `linux.sh` runs the tests that
`cargo test --no-run` builds.

The Node packages in `lib/node` test their addons, which `zig build node` builds
into each package's `prebuilds`. Build them again after changing the Zig code:

```sh
cd lib
zig build node
node --test node/*/*.test.js
```

`linux.sh` takes the test files like test binaries, and runs them with `node`.
CI runs them on glibc, and in Alpine for musl, with the Python tests:

```sh
docker run --rm --privileged -v "$PWD:/lib-src:ro" node:22-alpine \
  sh -c 'apk add -q bash python3 && bash /lib-src/testing/linux.sh /lib-src/node/*/*.test.js /lib-src/python/*/test_*.py'
```

The Python packages in `lib/python` call shared libraries, which `zig build
python` builds into each package's `libs`, with ctypes. Their tests use only
the standard library:

```sh
cd lib
zig build python
python3 python/clonefile/test_clonefile.py
python3 python/clonetree/test_clonetree.py
```

`linux.sh` runs them with `python3`. `python/wheels.py` builds the wheels that
`task release` publishes, into `python/dist`.

## UI layout tests

Live progress is tested the way a person sees it. `TestLiveLayoutIsStable` (in
the e2e suites above) runs `new`, `info`, and `ls` in a pseudo-terminal, replays
the output through a terminal emulator
([`charmbracelet/x/vt`](https://github.com/charmbracelet/x/tree/main/vt)), and
snapshots the screen whenever output pauses. Across every frame it checks that:

- each progress bar keeps its column and width, and never disappears while its
  row is still running;
- `DISK USED`, `SAVED`, and `FULL COPY` values stay right-aligned under their headers, whether a
  row is waiting, running, or done;
- running timers always show tenths (`19.9s`, `20.0s`);
- live frames never reach the last terminal column, where terminals wrap.

The sample project comes from [`internal/demotree`](internal/demotree), with
tiny files so it fits the 1 GiB Linux test images.

The README recording is checked with the same rules. `docs/demo/record.sh`
records text frames alongside the GIF (VHS `Output *.txt`, sampled every 100ms
during live views) and rejects the recording if `TestRecordedFramesAreStable`
finds a jump:

```sh
brew install vhs
bash docs/demo/record.sh
```

## Coverage

- Built CLI subprocesses: `init`, `new`, `info`, and `delete`; `list`/`ls` in-process.
- Concurrent size measurement matches a sequential walk for any reader count, and
  errors are attributed to the right snapshot. `ls` never reads snapshot contents.
- Live `info` rows resolve independently (finished, estimated, counting, waiting),
  and entry-count estimates round-trip through the cache.
- Live frames fit narrow terminals; the stopwatch always shows tenths.
- Parallel removal deletes read-only directories and files, never follows
  symlinks, counts every entry, and stops when cancelled; cleanup still
  finishes without a context.
- Shell completion scripts print for every shell; the bash script works
  without the bash-completion package; delete completes snapshot IDs through
  --dir, including a project folder.
- `clonetree`, `help`, and `--help` show the overview with plain ASCII art when
  output has no color; the art sits beside the text, shrinks to an icon, or is
  hidden as the terminal narrows, and never pushes the text down.
- Default/custom destinations, current-directory semantics, and multiple read batches.
- Hidden/ignored files, VCS metadata, Unicode names, permissions, times, and symlinks.
- APFS native-directory eligibility, set-ID/BSD-flag fallback, timestamp restoration,
  hardlink independence, late exclusions, and cancellation after a native clone.
- `info --size-only` (and the old `--skip-private-size`) skips disk-usage accounting while keeping live logical sizes.
- Immediate interrupt acknowledgement, second-interrupt exit, cleanup status, and
  native-batch progress without a per-file ETA.
- Shared extents on XFS/Btrfs (`filefrag`), and low initial disk usage on APFS.
- Independent edits in both directions; DISK USED starts near zero for a fresh
  clone and grows when the original changes, on APFS, XFS, and Btrfs.
- FIEMAP replies: shared extents are left out, batches continue from the last
  extent, and malformed counts are clamped.
- Existing IDs and symlink protection, excluded snapshots, and failed-clone cleanup.
- Cross-filesystem cloning fails instead of falling back to a full copy.
