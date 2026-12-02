#!/usr/bin/env bash
# Tags release vVERSION, from the latest main.
#
# The tags point at a commit made for the release, on top of main, whose go.mod
# requires github.com/sprisa/clonetree/lib at vVERSION. The commit is tagged
# both vVERSION and lib/vVERSION, so `go install
# github.com/sprisa/clonetree@vVERSION` builds with the library from the same
# commit. main itself requires no version: go.work builds the CLI with ./lib.
#
# The checkout does not change, so a detached checkout works too. The commit has
# HEAD's dates, so the same main always gives the same commit, and running it
# again leaves tags that already point at it alone.
#
# Usage: scripts/tag-release.sh [--check] VERSION
#   --check only checks that HEAD is the latest main, that nothing is changed
#   locally, and that the tags are free.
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

head=$(git rev-parse HEAD)
main=$(git ls-remote origin refs/heads/main | cut -f 1)
if [[ $head != "$main" ]]; then
  echo "Release from the latest main, ${main:0:12}; this is ${head:0:12}. Run: sl pull && sl goto main" >&2
  exit 1
fi
if [[ -n $(git status --porcelain) ]]; then
  git status --short >&2
  echo "Commit or remove these changes first." >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git show HEAD:go.mod > "$work/go.mod"
go mod edit -require="$module@$version" "$work/go.mod"
export GIT_INDEX_FILE=$work/index
git read-tree HEAD
git update-index --cacheinfo "100644,$(git hash-object -w "$work/go.mod"),go.mod"
date=$(git log -1 --format=%cI HEAD)
commit=$(
  GIT_AUTHOR_DATE=$date GIT_COMMITTER_DATE=$date git commit-tree "$(git write-tree)" -p HEAD \
    -m "release: $version" -m "Require $module $version, which is lib/ in this commit."
)
unset GIT_INDEX_FILE

push=()
tags=$(git ls-remote origin "refs/tags/$version" "refs/tags/lib/$version")
for tag in "$version" "lib/$version"; do
  tagged=$(awk -v ref="refs/tags/$tag" '$2 == ref { print $1 }' <<< "$tags")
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
  git push --quiet origin "${push[@]}"
fi
echo "Tagged $version and lib/$version: ${commit:0:12}, on top of main ${head:0:12}."
