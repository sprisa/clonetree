#!/usr/bin/env bash
# Installs this machine's release archive, npm packages and Homebrew bottle,
# and checks that each runs `clonetree help`. CI runs it on Linux amd64 and arm64
# and on Apple Silicon Macs.
#
# Usage: scripts/smoke-packages.sh DIST
#
# DIST has GoReleaser's archives, the bottles from scripts/homebrew-bottles.mjs,
# and npm-packs/ with `npm pack` of each package in dist/npm. Homebrew is
# skipped where brew is not installed.
set -euo pipefail

[[ $# == 1 ]] || { echo "usage: $0 DIST" >&2; exit 2; }
dist=$(cd "$1" && pwd)
version=$(tr -d '[:space:]' < "$(dirname "$0")/../version.txt")
os=$(uname -s)
case $(uname -m) in
  arm64 | aarch64) arch=arm64 npm_arch=arm64 ;;
  x86_64) arch=x86_64 npm_arch=amd64 ;;
  *) echo "Releases do not support $(uname -m)" >&2; exit 1 ;;
esac
npm_os=$(tr '[:upper:]' '[:lower:]' <<< "$os")

work=$(mktemp -d)
cleanup() {
  if [[ -n ${tap:-} ]]; then
    brew uninstall --formula local/clonetree-smoke/clonetree > /dev/null 2>&1 || true
    rm -rf "$tap"
    rmdir "$(dirname "$tap")" 2> /dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# check NAME COMMAND...: the command is clonetree, however it was installed.
check() {
  local name=$1
  shift
  "$@" help > "$work/help.txt"
  grep -q 'new <id>' "$work/help.txt" || {
    cat "$work/help.txt"
    echo "$name: help does not list the commands" >&2
    exit 1
  }
  local got
  got=$("$@" --version)
  [[ $got == "clonetree version $version" ]] || { echo "$name: --version printed: $got" >&2; exit 1; }
  echo "ok: $name"
}

# The release archive.
mkdir "$work/archive"
tar -xzf "$dist/clonetree_${os}_${arch}.tar.gz" -C "$work/archive"
check "archive clonetree_${os}_${arch}.tar.gz" "$work/archive/clonetree"

# npm: the main package, and this platform's, which it would get as an optional
# dependency. Installing them explicitly keeps npm from fetching published ones.
mkdir "$work/npm"
(
  cd "$work/npm"
  npm init -y > /dev/null
  npm install --omit=optional --no-audit --no-fund --silent \
    "$dist/npm-packs/clonetree-$version.tgz" \
    "$dist/npm-packs/clonetree_${npm_os}-${npm_arch}-$version.tgz"
  check "npm clonetree_${npm_os}-${npm_arch}" npx --no-install clonetree
)

# Homebrew: pour this platform's bottle from a temporary local tap.
if ! command -v brew > /dev/null; then
  echo "skipped: Homebrew is not installed"
  exit 0
fi
if [[ $os == Linux ]]; then
  bottle=$dist/clonetree-$version.${arch}_linux.bottle.tar.gz
elif [[ $arch == arm64 ]]; then
  bottle=$(ls "$dist"/clonetree-"$version".arm64_*.bottle.tar.gz | grep -v _linux)
else
  bottle=$(ls "$dist"/clonetree-"$version".*.bottle.tar.gz | grep -v -e '\.arm64_' -e '_linux\.')
fi
tag=${bottle#"$dist/clonetree-$version."}
tag=${tag%.bottle.tar.gz}
sha() { shasum -a 256 "$1" | cut -d ' ' -f 1; }
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1
# A tap is a directory. `brew tap-new` would also turn on developer mode.
tap=$(brew --repository)/Library/Taps/local/homebrew-clonetree-smoke
mkdir -p "$tap/Formula"
cat > "$tap/Formula/clonetree.rb" << EOF
class Clonetree < Formula
  desc "Copy-on-write snapshots of directories"
  homepage "https://github.com/sprisa/clonetree"
  url "file://$dist/clonetree_${os}_${arch}.tar.gz"
  version "$version"
  sha256 "$(sha "$dist/clonetree_${os}_${arch}.tar.gz")"
  license "MPL-2.0"

  bottle do
    root_url "file://$dist"
    sha256 cellar: :any_skip_relocation, $tag: "$(sha "$bottle")"
  end

  def install
    bin.install "clonetree"
  end
end
EOF
brew install --formula local/clonetree-smoke/clonetree > "$work/brew.txt" 2>&1 || {
  cat "$work/brew.txt"
  exit 1
}
grep -q 'Pouring' "$work/brew.txt" || {
  cat "$work/brew.txt"
  echo "Homebrew built clonetree instead of pouring the $tag bottle" >&2
  exit 1
}
check "Homebrew bottle $tag" "$(brew --prefix)/bin/clonetree"
