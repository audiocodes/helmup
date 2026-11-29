#!/usr/bin/env bash
# pack.sh — build dist/helmup-<version>.zip, installable with `claude --plugin-dir <zip>`.
# Runs every check first and refuses to pack if any fails. Local-only files are never packed.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
VERSION=$(sed -n 's/^[[:space:]]*"version":[[:space:]]*"\([^"]*\)".*/\1/p' .claude-plugin/plugin.json | sed -n 1p)
[ -n "$VERSION" ] || { echo "pack: no version in .claude-plugin/plugin.json" >&2; exit 1; }
bash tools/check.sh "$@"
mkdir -p dist
OUT="$ROOT/dist/helmup-${VERSION}.zip"
rm -f "$OUT"
EXP="$(mktemp -d)/helmup"; trap 'rm -rf "$(dirname "$EXP")"' EXIT
bash tools/export.sh --flavor standalone --out "$EXP" >/dev/null
LIST=$(cd "$EXP" && find . -type f | sed 's#^\./##' | LC_ALL=C sort)
(cd "$EXP" && printf '%s\n' "$LIST" | zip -q -X -D "$OUT" -@)
GOT=$(unzip -Z1 "$OUT" | grep -v '/$' | LC_ALL=C sort)
if [ "$GOT" != "$LIST" ]; then
  rm -f "$OUT"
  echo "pack: the archive does not match the standalone export (< exported, > archived):" >&2
  diff <(printf '%s\n' "$LIST") <(printf '%s\n' "$GOT") | grep '^[<>]' >&2 || true
  exit 1
fi
echo "pack: wrote dist/helmup-${VERSION}.zip ($(du -h "$OUT" | cut -f1)), $(printf '%s\n' "$GOT" | grep -c .) files"
