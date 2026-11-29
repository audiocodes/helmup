#!/usr/bin/env bash
# plugin-root-test.sh [--root <plugin>] [--other <plugin first on PATH>] — skills run own helpers.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${HERE}/.."; OTHER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root) ROOT="$2"; shift 2 ;;
    --other) OTHER="$2"; shift 2 ;;
    *) echo "usage: plugin-root-test.sh [--root <plugin dir>] [--other <plugin dir>]" >&2; exit 1 ;;
  esac
done
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq is required to read plugin.json"; exit 2; }
ROOT=$(cd "$ROOT" && pwd -P) || { echo "FAIL: no plugin root"; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
n=0; fail=0
check() { n=$((n + 1)); if eval "$2"; then :; else fail=$((fail + 1)); echo "FAIL: $1"; fi; }
PR='${CLAUDE_PLUGIN_ROOT}'

FAKE=false
if [ -z "$OTHER" ]; then
  FAKE=true; OTHER="$TMP/other"
  mkdir -p "$OTHER/bin" "$OTHER/.claude-plugin"
  for f in "$ROOT"/bin/helmup-*; do
    b=${f##*/}
    printf '#!/bin/sh\necho "WRONG-PLUGIN %s"\nexit 97\n' "$b" > "$OTHER/bin/$b"; chmod +x "$OTHER/bin/$b"
  done
  printf '{\n  "name": "helmup-other",\n  "version": "9.9.9"\n}\n' > "$OTHER/.claude-plugin/plugin.json"
fi
OTHER=$(cd "$OTHER" && pwd -P) || { echo "FAIL: no other plugin"; exit 1; }
id_of() { jq -r '.name + " " + .version' "$1/.claude-plugin/plugin.json"; }
ROOT_ID=$(id_of "$ROOT"); OTHER_ID=$(id_of "$OTHER")
check "the two plugins differ in name or version" '[ "$ROOT_ID" != "$OTHER_ID" ]'

frontmatter() { awk 'NR == 1 { if ($0 != "---") exit; next } $0 == "---" { exit } { print }' "$1"; }
body() { awk 'NR == 1 && $0 == "---" { fm = 1; next } fm && $0 == "---" { fm = 0; next } !fm { print }' "$1"; }
# Prints every backtick span of stdin, one per line; spans are taken per line.
spans() { awk -F'`' '{ for (i = 2; i <= NF; i += 2) print $i }'; }
# Replaces ${CLAUDE_PLUGIN_ROOT} with $R, as Claude Code does when it loads a skill.
subst() { R="$1" awk '{ s = $0; o = ""; p = "${CLAUDE_PLUGIN_ROOT}"
  while ((i = index(s, p)) > 0) { o = o substr(s, 1, i - 1) ENVIRON["R"]; s = substr(s, i + length(p)) }
  print o s }'; }
rq=$ROOT; case "$ROOT" in *' '*) rq="\"$ROOT\"" ;; esac

for f in "$ROOT"/skills/*/SKILL.md; do
  s=${f#"$ROOT"/}
  allowed=$(frontmatter "$f" | grep '^allowed-tools:')
  b=$(body "$f")
  check "$s: no bare Bash(helmup-…) pre-approval" '! printf "%s" "$allowed" | grep -q "Bash(helmup-"'
  rules=$(printf '%s\n' "$allowed" | grep -o 'Bash(\${CLAUDE_PLUGIN_ROOT}/bin/helmup-[a-z0-9-]*:\*)' \
    | sed 's#^Bash(\${CLAUDE_PLUGIN_ROOT}/bin/##; s#:\*)$##' | LC_ALL=C sort -u)
  used=$(printf '%s\n' "$b" | grep -o '\${CLAUDE_PLUGIN_ROOT}/bin/helmup-[a-z0-9-]*' \
    | sed 's#^\${CLAUDE_PLUGIN_ROOT}/bin/##' | LC_ALL=C sort -u)
  check "$s: pre-approves at least one helper by its plugin root" '[ -n "$rules" ]'
  for h in $rules; do
    check "$s: rule $h names an executable bin/$h" '[ -f "$ROOT/bin/$h" ] && [ -x "$ROOT/bin/$h" ]'
    check "$s: rule $h is used in the body by its full path" 'printf "%s\n" "$used" | grep -qxF "$h"'
  done
  for h in $used; do
    check "$s: full-path $h has a pre-approval" 'printf "%s\n" "$rules" | grep -qxF "$h"'
  done
  bare=$(printf '%s\n' "$b" | spans | grep -E '^helmup-[a-z0-9-]+ ' || true)
  check "$s: no bare helmup-* command in the body: $bare" '[ -z "$bare" ]'
done
for f in "$ROOT"/skills/*/references/*; do
  [ -f "$f" ] || continue
  s=${f#"$ROOT"/}
  check "$s: no \${CLAUDE_PLUGIN_ROOT} (references are not substituted)" '! grep -q CLAUDE_PLUGIN_ROOT "$f"'
  bare=$(spans < "$f" | grep -E '^helmup-[a-z0-9-]+ ' || true)
  check "$s: no runnable helmup-* command: $bare" '[ -z "$bare" ]'
done

P="$OTHER/bin:$ROOT/bin:/usr/bin:/bin"
WORK="$TMP/work"; mkdir -p "$WORK"
run() { (cd "$WORK" && PATH="$P" "$BASH" -c "$1" 2>&1); }
first_span() { body "$1" | spans | awk -v w="$2" 'index($0, w) == 1 { print; exit }'; }
skill_md() { printf '%s\n' "$ROOT/skills/$1/SKILL.md"; }

out=$(run 'helmup-doctor --quiet')
if [ "$FAKE" = true ]; then
  check "control: a bare helmup-doctor runs the other plugin's copy" 'printf "%s" "$out" | grep -q WRONG-PLUGIN'
else
  check "control: a bare helmup-doctor runs the other plugin ($OTHER_ID)" \
    'printf "%s" "$out" | grep -qF "two helmup plugins are installed: $OTHER_ID ("'
fi

doctor_ok() { # $1 = skill name
  local sk=skills/$1 span cmd out rc
  span=$(first_span "$(skill_md "$1")" "$PR/bin/helmup-doctor")
  check "$sk: has a $PR/bin/helmup-doctor command" '[ -n "$span" ]'
  cmd=$(printf '%s\n' "$span" | subst "$rq")
  out=$(run "$cmd"); rc=$?
  check "$sk: the doctor is not the other plugin's" '! printf "%s" "$out" | grep -q WRONG-PLUGIN'
  check "$sk: the doctor exits 0 or 1 (got $rc)" '[ "$rc" -le 1 ]'
  check "$sk: the doctor names $ROOT_ID as itself" \
    'printf "%s" "$out" | grep -qF "two helmup plugins are installed: $ROOT_ID ("'
}
doctor_ok doctor
doctor_ok upgrade

UP_MD=$(skill_md upgrade)
UP=$(body "$UP_MD")
for w in $(printf '%s\n' "$UP" | grep -o '\${CLAUDE_PLUGIN_ROOT}/bin/helmup-[a-z0-9-]*' | LC_ALL=C sort -u); do
  h=${w##*/}; p=$(printf '%s\n' "$w" | subst "$ROOT")
  check "upgrade: $h is $ROOT/bin/$h" '[ "$p" = "$ROOT/bin/$h" ] && [ -x "$p" ]'
  got=$(cd "$WORK" && PATH="$P" "$BASH" -c 'command -v "$1"' _ "$p")
  check "upgrade: $h by full path does not go through PATH" '[ "$got" = "$p" ]'
  got=$(cd "$WORK" && PATH="$P" "$BASH" -c 'command -v "$1"' _ "$h")
  check "control: $h by bare name is the other plugin's" '[ "$got" = "$OTHER/bin/$h" ]'
done

mkdir -p "$WORK/upgrade/helmup/stage/c"
printf '# helmup: 1.0.0 -> 2.0.0: the chart no longer reads this key\nlegacy: true\n' > "$WORK/upgrade/helmup/stage/c/values.yaml"
span=$(first_span "$UP_MD" "$PR/bin/helmup-markers list ")
check "upgrade: Step 6 lists the markers by full path" '[ -n "$span" ]'
cmd=$(printf '%s\n' "${span%% <*}" | subst "$rq")
out=$(run "$cmd upgrade/helmup/stage/c/values.yaml"); rc=$?
check "upgrade: helmup-markers list is the root's own (rc $rc)" \
  '[ "$rc" -eq 0 ] && ! printf "%s" "$out" | grep -q WRONG-PLUGIN && printf "%s" "$out" | grep -q "no longer reads this key"'

[ "$fail" -eq 0 ] && echo "RESULT: PASS — ${n} check(s)" || { echo "RESULT: FAIL — ${fail} of ${n}"; exit 1; }
