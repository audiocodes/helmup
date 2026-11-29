#!/usr/bin/env bash
# check-comments.sh — resolve helmsman-commentcheck and run it over a produced values document.
#
# Usage:
#   check-comments.sh --produced <f> [--base <f>] [--target-version <v>] [--advisory-only] [--json]
#
# Resolution order, and no other:
#   1. $HELMSMAN_COMMENTCHECK        — an explicit path wins over everything
#   2. helmsman-commentcheck on PATH — the executor image installs it; `make install-tools` on a desktop
#   3. neither                       — exit 2 ("the check did not run"), never 0
#
# Exit codes are the binary's own, forwarded unchanged: 0 clean, 3 advisory, 4 blocking, 2 usage/IO.
# No classification and no remapping: the grading map lives in Go (cmd/commentcheck/main.go).
# Portability: macOS /bin/bash 3.2 + BSD userland — no declare -A, no mapfile, no grep -P, no \s.

set -euo pipefail

if [ -n "${HELMSMAN_COMMENTCHECK:-}" ]; then
  # A bare exec on a stale path exits 126/127, codes the binary never emits and no caller branches on.
  if [ ! -f "${HELMSMAN_COMMENTCHECK}" ] || [ ! -x "${HELMSMAN_COMMENTCHECK}" ]; then
    echo "check-comments.sh: HELMSMAN_COMMENTCHECK=${HELMSMAN_COMMENTCHECK} is not an executable file." >&2
    echo "The check did NOT run: this is exit 2, and may never be reported as a clean check." >&2
    exit 2
  fi
  exec "${HELMSMAN_COMMENTCHECK}" "$@"
fi

if command -v helmsman-commentcheck >/dev/null 2>&1; then
  exec helmsman-commentcheck "$@"
fi

echo "check-comments.sh: comment checker unavailable — set HELMSMAN_COMMENTCHECK, or put" >&2
echo "helmsman-commentcheck on PATH (make install-tools in the Go checkout)." >&2
echo "The check did NOT run: this is exit 2, and may never be reported as a clean check." >&2
exit 2
