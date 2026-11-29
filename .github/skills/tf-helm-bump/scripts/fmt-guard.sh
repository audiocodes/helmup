#!/usr/bin/env bash
# fmt-guard.sh — prove a tfvars edit is only its own literals, using OpenTofu's own parser.
#
# Usage:
#   fmt-guard.sh --before <original.tfvars> --after <edited.tfvars> --changes <N>
#
# Both files are formatted through `tofu fmt -` (stdin → stdout, never writes a file). The
# after-file must parse, and the two formatted outputs must differ in exactly N lines each way:
# the N literals set-app rewrote. Many real tfvars files are not fmt-clean, so a plain
# `tofu fmt -check` on the edited file fails on formatting that was already there.
#
# Exit: 0 clean · 2 did not run (no tofu, bad args, baseline unparseable) · 4 edit refused
# (after-file does not parse, or the edit moved more than its literals).
# Portability: macOS /bin/bash 3.2 + BSD userland.

set -euo pipefail

BEFORE="" AFTER="" CHANGES=""
while [ $# -gt 0 ]; do
  case "$1" in
    --before)  BEFORE="${2:-}"; shift 2 ;;
    --after)   AFTER="${2:-}"; shift 2 ;;
    --changes) CHANGES="${2:-}"; shift 2 ;;
    *) echo "fmt-guard.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
if [ -z "$BEFORE" ] || [ -z "$AFTER" ] || [ -z "$CHANGES" ]; then
  echo "fmt-guard.sh: --before, --after and --changes are required" >&2
  exit 2
fi
case "$CHANGES" in
  *[!0-9]*) echo "fmt-guard.sh: --changes must be a number" >&2; exit 2 ;;
esac

TOFU="${HELMSMAN_TOFU:-tofu}"
if ! command -v "$TOFU" >/dev/null 2>&1; then
  echo "fmt-guard.sh: $TOFU not found — the check did NOT run (exit 2)." >&2
  exit 2
fi

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT

if ! "$TOFU" fmt - < "$BEFORE" > "$WORK/before" 2> "$WORK/err"; then
  echo "fmt-guard.sh: the ORIGINAL $BEFORE does not parse with $TOFU — did NOT run (exit 2):" >&2
  cat "$WORK/err" >&2
  exit 2
fi
if ! "$TOFU" fmt - < "$AFTER" > "$WORK/after" 2> "$WORK/err"; then
  echo "fmt-guard.sh: REFUSED — the edited $AFTER no longer parses with $TOFU:" >&2
  cat "$WORK/err" >&2
  exit 4
fi

set +e
diff "$WORK/before" "$WORK/after" > "$WORK/diff"
set -e
MOVED=$(awk '/^[<>]/ { n++ } END { print n + 0 }' "$WORK/diff")
WANT=$((CHANGES * 2))

if [ "$MOVED" -ne "$WANT" ]; then
  echo "fmt-guard.sh: REFUSED — expected ${CHANGES} changed line(s), the formatted files differ in $((MOVED / 2)) (${MOVED} diff lines):" >&2
  cat "$WORK/diff" >&2
  exit 4
fi
echo "fmt-guard.sh: clean — ${CHANGES} literal(s) changed, no other formatting moved, and $TOFU parses the result."
