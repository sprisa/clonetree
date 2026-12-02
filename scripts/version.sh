#!/usr/bin/env bash
# Sets the version for the next release, in version.txt and in what
# `go install github.com/sprisa/clonetree@vVERSION` needs: go.mod requires
# github.com/sprisa/clonetree/lib at vVERSION, and go.sum has its checksums.
# go.work replaces that version with ./lib, as it is not published until
# `task release` tags lib/vVERSION on the same commit as vVERSION.
#
# The checksums are for lib/ as committed. The go command computes them from a
# copy of this commit, as the Go module proxy will once lib/vVERSION is tagged.
#
# Usage: scripts/version.sh VERSION
#        scripts/version.sh --check   (fails if a file is not up to date)
set -euo pipefail

usage() { echo "usage: $0 VERSION | --check" >&2; exit 2; }
[[ $# == 1 ]] || usage
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
if [[ $1 == --check ]]; then
  version=$(tr -d '[:space:]' < version.txt)
else
  version=${1#v}
fi
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
module=github.com/sprisa/clonetree/lib

if [[ -n $(git status --porcelain -- lib LICENSE) ]]; then
  echo "Commit the changes in lib/ first: the checksums are for lib/ as committed." >&2
  exit 1
fi

work=$(mktemp -d)
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
mkdir "$work/repo"
git archive HEAD | tar -x -C "$work/repo"
git -C "$work/repo" init -q
git -C "$work/repo" add -A
git -C "$work/repo" -c user.name=clonetree -c user.email=clonetree@localhost commit -qm "v$version"
git -C "$work/repo" tag "lib/v$version"
download=$(
  cd "$work" && env GOWORK=off GOFLAGS=-modcacherw GOMODCACHE="$work/cache" \
    GOPROXY=direct GOPRIVATE="$module" GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.file://$work/repo.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/sprisa/clonetree \
    go mod download -json "$module@v$version"
) || { echo "$download" >&2; exit 1; }
sum=$(sed -n 's/^[[:space:]]*"Sum": "\(.*\)",*$/\1/p' <<< "$download")
gomod_sum=$(sed -n 's/^[[:space:]]*"GoModSum": "\(.*\)",*$/\1/p' <<< "$download")
[[ $sum == h1:* && $gomod_sum == h1:* ]] || { echo "$download" >&2; exit 1; }

# write_files DIRECTORY writes the four files there.
write_files() {
  echo "$version" > "$1/version.txt"
  go mod edit -require="$module@v$version" "$1/go.mod"
  LC_ALL=C awk -v module="$module" -v zip="$module v$version $sum" \
    -v mod="$module v$version/go.mod $gomod_sum" '
    $1 == module { next }
    !done && $1 > module { print zip; print mod; done = 1 }
    { print }
    END { if (!done) { print zip; print mod } }' "$1/go.sum" > "$work/go.sum"
  mv "$work/go.sum" "$1/go.sum"
  cat > "$1/go.work" << EOF
go $(sed -n 's/^go //p' go.mod)

use (
	.
	./lib
)

// go.mod requires the published library; build with the one in ./lib.
// scripts/version.sh sets both.
replace $module v$version => ./lib
EOF
}

if [[ $1 != --check ]]; then
  write_files .
  echo "Set version $version. Commit version.txt, go.mod, go.sum and go.work."
  exit 0
fi
mkdir "$work/check"
cp version.txt go.mod go.sum go.work "$work/check/"
write_files "$work/check"
for file in version.txt go.mod go.sum go.work; do
  cmp -s "$file" "$work/check/$file" || {
    echo "$file is not up to date for $version. Run: task version -- $version, and commit." >&2
    exit 1
  }
done
echo "Version $version is set, with checksums matching lib/."
