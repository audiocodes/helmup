#!/usr/bin/env bash
# version-compare-test.sh — table test for version-check.sh's compare_versions, including SemVer
# prerelease precedence. The functions are loaded on their own; the script's main loop never runs.
# Offline. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
VC="${HERE}/../.claude/skills/helm-version-check/scripts/version-check.sh"
eval "$(sed -n -e '/^_vnum()/,/^}/p' -e '/^_prerelease_cmp()/,/^}/p' -e '/^compare_versions()/,/^}/p' "$VC")"
fail=0; n=0
while read -r cur lat want; do
  case "$cur" in ''|'#'*) continue ;; esac
  n=$((n + 1))
  got=$(compare_versions "$cur" "$lat")
  [ "$got" = "$want" ] || { fail=$((fail + 1)); echo "FAIL: $cur vs $lat -> $got, want $want"; }
done <<'CASES'
# current      latest         want
1.2.3          1.2.3          same
1.2.3          1.2.4          patch
1.2.3          1.3.0          minor
1.2.3          2.0.0          major
1.2.4          1.2.3          ahead
3.4.7          3.4.10         patch
1.2.3-rc.1     1.2.3          patch
1.2.3          1.2.3-rc.1     ahead
1.2.3-rc.1     1.2.3-rc.2     patch
1.2.3-rc.2     1.2.3-rc.1     ahead
1.2.3-alpha    1.2.3-alpha.1  patch
1.2.3-alpha.1  1.2.3-alpha.beta patch
1.2.3-beta.2   1.2.3-beta.11  patch
1.2.3-rc.1     1.2.3-rc.1+b7  same
1.2.3+b1       1.2.3+b2       same
1.2.3-rc.1     1.3.0          minor
CASES
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
