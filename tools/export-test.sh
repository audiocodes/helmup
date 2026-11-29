#!/usr/bin/env bash
# export-test.sh — both flavors: digests, allowed differences, ac-skills suites from a read-only copy.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP=$(mktemp -d); trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
n=0; fail=0
ok() { n=$((n + 1)); }
bad() { n=$((n + 1)); fail=$((fail + 1)); echo "FAIL: $*"; }

S="$TMP/standalone"; A="$TMP/devops-helmup"
bash "$ROOT/tools/export.sh" --flavor standalone --out "$S" >/dev/null || { echo "FAIL: standalone export"; exit 1; }
FLAVORS=("$S")
if [ -f "$ROOT/tools/export/ac-skills.json" ]; then
  bash "$ROOT/tools/export.sh" --flavor ac-skills --out "$A" >/dev/null || { echo "FAIL: ac-skills export"; exit 1; }
  FLAVORS=("$S" "$A")
else
  echo "SKIP: no tools/export/ac-skills.json (not published); the ac-skills checks were not run"
fi

for t in "${FLAVORS[@]}"; do
  if bash "$ROOT/tools/export.sh" --verify "$t" >/dev/null 2>&1; then ok; else bad "${t##*/}: digest does not verify"; fi
done
cp -Rp "$S" "$TMP/tampered"; printf '\n' >> "$TMP/tampered/bin/helmup-doctor"
if bash "$ROOT/tools/export.sh" --verify "$TMP/tampered" >/dev/null 2>&1; then bad "a one-byte edit still verifies"; else ok; fi
cp -Rp "$S" "$TMP/modebit"; chmod -x "$TMP/modebit/bin/helmup-doctor"
if bash "$ROOT/tools/export.sh" --verify "$TMP/modebit" >/dev/null 2>&1; then bad "a dropped exec bit still verifies"; else ok; fi

if [ "${#FLAVORS[@]}" -eq 2 ]; then
  files() { (cd "$1" && find . -type f | sed 's#^\./##' | LC_ALL=C sort); }
  only_a=$(LC_ALL=C comm -13 <(files "$S") <(files "$A") \
    | grep -vE '^(package\.json|tests/.+|lib/skills/[^/]+/scripts/[^/]+-contract-test\.sh)$' || true)
  [ -z "$only_a" ] && ok || bad "only in ac-skills, not allowed: $only_a"
  only_s=$(LC_ALL=C comm -23 <(files "$S") <(files "$A") | grep -vx '\.claude-plugin/marketplace\.json' || true)
  [ -z "$only_s" ] && ok || bad "only in standalone, not allowed: $only_s"
  outside_install() { awk '/<!-- install:start -->/{ skip = 1 } !skip { print } /<!-- install:end -->/{ skip = 0 }' "$1"; }
  for f in $(LC_ALL=C comm -12 <(files "$S") <(files "$A")); do
    case "$f" in .pack-source.json) continue ;; esac
    if [ "$f" = README.md ]; then
      a=$(outside_install "$A/$f" | sed 's#/devops-helmup:#/helmup:#g'); s=$(outside_install "$S/$f")
    else
      a=$(sed 's#/devops-helmup:#/helmup:#g; s#^  "name": "devops-helmup",$#  "name": "helmup",#' "$A/$f"); s=$(cat "$S/$f")
    fi
    [ "$a" = "$s" ] || bad "$f differs between the flavors beyond the plugin name"
  done
  ok
  [ "$(jq -r .name "$A/.claude-plugin/plugin.json")" = devops-helmup ] && ok || bad "ac-skills plugin.json name"
  [ "$(jq -r .version "$A/package.json")" = "$(jq -r .version "$A/.claude-plugin/plugin.json")" ] && ok || bad "package.json version != plugin.json"
  grep -q 'install devops-helmup@' "$A/README.md" && ok || bad "ac-skills README has no internal marketplace install block"
fi
grep -q 'claude plugin install helmup@helmup' "$S/README.md" && ok || bad "standalone README has no install line"
for t in "${FLAVORS[@]}"; do
  ! grep -q 'Development\|KUBECONFIG' "$t/README.md" && ok || bad "${t##*/}: exported README still has the repo-only Development section"
done

for t in "${FLAVORS[@]}"; do
  out=$(cd "$TMP" && bash "$t/bin/helmup-doctor" --quiet 2>&1); rc=$?
  [ "$rc" -le 1 ] && ! printf '%s' "$out" | grep -q 'No such file' && ok || bad "${t##*/}: helmup-doctor exited $rc: $out"
done

if command -v jq >/dev/null 2>&1; then
  O="$TMP/other"; base=$S; [ "${#FLAVORS[@]}" -eq 2 ] && base=$A
  cp -Rp "$base" "$O"; chmod -R u+w "$O"
  jq '.version = "0.0.1"' "$base/.claude-plugin/plugin.json" > "$TMP/other-plugin.json" && cat "$TMP/other-plugin.json" > "$O/.claude-plugin/plugin.json"
  out=$(bash "$ROOT/tests/plugin-root-test.sh" --root "$S" --other "$O" 2>&1) && ok || bad "plugin root, standalone over a 0.0.1 copy first on PATH: $(printf '%s\n' "$out" | sed -n '1,8p')"
  out=$(bash "$ROOT/tests/plugin-root-test.sh" --root "$O" --other "$S" 2>&1) && ok || bad "plugin root, the 0.0.1 copy over standalone first on PATH: $(printf '%s\n' "$out" | sed -n '1,8p')"
else
  echo "SKIP: jq not on PATH; the two-plugin-roots checks were not run"
fi

if [ "${#FLAVORS[@]}" -eq 2 ] && command -v node >/dev/null 2>&1; then
  cp -Rp "$A" "$TMP/ro"; chmod -R a-w "$TMP/ro"
  out=$(cd "$TMP/ro" && node --test tests/*.test.js 2>&1); rc=$?
  [ "$rc" -eq 0 ] && ok || bad "node --test from a read-only ac-skills copy exited $rc: $(printf '%s\n' "$out" | grep -E '^not ok|# Subtest|exited' | sed -n '1,8p')"
  printf '%s\n' "$out" | grep -E '^ℹ (pass|fail|skipped) ' | tr '\n' ' '; echo
elif [ "${#FLAVORS[@]}" -eq 2 ]; then
  echo "SKIP: node not on PATH; the ac-skills suites were not run"
fi
if command -v claude >/dev/null 2>&1; then
  for t in "${FLAVORS[@]}"; do
    claude plugin validate "$t/.claude-plugin/plugin.json" --strict >/dev/null 2>&1 && ok || bad "${t##*/}: claude plugin validate --strict"
  done
  claude plugin validate "$S/.claude-plugin/marketplace.json" --strict >/dev/null 2>&1 && ok || bad "standalone marketplace.json: claude plugin validate --strict"
fi

[ "$fail" -eq 0 ] && echo "RESULT: PASS — ${n} check(s)" || { echo "RESULT: FAIL — ${fail} of ${n}"; exit 1; }
