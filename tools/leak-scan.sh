#!/usr/bin/env bash
# leak-scan.sh — refuse to ship personal paths, keys or tokens.
# Generic patterns live here. Organisation-specific terms (internal hostnames, product names)
# go in .leak-patterns.local — one extended regex per line, '#' for comments — which is
# git-ignored so the list itself is never published.
# Exit: 0 clean, 1 findings. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PATTERNS='(^|[^A-Za-z0-9_])/Users/[A-Za-z0-9._@-]+/
(^|[^A-Za-z0-9_])/home/[a-z][a-z0-9._-]*/
-----BEGIN [A-Z ]*PRIVATE KEY-----
gh[pousr]_[A-Za-z0-9]{30,}
AKIA[0-9A-Z]{16}
xox[baprs]-[A-Za-z0-9-]{10,}
sk-ant-[A-Za-z0-9_-]{20,}
[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.(com|net|org|io|co)([^A-Za-z]|$)'

LOCAL=""
if [ -f .leak-patterns.local ]; then
  LOCAL=$(grep -v '^[[:space:]]*#' .leak-patterns.local | grep -v '^[[:space:]]*$')
fi

FILES=$(git ls-files 2>/dev/null || true)
[ -z "$FILES" ] && FILES=$(find . -type f ! -path './.git/*' ! -name '.leak-patterns.local' | sed 's#^\./##')

found=0
# Generic patterns scan every tracked file; local patterns scan only what tools/pack-files.sh ships.
scan() {
  OLDIFS=$IFS; IFS='
'
  for pat in $2; do
    for f in $3; do
      case "$f" in LICENSE|.leak-patterns.local|tools/leak-scan.sh) continue ;; esac
      [ -f "$f" ] || continue
      hits=$(grep -nEi -- "$pat" "$f" 2>/dev/null | grep -v 'leak-scan: ignore' || true)
      if [ -n "$hits" ]; then
        found=1
        printf '%s\n' "$hits" | sed "s#^#LEAK[$1] ${f}:#" | cut -c1-200
      fi
    done
  done
  IFS=$OLDIFS
}

scan generic "$PATTERNS" "$FILES"
if [ -n "$LOCAL" ]; then
  SHIPPED=$(bash tools/pack-files.sh) || SHIPPED=""
  [ -n "$SHIPPED" ] || { echo "leak-scan: tools/pack-files.sh listed nothing, local patterns not run"; exit 1; }
  scan local "$LOCAL" "$SHIPPED"
fi

if [ "$found" -eq 0 ]; then echo "leak-scan: clean"; exit 0; fi
echo "leak-scan: findings above — remove them, or mark a deliberate example line with 'leak-scan: ignore'"
exit 1
