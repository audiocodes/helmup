#!/usr/bin/env bash
# discover-search-fail-test.sh — a `helm search repo` that FAILS is an error (exit 2), never a
# complete-looking empty listing; one that succeeds with no rows is still a valid empty answer.
# helm is a stand-in script on PATH, so this needs no helm and no network. Writes only under
# mktemp -d. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
D="${HERE}/../.claude/skills/helm-chart-discover/scripts/discover.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/helm" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  "repo list") printf 'NAME\tURL\nfake\thttps://example.invalid/charts\n' ;;
  "env HELM_REPOSITORY_CACHE") echo /nonexistent ;;
  "search repo") [ "$FAKE_SEARCH" = fail ] && { echo "Error: index unreadable" >&2; exit 1; }; echo '[]' ;;
  *) exit 0 ;;
esac
FAKE
chmod +x "$TMP/bin/helm"
fail=0; n=0
run() { PATH="$TMP/bin:$PATH" FAKE_SEARCH="$1" HELM_REPO_UPDATE_TTL=0 bash "$D" $2 \
          --helm-repo https://example.invalid/charts --helm-repo-name fake --chart-name x 2>&1; }
n=$((n + 1)); out=$(run fail --list-all); rc=$?
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'search repo failed' || { fail=$((fail + 1)); echo "FAIL: failed search in listing mode: rc=$rc"; }
n=$((n + 1)); out=$(run fail v1.0.0); rc=$?
[ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'search repo failed' || { fail=$((fail + 1)); echo "FAIL: failed search in appVersion mode: rc=$rc"; }
n=$((n + 1)); out=$(run empty --list-all); rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'No versions found' || { fail=$((fail + 1)); echo "FAIL: empty search is no longer a valid empty listing: rc=$rc"; }
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
