#!/usr/bin/env bash
#
# Generate git-cliff-style release notes from Conventional Commits since the
# previous v* tag. Output is Markdown on stdout.
#
#   Usage: scripts/release-notes.sh <new-tag> [owner/repo]
#   e.g.   scripts/release-notes.sh v1.4.0 sprisa/clonetree
#
# Commit subjects are grouped by type (feat, fix, ...). Squash-merged PR refs
# like "(#123)" are turned into links, and every entry links to its commit -
# mirroring what GitHub's --generate-notes does, but driven by commits so it
# works with a direct-to-main workflow.
set -euo pipefail

TAG="${1:?usage: release-notes.sh <new-tag> [owner/repo]}"
REPO="${2:-${RELEASE_REPO}}"
REPO_URL="https://github.com/${REPO}"
VERSION="${TAG#v}"          # image version without the leading "v"

# Pulling main does not always bring the release tags along, and v1.4.0's is on
# a commit beside main.
git fetch --quiet origin '+refs/tags/v*:refs/tags/v*'

# Previous release tag (newest v* tag that isn't the one we're cutting).
PREV="$(git tag --list 'v*' --sort=-v:refname | grep -vx "$TAG" | head -n1 || true)"
if [ -n "$PREV" ]; then
  RANGE="${PREV}..HEAD"
else
  RANGE="HEAD"   # first release: include all history
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Conventional Commit subject: type(scope)?!?: description
cc_re='^([a-zA-Z]+)(\(([^)]*)\))?(!)?:[[:space:]]+(.*)$'

# Bucket each commit into $tmp/<type>.
while IFS="$(printf '\t')" read -r subject hash; do
  [ -n "$subject" ] || continue
  # The release commits that set the version, from tag-release.sh.
  case "$subject" in "chore: release v"*) continue ;; esac

  if [[ "$subject" =~ $cc_re ]]; then
    type="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
    scope="${BASH_REMATCH[3]}"
    bang="${BASH_REMATCH[4]}"
    desc="${BASH_REMATCH[5]}"
  else
    type="other"; scope=""; bang=""; desc="$subject"
  fi

  # Only keep known types in their bucket; everything else -> other.
  case "$type" in
    feat|fix|perf|refactor|docs|style|test|build|ci|chore|revert) ;;
    *) type="other" ;;
  esac

  # Turn "(#123)" PR references into links.
  desc="$(printf '%s' "$desc" | sed -E "s@\(#([0-9]+)\)@([#\1](${REPO_URL}/pull/\1))@g")"

  line="-"
  [ -n "$scope" ] && line="$line **${scope}:**"
  line="$line ${desc}"
  [ -n "$bang" ] && line="$line **(breaking)**"
  line="$line ([\`${hash}\`](${REPO_URL}/commit/${hash}))"

  printf '%s\n' "$line" >> "$tmp/$type"
# The trailing `printf '\n'` appends a newline: git's --pretty=format omits one
# after the last commit, so otherwise `read` would drop the final entry.
done < <(git log --no-merges --reverse --pretty=format:'%s%x09%h' "$RANGE"; printf '\n')

# Emit one group (if it has any entries). Args: <type> <emoji heading>
emit() {
  if [ -s "$tmp/$1" ]; then
    printf '### %s\n\n' "$2"
    cat "$tmp/$1"
    printf '\n'
  fi
}

# Install instructions for this exact version, up top.
printf '### 📦 Install\n\n'
printf '```bash\n'
printf 'brew install sprisa/tap/clonetree\n'
printf 'npx clonetree\n'
printf 'go install github.com/sprisa/clonetree@%s\n' "$TAG"
printf '```\n\n'

# Emit groups in a fixed, git-cliff-like order.
emit feat     "🚀 Features"
emit fix      "🐛 Bug Fixes"
emit perf     "⚡ Performance"
emit refactor "🚜 Refactor"
emit docs     "📚 Documentation"
emit style    "🎨 Styling"
emit test     "🧪 Testing"
emit build    "📦 Build"
emit ci       "⚙️ CI"
emit chore    "🧹 Miscellaneous Tasks"
emit revert   "◀️ Revert"
emit other    "🔗 Other"

# Footer: compare link (or commit list for the very first release).
if [ -n "$PREV" ]; then
  printf '**Full Changelog**: %s/compare/%s...%s\n' "$REPO_URL" "$PREV" "$TAG"
else
  printf '**Full Changelog**: %s/commits/%s\n' "$REPO_URL" "$TAG"
fi
