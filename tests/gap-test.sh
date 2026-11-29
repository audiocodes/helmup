#!/usr/bin/env bash
# gap-test.sh — fixture test for lib/helmup/gap.sh and bin/helmup-gap. Offline; needs no helm.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
GAP="${HERE}/../lib/helmup/gap.sh"
SHIM="${HERE}/../bin/helmup-gap"
F="${HERE}/fixtures/gap"
fail=0; n=0
expect() { # description, want-line, args...
  local d="$1" want="$2"; shift 2
  n=$((n + 1))
  local out; out=$(bash "$GAP" "$@" 2>&1)
  if ! printf '%s\n' "$out" | grep -qxF -- "$want"; then
    fail=$((fail + 1)); echo "FAIL: $d (wanted line '$want')"; printf '%s\n' "$out" | sed 's/^/    /'
  fi
}
rc_is() { # description, want-rc, command...
  local d="$1" want="$2"; shift 2
  n=$((n + 1))
  "$@" >/dev/null 2>&1; local rc=$?
  [ "$rc" -eq "$want" ] || { fail=$((fail + 1)); echo "FAIL: $d (exit $rc, wanted $want)"; }
}
TM="$F/two-majors.txt"
expect "two majors: the newest of each earlier major" "GAP_STOPS=5.51.6 6.11.1"  --current 5.4.2 --target 7.3.0 --listing "$TM"
expect "two majors: the count"                        "GAP_CROSSED=2"            --current 5.4.2 --target 7.3.0 --listing "$TM"
expect "two majors: the step labels"                  "GAP_FROM=5"               --current 5.4.2 --target 7.3.0 --listing "$TM"
expect "two majors: the line" "GAP_LINE=Gap: crosses 2 majors (5 -> 7). Recommended first stop: 5.51.6 (rule of thumb)" --current 5.4.2 --target 7.3.0 --listing "$TM"
expect "a prerelease is never a stop"                 "GAP_STOPS=5.51.6 6.11.1"  --current 5.4.2 --target 7.3.0 --listing "$TM"
expect "a stop is never newer than the target"        "GAP_STOPS=5.51.6"         --current 5.4.2 --target 6.0.0 --listing "$TM"
expect "same major: none"                             "GAP_LINE=Gap: none (same major)" --current 5.4.2 --target 5.51.6 --listing "$TM"
expect "same major: no stops"                         "GAP_STOPS="               --current 5.4.2 --target 5.51.6 --listing "$TM"
expect "same major needs no listing"                  "GAP_STATUS=ok"            --current 5.4.2 --target 5.51.6 --helm-repo oci://r.example/charts --chart-name app
expect "already the newest of its major" "GAP_LINE=Gap: crosses 1 major (5 -> 6). No earlier stop: 5.51.6 is the newest 5.x (rule of thumb)" --current 5.51.6 --target 6.11.1 --listing "$TM"
expect "a skipped major gets no stop"                 "GAP_STOPS=5.51.6"         --current 5.4.2 --target 7.3.0 --listing "$F/skipped-major.txt"
expect "a v prefix is kept as listed"                 "GAP_STOPS=v1.17.0"        --current v1.16.1 --target v2.1.0 --listing "$F/v-prefix.txt"
expect "a truncated listing is not checked"           "GAP_STATUS=not-checked (listing truncated)" --current 5.4.2 --target 7.3.0 --listing "$F/truncated.txt"
expect "the count is still given when not checked" "GAP_LINE=Gap: crosses 2 majors (5 -> 7). Stops not checked (listing truncated)" --current 5.4.2 --target 7.3.0 --listing "$F/truncated.txt"
expect "a listing with no rows is unavailable"        "GAP_STATUS=not-checked (listing unavailable)" --current 5.4.2 --target 7.3.0 --listing "$F/empty.txt"
expect "an OCI registry is not checked"               "GAP_STATUS=not-checked (OCI registry)" --current 5.4.2 --target 7.3.0 --helm-repo oci://r.example/charts --chart-name app
ZX="$F/zero-x.txt"
ZL="before 1.0 any minor release may break"
expect "0.x: each minor is a step"                    "GAP_STOPS=0.25.9 0.26.0 0.30.1 0.31.2" --current 0.25.1 --target 0.32.0 --listing "$ZX"
expect "0.x: the count"                               "GAP_CROSSED=7"            --current 0.25.1 --target 0.32.0 --listing "$ZX"
expect "0.x: the step labels"                         "GAP_FROM=0.25"            --current 0.25.1 --target 0.32.0 --listing "$ZX"
expect "0.x: the line" "GAP_LINE=Gap: crosses 7 minor versions of a 0.x chart (0.25 -> 0.32); $ZL. Recommended first stop: 0.25.9 (rule of thumb)" --current 0.25.1 --target 0.32.0 --listing "$ZX"
expect "0.x: same minor is none"                      "GAP_LINE=Gap: none (same minor of a 0.x chart)" --current 0.25.1 --target 0.25.9 --listing "$ZX"
expect "0.x: already the newest of its minor" "GAP_LINE=Gap: crosses 1 minor version of a 0.x chart (0.25 -> 0.26); $ZL. No earlier stop: 0.25.9 is the newest 0.25.x (rule of thumb)" --current 0.25.9 --target 0.26.0 --listing "$ZX"
expect "0.x: the count is given when not checked" "GAP_LINE=Gap: crosses 7 minor versions of a 0.x chart (0.25 -> 0.32); $ZL. Stops not checked (OCI registry)" --current 0.25.1 --target 0.32.0 --helm-repo oci://r.example/charts --chart-name app
expect "leaving 0.x: the later minors are stops"      "GAP_STOPS=0.31.2 0.32.0"  --current 0.31.0 --target 1.1.0 --listing "$ZX"
expect "leaving 0.x: the count"                       "GAP_CROSSED=2"            --current 0.31.0 --target 1.1.0 --listing "$ZX"
expect "leaving 0.x: the line" "GAP_LINE=Gap: crosses from 0.x to 1.x (0.31 -> 1); $ZL. Recommended first stop: 0.31.2 (rule of thumb)" --current 0.31.0 --target 1.1.0 --listing "$ZX"
expect "leaving 0.x: a v prefix" "GAP_LINE=Gap: crosses from 0.x to 1.x (0.16 -> 1); $ZL. No earlier stop: v0.16.1 is the newest 0.16.x (rule of thumb)" --current v0.16.1 --target v1.2.0 --listing "$F/v-prefix.txt"
rc_is "a downgrade is refused"            1 bash "$GAP" --current 6.0.0 --target 5.0.0 --listing "$TM"
rc_is "the same version is refused"       1 bash "$GAP" --current 6.0.0 --target 6.0.0 --listing "$TM"
rc_is "an unparseable version is refused" 1 bash "$GAP" --current latest --target 6.0.0 --listing "$TM"
rc_is "a missing argument is refused"     1 bash "$GAP" --current 6.0.0
rc_is "the shim refuses --listing"        1 bash "$SHIM" --current 5.4.2 --target 7.3.0 --listing "$TM"
rc_is "the shim answers --help"           0 bash "$SHIM" --help
# gap.sh reaches discover.sh by this path; the export rewrites it, so this proves the copy ships it.
n=$((n + 1)); [ -f "${HERE}/../.claude/skills/helm-chart-discover/scripts/discover.sh" ] || { fail=$((fail + 1)); echo "FAIL: discover.sh is not where gap.sh runs it"; }
n=$((n + 1)); grep -qF '/.claude/skills/helm-chart-discover/scripts/discover.sh' "$GAP" || { fail=$((fail + 1)); echo "FAIL: gap.sh no longer names discover.sh's path"; }
echo ""
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
