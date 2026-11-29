#!/usr/bin/env bash
# release-check.sh — the plugin's release rules for HEAD: [--base <rev>] [--skills-version <v>].
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
BASE=HEAD~1; SKILLS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE=${2:-}; shift 2 ;;
    --skills-version) SKILLS=${2:-}; shift 2 ;;
    *) echo "release-check: unknown argument: $1" >&2; exit 1 ;;
  esac
done
failed=0
fail() { echo "release-check: FAIL: $*"; failed=1; }
warn() { echo "release-check: warning: $*"; }

version_at() { git show "$1:.claude-plugin/plugin.json" 2>/dev/null | sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' | sed -n 1p; }
# vgt A B: true when version A is above B (numeric X.Y.Z; an empty B is below everything).
vgt() {
  [ -n "$2" ] || return 0
  awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, ".")
    for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'
}
unreleased() { # $1 = rev; the body of the "## Unreleased" section
  git show "$1:CHANGELOG.md" 2>/dev/null | awk '/^## /{ on = ($0 == "## Unreleased"); next } on'
}

git rev-parse -q --verify "${BASE}^{commit}" >/dev/null || { echo "release-check: no base commit ${BASE}; nothing to compare"; exit 0; }
OLD=$(version_at "$BASE"); NEW=$(version_at HEAD)
[ -n "$NEW" ] || { fail "no version in .claude-plugin/plugin.json"; exit 1; }
CHANGED=$(git diff --name-only --no-renames "$BASE" HEAD)
TAG=$(git tag -l 'plugin-v*' | sed 's/^plugin-v//' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' \
  | awk -F. '{ printf "%09d %09d %09d %s\n", $1, $2, $3, $0 }' | LC_ALL=C sort | tail -1 | cut -d' ' -f4)

if [ "$NEW" = "$OLD" ]; then
  layer=$(printf '%s\n' "$CHANGED" | grep -E '^(bin|skills|hooks|lib/helmup)/' || true)
  if [ -n "$layer" ]; then
    added=$(diff <(unreleased "$BASE") <(unreleased HEAD) | grep '^> ' | grep -v '^> *$' || true)
    [ -n "$added" ] || fail "this commit changes the plugin ($(printf '%s\n' "$layer" | sed -n 1p) ...) but adds no line under \"## Unreleased\" in CHANGELOG.md"
  fi
  [ "$failed" -eq 0 ] && echo "release-check: ok (no release; plugin ${NEW})"
  exit "$failed"
fi

other=$(printf '%s\n' "$CHANGED" | grep -vE '^(\.claude-plugin/plugin\.json|CHANGELOG\.md|docs/roadmap/missions/[^/]+\.md)$' || true)
[ -z "$other" ] || fail "a release commit (${OLD} -> ${NEW}) touches only .claude-plugin/plugin.json, CHANGELOG.md and mission files; it also changes: $(printf '%s ' $other)"
vgt "$NEW" "$OLD" || fail "the new version ${NEW} is not above ${OLD}"
vgt "$NEW" "$TAG" || fail "the new version ${NEW} is not above the newest release tag plugin-v${TAG}"
[ -z "$SKILLS" ] || vgt "$NEW" "$SKILLS" || fail "the new version ${NEW} is not above devops-helmup ${SKILLS} on the internal skills repo master"
git show "HEAD:CHANGELOG.md" | grep -qxE "## ${NEW//./\\.} — [0-9]{4}-[0-9]{2}-[0-9]{2}" \
  || fail "CHANGELOG.md has no \"## ${NEW} — YYYY-MM-DD\" heading"
! git show "${BASE}:CHANGELOG.md" 2>/dev/null | grep -qE "^## ${NEW//./\\.}( |$)" \
  || fail "CHANGELOG.md already had a ${NEW} section before this commit"
[ -z "$(unreleased HEAD | grep -v '^[[:space:]]*$')" ] \
  || fail "\"## Unreleased\" still has content: a release turns it into \"## ${NEW} — <date>\""
if [ -n "$SKILLS" ] && [ -n "$TAG" ] && vgt "$TAG" "$SKILLS"; then
  warn "the previous release ${TAG} never reached the internal skills repo (it has ${SKILLS}); its sync change may still be open or abandoned"
fi
[ "$failed" -eq 0 ] && echo "release-check: ok (release ${OLD} -> ${NEW})"
exit "$failed"
