#!/usr/bin/env bash
# Runs tests on new XFS and Btrfs images, as root and as a user, with an ext4
# image as the filesystem that cannot clone. Needs root on Linux:
#
#   cd lib
#   zig build build-tests -Doptimize=safe -Dtarget=aarch64-linux-musl
#   docker run --rm --privileged -v "$PWD:/lib-src:ro" ubuntu:26.04 \
#     bash -c 'bash /lib-src/testing/linux.sh /lib-src/zig-out/bin/test-*'
#
# It runs on Alpine too, which has musl, with bash installed first. It runs
# Node tests (*.js) with node, and Python tests (*.py) with python3.
#
# It also runs tests of the Go packages, if built there first:
#
#   CGO_ENABLED=0 GOOS=linux go test -c -o zig-out/bin/test-go-clonetree ./clonetree
set -euo pipefail

tests=()
for test in "$@"; do tests+=("$(realpath "$test")"); done
if ! (command -v mkfs.xfs && command -v mkfs.btrfs && command -v mkfs.ext4) >/dev/null; then
  if command -v apk >/dev/null; then
    apk add -q xfsprogs btrfs-progs e2fsprogs setpriv
  else
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -yqq --no-install-recommends \
      xfsprogs btrfs-progs e2fsprogs util-linux >/dev/null
  fi
fi

work=$(mktemp -d)
chmod 755 "$work"
mounted=()
cleanup() {
  status=$?
  trap - EXIT
  for directory in "${mounted[@]}"; do umount "$directory" || exit 1; done
  rm -rf -- "$work"
  exit "$status"
}
trap cleanup EXIT

# Node and Python tests run from a copy of their package in $work, which every
# user can read. As a user, Node could not find them in GitHub's checkout.
for i in "${!tests[@]}"; do
  [[ ${tests[$i]} == *.js || ${tests[$i]} == *.py ]] || continue
  package=$(dirname "${tests[$i]}")
  copy=$work/packages/$(basename "$(dirname "$package")")-$(basename "$package")
  if [[ ! -d $copy ]]; then
    mkdir -p "$work/packages"
    cp -R "$package" "$copy"
    chmod -R a+rX "$work/packages"
  fi
  tests[i]=$copy/$(basename "${tests[$i]}")
done

# A container's /dev has a fixed set of loop devices, which others may be using.
for i in $(seq 0 63); do
  [[ -e /dev/loop$i ]] || mknod -m 660 "/dev/loop$i" b 7 "$i"
done
for filesystem in xfs btrfs ext4; do
  image=$work/$filesystem.img
  truncate -s 1G "$image"
  case $filesystem in
    xfs) mkfs.xfs -q -m reflink=1 "$image" ;;
    btrfs) mkfs.btrfs -q "$image" ;;
    ext4) mkfs.ext4 -q "$image" ;;
  esac
  mkdir "$work/$filesystem"
  mount -t "$filesystem" -o loop "$image" "$work/$filesystem"
  mounted+=("$work/$filesystem")
  chmod 1777 "$work/$filesystem"
done

failed=0
for filesystem in xfs btrfs; do
  for user in 0 1000; do
    mkdir "$work/$filesystem/$user"
    chown "$user" "$work/$filesystem/$user"
    for test in "${tests[@]}"; do
      echo "== $(basename "$test"), $filesystem, user $user"
      (
        cd "$work/$filesystem/$user"
        # Go's tests use TMPDIR. They must not be skipped for not cloning.
        export TMPDIR=$PWD CLONETREE_TEST_REQUIRE=1
        run=("$test")
        [[ $test == *.js ]] && run=(node "$test")
        [[ $test == *.py ]] && run=(python3 "$test")
        CLONEFILE_TEST_OTHER=$work/ext4 setpriv --reuid "$user" --regid "$user" \
          --clear-groups "${run[@]}"
      ) || failed=1
    done
  done
done
exit "$failed"
