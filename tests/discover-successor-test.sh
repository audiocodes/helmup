#!/usr/bin/env bash
# discover-successor-test.sh — the same-repo successor search: a FAILED helm search returns 2
# (unknown, not "no successor"), and without python3 the fallback yields the same JSON shape, so
# candidates are counted without python. helm is a stand-in; PATH is cut down to a few tools so
# python3 is really absent. Offline. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
D="${HERE}/../.claude/skills/helm-chart-discover/scripts/discover.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
for t in tr sed grep awk cat; do
  p=""; for d in /usr/bin /bin; do [ -x "$d/$t" ] && { p="$d/$t"; break; }; done
  [ -n "$p" ] || { echo "SKIP: no $t in /usr/bin or /bin" >&2; exit 2; }
  ln -s "$p" "$TMP/bin/$t"
done
cat > "$TMP/bin/helm" <<'FAKE'
#!/bin/bash
case "$1 $2" in
  "repo list") [ "$FAKE" = nolist ] && echo "NAME URL" || printf 'NAME\tURL\nbit\thttps://old.invalid/charts\n'; exit 0 ;;
  "repo add") [ "$FAKE" = noadd ] && exit 1; exit 0 ;;
  "repo update"|"repo remove") exit 0 ;;
esac
[ "$FAKE" = fail ] && exit 1
case "$3" in _discover_verify_*) echo '[]'; exit 0 ;; esac
echo '[{"name":"bit/redis","version":"1.0.0"},{"name":"bit/redis-cluster","version":"2.0.0","description":"Redis, clustered"},{"name":"other/redis-x","version":"1"},{"name":"xbit/redis-y","version":"1"},{"name":"bit/redis-ha","version":"3","description":"DEPRECATED Redis HA"},{"name":"bit/redis-old","version":"1","description":"deprecated: use redis-cluster"},{"name":"bit/redis-sentinel","version":"1","description":"Replaces the deprecated redis-ha chart"},{"name":"bit/nginx","version":"1"},{"name":"a#b/redis-op","version":"1"}]'
FAKE
chmod +x "$TMP/bin/helm"
fn=$(sed -n '/^search_same_repo()/,/^}/p' "$D")
run() { PATH="$TMP/bin" FAKE="$1" /bin/bash -c "set -o pipefail; log() { :; }; $fn
out=\$(search_same_repo \"\$1\" \"\$2\"); rc=\$?
printf '%s|%s|%s|%s\n' \"\$rc\" \"\$(printf '%s' \"\$out\" | grep -o '\"name\"' | grep -c .)\" \"\$(printf '%s' \"\$out\" | grep -oE '\"name\": \"[^\"]*\"' | tr '\n' ' ')\" \"\$out\"" _ "$2" "$3"; }
fail=0; n=0
n=$((n + 1)); got=$(run ok bit redis)
[ "${got%|*}" = '0|2|"name": "redis-cluster" "name": "redis-sentinel" ' ] || { fail=1; echo "FAIL: no-python search (alias prefix, deprecated descriptions): $got"; }
n=$((n + 1)); got=$(run ok 'a#b' redis)
[ "${got%|*}" = '0|1|"name": "redis-op" ' ] || { fail=1; echo "FAIL: alias with a sed delimiter is not stripped as data: $got"; }
n=$((n + 1)); got=$(run ok bit nomatch)
[ "$got" = '0|0||[]' ] || { fail=1; echo "FAIL: no related chart must be rc 0 and []: $got"; }
n=$((n + 1)); got=$(run fail bit redis)
[ "${got%%|*}" = 2 ] || { fail=1; echo "FAIL: failed search returned ${got%%|*}, want 2"; }
# discover_successor: a README-named successor repo whose search failed is unknown (2), not none (1).
fn2=$(sed -n '/^discover_successor()/,/^}/p' "$D")
succ() { PATH="$TMP/bin:$PATH" FAKE="$1" /bin/bash -c "log() { :; }
_DISCOVER_CLEANUP_FILES=(); _DISCOVER_CLEANUP_REPOS=()
search_same_repo() { echo '[]'; }
search_github_readme() { _SUCCESSOR_HELM_REPO_URLS=https://new.invalid/charts; }
$fn2
out=\$(discover_successor bit redis https://github.com/o/r); rc=\$?
printf '%s|%s\n' \"\$rc\" \"\$(printf '%s\n' \"\$out\" | grep -c '^SUCCESSOR_SEARCH=failed\$')\""; }
n=$((n + 1)); got=$(succ fail)
[ "$got" = '2|1' ] || { fail=1; echo "FAIL: failed successor-repo search must exit 2 with SUCCESSOR_SEARCH=failed: $got"; }
n=$((n + 1)); got=$(succ empty)
[ "$got" = '1|0' ] || { fail=1; echo "FAIL: answered-but-empty successor-repo search must stay 1: $got"; }
n=$((n + 1)); got=$(succ nolist)
[ "$got" = '2|1' ] || { fail=1; echo "FAIL: unverified successor repos (current URL unknown) must exit 2: $got"; }
n=$((n + 1)); got=$(succ noadd)
[ "$got" = '2|1' ] || { fail=1; echo "FAIL: a successor repo that could not be added must exit 2: $got"; }
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL"; exit 1
