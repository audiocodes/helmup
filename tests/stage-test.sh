#!/usr/bin/env bash
# stage-test.sh — helmup-stage copies a chart into upgrade/helmup/stage/<dir-name> without the
# scratch area or .git, also when the chart dir is the project itself (the default "."), refuses
# to restage, and never changes the source. Offline; needs tar. Writes only under mktemp -d.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
STAGE="${HERE}/../bin/helmup-stage"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail=0; n=0
check() { n=$((n + 1)); if eval "$2"; then :; else fail=$((fail + 1)); echo "FAIL: $1"; fi; }

P="$TMP/proj"
mkdir -p "$P/.git" "$P/templates" "$P/upgrade/helmup/app-1.0.0" "$P/charts/sub"
for f in Chart.yaml values.yaml values-prod.yaml templates/d.yaml .git/HEAD upgrade/helmup/app-1.0.0/x charts/sub/Chart.yaml; do
  echo "$f" > "$P/$f"
done
before=$(cd "$P" && find . -path ./upgrade -prune -o -type f -print | sort)

out=$(cd "$P" && bash "$STAGE" . 2>&1); rc=$?
S="$P/upgrade/helmup/stage/proj"
check "staging '.' succeeds"                     '[ "$rc" -eq 0 ]'
check "it prints the staged path"                '[ "$out" = "$(cd "$S" && pwd -P)" ]'
check "chart files are copied"                   '[ -f "$S/Chart.yaml" ] && [ -f "$S/values-prod.yaml" ] && [ -f "$S/templates/d.yaml" ]'
check "the scratch tree is left out"             '[ ! -e "$S/upgrade/helmup" ]'
check ".git is left out"                         '[ ! -e "$S/.git" ]'
(cd "$P" && bash "$STAGE" . >/dev/null 2>&1); rc=$?
check "restaging exits 4"                        '[ "$rc" -eq 4 ]'
(cd "$P" && bash "$STAGE" charts/sub >/dev/null 2>&1); rc=$?
check "a sub-directory chart stages too"         '[ "$rc" -eq 0 ] && [ -f "$P/upgrade/helmup/stage/sub/Chart.yaml" ]'
(cd "$P" && bash "$STAGE" templates >/dev/null 2>&1); rc=$?
check "a dir without Chart.yaml is refused"      '[ "$rc" -eq 1 ]'
after=$(cd "$P" && find . -path ./upgrade -prune -o -type f -print | sort)
# A symlinked file would let a staged edit land outside the stage: refused, nothing staged.
L="$TMP/linked"; mkdir -p "$L" "$TMP/outside"; echo x > "$TMP/outside/v.yaml"; echo c > "$L/Chart.yaml"
ln -s ../outside/v.yaml "$L/values.yaml"
(cd "$L" && bash "$STAGE" . >/dev/null 2>&1); rc=$?
check "a chart with a symlink is refused (exit 5)" '[ "$rc" -eq 5 ]'
check "nothing is staged for it"                   '[ ! -e "$L/upgrade/helmup/stage/linked" ]'
# A scratch area that is a symlink out of the project is refused before anything is created.
Q="$TMP/q"; mkdir -p "$Q/proj" "$Q/outside"; echo c > "$Q/proj/Chart.yaml"; ln -s ../outside "$Q/proj/upgrade"
(cd "$Q/proj" && bash "$STAGE" . >/dev/null 2>&1); rc=$?
check "a symlinked scratch root is refused"        '[ "$rc" -eq 1 ]'
check "nothing is created outside the project"     '[ -z "$(ls -A "$Q/outside")" ]'
check "the source is unchanged"                  '[ "$before" = "$after" ]'
# Hard links between chart files survive a tar copy: each staged file must be its own copy.
H="$TMP/hl"; mkdir -p "$H"; echo c > "$H/Chart.yaml"; echo v > "$H/values.yaml"; ln "$H/values.yaml" "$H/values-prod.yaml"
(cd "$H" && bash "$STAGE" . >/dev/null 2>&1); rc=$?
check "a chart with hard-linked files stages (exit 0)" '[ "$rc" -eq 0 ]'
echo edited > "$H/upgrade/helmup/stage/hl/values.yaml"
check "a staged edit changes only that file"       '[ "$(cat "$H/upgrade/helmup/stage/hl/values-prod.yaml")" = v ] && [ "$(cat "$H/values.yaml")" = v ]'
(cd "$H" && bash "$STAGE" . >/dev/null 2>&1); rc=$?
check "and that stage resumes (exit 4)"            '[ "$rc" -eq 4 ]'

