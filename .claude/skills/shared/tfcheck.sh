#!/usr/bin/env bash
# tfcheck.sh — resolve helmsman-tfcheck and run it (tfvars app-list inventory and surgical edits).
#
# Usage:
#   tfcheck.sh inventory   --root <iac> [--glob <p>]... [--var apps] [--attr <a>]... [--values-dir <d>] [--json]
#   tfcheck.sh set-app     --file <tfvars> --app <name> [--version <v>] [--values <f>] [--dry-run] [--json]
#   tfcheck.sh fork-values --values-dir <d> --from <f> --version <v> [--json]
#
# Resolution order, and no other:
#   1. $HELMSMAN_TFCHECK        — an explicit path wins over everything
#   2. helmsman-tfcheck on PATH — the executor image installs it; `make install-tools` on a desktop
#   3. neither                  — exit 2 ("did not run"), never 0
#
# Exit codes are the binary's own, forwarded unchanged: 0 ok, 2 usage/IO, 3 partial inventory,
# 4 edit refused. Portability: macOS /bin/bash 3.2 + BSD userland.

set -euo pipefail

if [ -n "${HELMSMAN_TFCHECK:-}" ]; then
  if [ ! -f "${HELMSMAN_TFCHECK}" ] || [ ! -x "${HELMSMAN_TFCHECK}" ]; then
    echo "tfcheck.sh: HELMSMAN_TFCHECK=${HELMSMAN_TFCHECK} is not an executable file — did NOT run (exit 2)." >&2
    exit 2
  fi
  exec "${HELMSMAN_TFCHECK}" "$@"
fi

if command -v helmsman-tfcheck >/dev/null 2>&1; then
  exec helmsman-tfcheck "$@"
fi

echo "tfcheck.sh: helmsman-tfcheck unavailable — set HELMSMAN_TFCHECK, or put it on PATH" >&2
echo "(make install-tools in the Go checkout). Did NOT run (exit 2)." >&2
exit 2
