#!/usr/bin/env bash
# scripts/ci-release-plan.sh — should the push-to-main release (.github/workflows/ci.yml, job "release")
# publish a new build for HEAD? Prints one word:
#
#   release   something the app is built from changed since the last published release
#   none      only docs, tests, design, CI or tooling changed (or every such commit opted out)
#
# It compares HEAD with the commit the latest GitHub release was built from (its body says
# "Built from `sha`"), not with the previous push. So pushes that land while a release is running
# collapse into one follow-up release, and a failed release is retried by the next push.
#
# Opt a commit out with "[skip release]" anywhere in its message (or a "Release: none" line).
# Its changes go out with the next release that something else triggers.
#
# Usage: scripts/ci-release-plan.sh [-v]   (-v explains the decision on stderr)
#   CLAWBAN_RELEASES_REPO  where releases live (default sidpremkumar/clawban). Needs gh (GH_TOKEN works).
set -euo pipefail
cd "$(dirname "$0")/.."
VERBOSE="${1:-}"
REPO=${CLAWBAN_RELEASES_REPO:-sidpremkumar/clawban}

# Paths that never change what Clawban.app contains. Extended regex, matched per file.
NOT_APP='^(docs/|design/|Tests/|\.github/|\.claude/)|\.md$|^\.gitignore$'
NOT_APP+='|^scripts/(install|publish-update|ci-release-plan)\.sh$'

say() { if [ "$VERBOSE" = "-v" ]; then printf '%s\n' "$@" >&2; fi; }

last=$(gh release view --repo "$REPO" --json body --jq .body 2>/dev/null \
  | sed -n 's/.*Built from `\([0-9a-f]*\)`.*/\1/p' | head -1 || true)
base=""
if [ -n "$last" ]; then
  base=$(git rev-parse --verify --quiet "$last^{commit}" || true)
  if [ -n "$base" ] && ! git merge-base --is-ancestor "$base" HEAD; then base=""; fi
fi
if [ -z "$base" ]; then
  say "Latest release's commit (${last:-none found}) isn't an ancestor of HEAD → release"
  echo release; exit 0
fi
say "Latest release was built from ${base:0:7}; HEAD is $(git rev-parse --short HEAD)"

for c in $(git rev-list --no-merges "$base..HEAD"); do
  # Capture first: `… | grep -q` exits early, and SIGPIPE + pipefail reads as "no match".
  files=$(git diff-tree --no-commit-id --name-only -r "$c")
  [ -n "$files" ] && grep -Eqv "$NOT_APP" <<< "$files" || continue
  msg=$(git log -1 --format=%B "$c")
  if grep -qiF '[skip release]' <<< "$msg" || grep -qiE '^[[:space:]]*release:[[:space:]]*none' <<< "$msg"; then
    say "  ${c:0:7} changes the app but opts out: $(git log -1 --format=%s "$c")"
    continue
  fi
  say "  ${c:0:7} changes the app: $(git log -1 --format=%s "$c")"
  echo release; exit 0
done
say "Nothing the app is built from changed (or every such commit opted out)"
echo none