# An existing stage resumes (exit 4) only when it is a real in-project copy of this chart.
mkproj() { mkdir -p "$1/proj/upgrade/helmup/stage"; echo "name: app" > "$1/proj/Chart.yaml"; }
stagerc() { (cd "$1/proj" && bash "$STAGE" . >/dev/null 2>&1); echo $?; }
R="$TMP/resume"
mkproj "$R/ok"; stagerc "$R/ok" >/dev/null; rc=$(stagerc "$R/ok")
check "a real stage of this chart resumes (exit 4)"  '[ "$rc" -eq 4 ]'
mkproj "$R/link"; mkdir -p "$R/link/outside"; echo "name: app" > "$R/link/outside/Chart.yaml"
ln -s "$R/link/outside" "$R/link/proj/upgrade/helmup/stage/proj"; rc=$(stagerc "$R/link")
check "a symlinked stage is refused (exit 1)"        '[ "$rc" -eq 1 ]'
check "and its target is untouched"                  '[ "$(ls -A "$R/link/outside")" = "Chart.yaml" ]'
mkproj "$R/dangling"; ln -s "$R/dangling/nowhere" "$R/dangling/proj/upgrade/helmup/stage/proj"; rc=$(stagerc "$R/dangling")
check "a dangling stage symlink is refused (exit 1)" '[ "$rc" -eq 1 ] && [ ! -e "$R/dangling/nowhere" ]'
mkproj "$R/inner"; stagerc "$R/inner" >/dev/null; ln -s Chart.yaml "$R/inner/proj/upgrade/helmup/stage/proj/values.yaml"; rc=$(stagerc "$R/inner")
check "a stage holding a symlink is refused (exit 5)" '[ "$rc" -eq 5 ]'
mkproj "$R/other"; stagerc "$R/other" >/dev/null; echo "name: other" > "$R/other/proj/upgrade/helmup/stage/proj/Chart.yaml"; rc=$(stagerc "$R/other")
check "a stage of another chart is refused (exit 1)" '[ "$rc" -eq 1 ]'
mkproj "$R/file"; echo x > "$R/file/proj/upgrade/helmup/stage/proj"; rc=$(stagerc "$R/file")
check "a file at the stage path is refused (exit 1)" '[ "$rc" -eq 1 ]'
mkproj "$R/hard"; echo v > "$R/hard/proj/values.yaml"; stagerc "$R/hard" >/dev/null
ln "$R/hard/proj/values.yaml" "$R/hard/proj/upgrade/helmup/stage/proj/linked.yaml"; rc=$(stagerc "$R/hard")
check "a stage holding a hard link is refused (exit 5)" '[ "$rc" -eq 5 ]'
# A stage dir symlinked inside the project can make <stage>/<name> the source chart itself.
srcrc() { (cd "$1" && bash "$STAGE" charts/app >/dev/null 2>&1); echo $?; }
X="$R/self"; mkdir -p "$X/charts/app/templates/app" "$X/upgrade/helmup"; echo "name: app" > "$X/charts/app/Chart.yaml"
ln -s ../../charts "$X/upgrade/helmup/stage"; rc=$(srcrc "$X")
check "a stage that is the source chart is refused (exit 1)" '[ "$rc" -eq 1 ]'
Y="$R/inside"; mkdir -p "$Y/charts/app/templates/app" "$Y/upgrade/helmup"; echo "name: app" > "$Y/charts/app/Chart.yaml"
echo "name: app" > "$Y/charts/app/templates/app/Chart.yaml"
ln -s ../../charts/app/templates "$Y/upgrade/helmup/stage"; rc=$(srcrc "$Y")
check "a stage inside the source chart is refused (exit 1)" '[ "$rc" -eq 1 ]'
# A fresh stage through an in-project symlink into the source chart: refused, source untouched.
F="$R/fresh"; mkdir -p "$F/charts/app/templates" "$F/upgrade/helmup"; echo "name: app" > "$F/charts/app/Chart.yaml"
ln -s ../../charts/app/templates "$F/upgrade/helmup/stage"; rc=$(srcrc "$F")
check "a fresh stage via a symlinked stage dir is refused (exit 1)" '[ "$rc" -eq 1 ] && [ -z "$(ls -A "$F/charts/app/templates")" ]'
G="$R/fresh2"; mkdir -p "$G/charts/app"; echo "name: app" > "$G/charts/app/Chart.yaml"; ln -s charts/app "$G/upgrade"; rc=$(srcrc "$G")
check "a symlinked upgrade dir into the source is refused (exit 1)" '[ "$rc" -eq 1 ] && [ "$(ls -A "$G/charts/app")" = "Chart.yaml" ]'

# Interrupted mid-copy (SIGTERM): nothing is left that a later run would take for a stage.
I="$TMP/interrupt"; mkdir -p "$I/proj" "$I/bin"; echo c > "$I/proj/Chart.yaml"
realtar=$(command -v tar)
printf '#!/bin/sh\nsleep 3\nexec "%s" "$@"\n' "$realtar" > "$I/bin/tar"; chmod +x "$I/bin/tar"
# exec, so the signal reaches helmup-stage itself rather than a wrapping subshell.
(cd "$I/proj" && PATH="$I/bin:$PATH" exec bash "$STAGE" . >/dev/null 2>&1) & pid=$!
sleep 1; kill -TERM "$pid" 2>/dev/null; wait "$pid"; rc=$?
sleep 3
check "SIGTERM during the copy fails the run"        '[ "$rc" -ne 0 ]'
check "and leaves no stage, partial or not"          '[ -z "$(ls -A "$I/proj/upgrade/helmup/stage" 2>/dev/null)" ]'
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
