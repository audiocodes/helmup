#!/usr/bin/env bash
# pack-files.sh — print the tracked files the plugin ships, sorted; pack.sh zips exactly this.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
TARGETS=$(grep -ho '"\${ROOT}/[^"]*"' bin/* | sed 's#^"\${ROOT}/##; s#"$##')
PATHS=".claude-plugin bin skills hooks lib LICENSE NOTICE README.md CHANGELOG.md .claude/skills/shared/helm-repo.sh $TARGETS"
LIST=$(git ls-files -- $PATHS 2>/dev/null || true)
[ -n "$LIST" ] || LIST=$(find $PATHS -type f ! -name '.DS_Store')
[ -n "$LIST" ] || { echo "pack-files: nothing to ship" >&2; exit 1; }
printf '%s\n' "$LIST" | LC_ALL=C sort -u
