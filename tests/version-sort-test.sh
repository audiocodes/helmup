#!/usr/bin/env bash
# version-sort-test.sh — discover.sh lists versions newest first by SemVer precedence, prereleases
# included (--include-prereleases): rc.10 above rc.9, a release above its prereleases, numeric
# identifiers below alphanumeric ones, build metadata ignored. The functions are loaded on their
# own; discover's main flow never runs. Offline. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DS="${HERE}/../.claude/skills/helm-chart-discover/scripts/discover.sh"
eval "$(sed -n -e '/^_is_prerelease()/,/^}/p' -e '/^_filter_and_sort_versions()/,/^}/p' "$DS")"
INCLUDE_PRERELEASES=true
got=$(printf '%s\t-\n' 1.2.3-rc.1 1.2.3-rc.10 1.2.3 1.2.3-rc.9 v1.10.0 1.2.3-beta 1.2.3-alpha.1 \
        1.2.3-alpha 1.2.3-alpha.beta 1.9.0 2.0.0-rc.1+build.5 0.9.0 \
      | _filter_and_sort_versions | cut -f1 | tr '\n' ' ')
want="2.0.0-rc.1+build.5 v1.10.0 1.9.0 1.2.3 1.2.3-rc.10 1.2.3-rc.9 1.2.3-rc.1 1.2.3-beta 1.2.3-alpha.beta 1.2.3-alpha.1 1.2.3-alpha 0.9.0 "
INCLUDE_PRERELEASES=false
stable=$(printf '%s\t-\n' 1.2.3-rc.1 1.2.3 1.10.0 1.9.0 | _filter_and_sort_versions | cut -f1 | tr '\n' ' ')
fail=0
[ "$got" = "$want" ] || { fail=1; echo "FAIL: with prereleases"; echo "  got:  $got"; echo "  want: $want"; }
[ "$stable" = "1.10.0 1.9.0 1.2.3 " ] || { fail=1; echo "FAIL: stable only: $stable"; }
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — 2 check(s)"; exit 0; fi
echo "RESULT: FAIL"; exit 1
