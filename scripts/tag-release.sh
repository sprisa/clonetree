#!/usr/bin/env bash
# Releases vVERSION from the latest main: commits the release on main, and tags
# it. VERSION is version.txt's, which may be changed locally but not committed.
#
# The release commit sets the version everywhere that has it: version.txt,
# build.zig.zon, lib/rust/Cargo.toml, the Node packages' package.json, and
# go.mod's requirement of github.com/sprisa/clonetree/lib. go.work.sum gets
# that version's go.mod hash, which Go would otherwise add on the next build.
# The commit is tagged both vVERSION and lib/vVERSION, so `go install
# github.com/sprisa/clonetree@vVERSION` builds with the library from the same
# commit. Until then, main requires the last published library, as vVERSION does
# not exist before this tags it. go.work builds the CLI with ./lib either way.
#
# It pushes main and both tags at once, or none of them. It does not change the
# checkout, so a detached checkout works too; `task release` then moves it to
# the release commit, to publish from. The commit has HEAD's dates, so the same
# main always gives the same commit, and running it again after a push changes
# nothing.
#
# Usage: scripts/tag-release.sh [--check] VERSION
#   --check only checks that HEAD is the latest main, that version.txt is the
#   only local change, and that the tags are free.
set -euo pipefail

check=
if [[ ${1:-} == --check ]]; then
  check=1
  shift
fi
[[ $# == 1 && $1 =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: $0 [--check] VERSION" >&2; exit 2; }
version=v${1#v}
module=github.com/sprisa/clonetree/lib
cd "$(dirname "$0")/.."

if [[ $(tr -d '[:space:]' < version.txt) != "${version#v}" ]]; then
  echo "version.txt does not have ${version#v}." >&2
  exit 1
fi
if [[ -n $(git status --porcelain | grep -v '^ M version.txt$' || true) ]]; then
  git status --short >&2
  echo "Commit or remove these changes first. Only version.txt may be changed." >&2
  exit 1
fi

# The release commit: HEAD, with the version set in each file.
head=$(git rev-parse HEAD)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
packages=(build.zig.zon lib/rust/Cargo.toml)
while read -r file; do packages+=("$file"); done < <(git ls-tree -r --name-only HEAD lib/node | grep '/package\.json$')
files=(version.txt go.mod go.work.sum "${packages[@]}")
for file in "${files[@]}"; do mkdir -p "$(dirname "$work/new/$file")"; done
echo "${version#v}" > "$work/new/version.txt"
git show HEAD:go.mod > "$work/new/go.mod"
go mod edit -require="$module@$version" "$work/new/go.mod"
# Go's go.mod hash: the SHA-256, in base64, of the line "<SHA-256 in hex>  go.mod".
modhash=$(printf '%s  go.mod\n' "$(git show HEAD:lib/go.mod | shasum -a 256 | cut -d' ' -f1)" |
  openssl dgst -sha256 -binary | base64)
{
  git show HEAD:go.work.sum | grep -v "^$module v[^ ]*/go.mod " || true
  echo "$module $version/go.mod h1:$modhash"
} | LC_ALL=C sort > "$work/new/go.work.sum"
# The first version line is the package's own, in each file: .version = "..." in
# build.zig.zon, version = "..." in Cargo.toml, and "version": "..." in JSON.
for file in "${packages[@]}"; do
  git show "HEAD:$file" | awk -v version="${version#v}" '
    !done && /^[[:space:]]*\.?version = "/ { sub(/"[^"]*"/, "\"" version "\""); done = 1 }
    !done && /^[[:space:]]*"version": "/ { sub(/: "[^"]*"/, ": \"" version "\""); done = 1 }
    { print }' > "$work/new/$file"
  grep -qE "version\"?( =|:) \"${version#v}\"" "$work/new/$file" || {
    echo "Could not find the version in $file." >&2
    exit 1
  }
done
export GIT_INDEX_FILE=$work/index
git read-tree HEAD
for file in "${files[@]}"; do
  git update-index --cacheinfo "100644,$(git hash-object -w "$work/new/$file"),$file"
done
tree=$(git write-tree)
unset GIT_INDEX_FILE
if [[ $tree == "$(git rev-parse 'HEAD^{tree}')" ]]; then
  commit=$head
else
  date=$(git log -1 --format=%cI HEAD)
  commit=$(
    GIT_AUTHOR_DATE=$date GIT_COMMITTER_DATE=$date \
      git commit-tree "$tree" -p HEAD -m "chore: release $version"
  )
fi

remote=$(git ls-remote origin refs/heads/main "refs/tags/$version" "refs/tags/lib/$version")
at() { awk -v ref="$1" '$2 == ref { print $1 }' <<< "$remote"; }
push=()
main=$(at refs/heads/main)
if [[ $main == "$head" && $commit != "$head" ]]; then
  push+=("$commit:refs/heads/main")
elif [[ $main != "$commit" ]]; then
  echo "Release from the latest main, ${main:0:12}; this is ${head:0:12}. Run: sl pull && sl goto main" >&2
  exit 1
fi
for tag in "$version" "lib/$version"; do
  tagged=$(at "refs/tags/$tag")
  if [[ -z $tagged ]]; then
    push+=("$commit:refs/tags/$tag")
  elif [[ $tagged != "$commit" ]]; then
    echo "$tag already tags ${tagged:0:12}, not this release's ${commit:0:12}." >&2
    exit 1
  fi
done
if [[ -n $check ]]; then
  echo "Ready to release $version from main ${head:0:12}."
  exit 0
fi
if [[ ${#push[@]} -gt 0 ]]; then
  git push --quiet --atomic origin "${push[@]}"
fi
echo "Released $version: main and the tags $version and lib/$version are at ${commit:0:12}."
