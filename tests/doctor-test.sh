#!/usr/bin/env bash
# doctor-test.sh — helmup-doctor warns when a second helmup plugin puts helmup-* on PATH.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
D="${HERE}/../bin/helmup-doctor"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
n=0; fail=0
check() { n=$((n + 1)); if eval "$2"; then :; else fail=$((fail + 1)); echo "FAIL: $1"; fi; }

mkdir -p "$TMP/other dir/bin" "$TMP/other dir/.claude-plugin"
printf '#!/bin/sh\nexit 0\n' > "$TMP/other dir/bin/helmup-doctor"; chmod +x "$TMP/other dir/bin/helmup-doctor"
printf '{\n  "name": "devops-helmup",\n  "version": "9.9.9"\n}\n' > "$TMP/other dir/.claude-plugin/plugin.json"

out=$(PATH="$TMP/other dir/bin:${HERE}/../bin:/usr/bin:/bin" bash "$D" --quiet 2>&1)
check "a second plugin on PATH is named, with its version" 'printf "%s" "$out" | grep -q "two helmup plugins are installed: .*devops-helmup 9.9.9"'
check "the warning shows in --quiet" 'printf "%s" "$out" | grep -q "^! plugins"'
check "the warning does not say the skills run whichever copy is first" \
  '! printf "%s" "$out" | grep -q "clash, and whichever" && printf "%s" "$out" | grep -q "skills run their own plugin"'

out=$(PATH="${HERE}/../bin:${HERE}/../bin:/usr/bin:/bin" bash "$D" --quiet 2>&1)
check "its own bin/, listed twice, is not a second plugin" '! printf "%s" "$out" | grep -q "two helmup plugins"'

ln -s "${HERE}/../bin" "$TMP/link"
out=$(PATH="$TMP/link:/usr/bin:/bin" bash "$D" --quiet 2>&1)
check "a symlink to its own bin/ is not a second plugin" '! printf "%s" "$out" | grep -q "two helmup plugins"'

[ "$fail" -eq 0 ] && echo "RESULT: PASS — ${n} check(s)" || { echo "RESULT: FAIL — ${fail} of ${n}"; exit 1; }
