#!/usr/bin/env bash
# version-check-parse-test.sh — Chart.yaml dependency scalars lose a trailing YAML comment
# (`repository: https://x # upstream`) but keep a # inside quotes. helm is a stand-in that answers
# nothing, so every dependency is unreachable and only the parsed fields are checked.
# Offline. Writes only under mktemp -d. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
VC="${HERE}/../.claude/skills/helm-version-check/scripts/version-check.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/c"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/helm"; chmod +x "$TMP/bin/helm"
printf 'apiVersion: v2\nname: w\nversion: 0.1.0\ndependencies:\n  - name: redis   # cache\n    version: "1.2.3" # pinned\n    repository: https://charts.example.invalid # upstream\n  - name: other\n    version: 2.0.0\n    repository: "oci://r.example.invalid/x#y"\n' > "$TMP/c/Chart.yaml"
out=$(PATH="$TMP/bin:$PATH" bash "$VC" --dir "$TMP/c" --format brief 2>/dev/null)
json=$(PATH="$TMP/bin:$PATH" bash "$VC" --dir "$TMP/c" --format json 2>/dev/null)
fail=0; n=0
check() { n=$((n + 1)); if printf '%s\n' "$2" | grep -qF -- "$3"; then :; else fail=$((fail + 1)); echo "FAIL: $1 (wanted '$3')"; fi; }
check "a commented name and quoted version parse"  "$out"  "redis 1.2.3("
check "a commented URL loses the comment"          "$json" '"https://charts.example.invalid"'
check "a quoted # is kept"                         "$json" '"oci://r.example.invalid/x#y"'
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
