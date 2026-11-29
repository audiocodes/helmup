#!/usr/bin/env bash
# silent-noop-contract-test.sh — assert silent-noop.sh reports dropped overrides and fails closed.
# Needs no helm, network or PyYAML (a stub stands in), so helmup CI runs it with every *-test.sh.
# Portability: macOS /bin/bash 3.2 and BSD userland. See CLAUDE.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
S="${SCRIPT_DIR}/silent-noop.sh"

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 not on PATH; silent-noop.sh cannot run here"
  exit 0
fi

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
NL=$'\n'
NC='SILENT NO-OP CHECK: NOT CHECKED ('

fail() { echo "  FAIL: $*"; FAILURES=$((FAILURES + 1)); }
ok() { echo "  ok: $*"; }

mkdir -p "$TMP/stub" "$TMP/noyaml"
cat > "$TMP/stub/yaml.py" <<'EOF'
import ast
class YAMLError(Exception): pass
def safe_load(stream):
    s = stream.read()
    if not s.strip(): return None
    try: return ast.literal_eval(s)
    except (ValueError, SyntaxError) as e:
        raise YAMLError("while parsing a block mapping\n  in <stub>\nexpected <block end>: " + str(e))
EOF
cat > "$TMP/noyaml/yaml.py" <<'EOF'
raise ImportError("x")
EOF

echo "{'a': 1, 'x': {'gone': 2}}" > "$TMP/user.yaml"
echo "{'a': 0, 'x': {}}" > "$TMP/old.yaml"
echo "{'b': 0, 'y': {'gone': 1}}" > "$TMP/new.yaml"
: > "$TMP/empty.yaml"
echo "{'wrap': {'a': 1}, 'ingress': {}, 'nameOverride': 'x'}" > "$TMP/wrap-user.yaml"
echo "{'wrap': {'a': 1}}" > "$TMP/wrap-only.yaml"
echo "{'wrap': {'a': 0}}" > "$TMP/wrap-old.yaml"
echo "{'a': 0}" > "$TMP/wrap-new.yaml"
MISSING="$TMP/missing.yaml"

# mk <file> <content> — writes a fixture file, creating its directory.
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }

# lacks <name> <needle> — OUT does not mention the needle.
lacks() {
  if grep -Fq -- "$2" <<<"$OUT"; then fail "$1 — got: $OUT"; else ok "$1"; fi
}

# run <stub-dir> <args...> — sets OUT and RC.
run() {
  local stub="$1"
  shift
  RC=0
  OUT=$(PYTHONPATH="$stub" bash "$S" "$@" 2>/dev/null) || RC=$?
}

# expect_line <name> <exact-line> — OUT holds that whole line.
expect_line() {
  if grep -Fxq -- "$2" <<<"$OUT"; then ok "$1"; else fail "$1 — wanted [$2], got: $OUT"; fi
}

# expect_not_checked <name> <needle> — exit 2, one NOT CHECKED line naming the reason.
expect_not_checked() {
  if [ "$RC" -ne 2 ]; then fail "$1 — exit $RC, want 2; got: $OUT"; return; fi
  case "$OUT" in
    *"$NL"*) fail "$1 — NOT CHECKED spans more than one line: $OUT"; return ;;
    "$NC"*) ;;
    *) fail "$1 — output does not start with [$NC]: $OUT"; return ;;
  esac
  if ! grep -Fq -- "$2" <<<"$OUT"; then fail "$1 — lacks [$2]: $OUT"; return; fi
  ok "$1"
}

echo "--- findings ---"
run "$TMP/stub" "$TMP/user.yaml" "$TMP/old.yaml" "$TMP/new.yaml" ""
if [ "$RC" -eq 0 ]; then ok "a normal walk exits 0"; else fail "normal walk exited $RC: $OUT"; fi
expect_line "the header counts one removed and one never declared" \
  "=== Silent No-Op Check: 1 removed by upgrade, 1 never declared ==="
expect_line "a key the target drops is REMOVED BY UPGRADE" "  REMOVED BY UPGRADE: a"
expect_line "a key neither version declares names its similarPaths" \
  "  NEVER DECLARED: x.gone  similarPaths: y.gone"

run "$TMP/stub" "$TMP/empty.yaml" "$TMP/old.yaml" "$TMP/new.yaml" ""
if [ "$RC" -eq 0 ]; then ok "an empty operator file exits 0"; else fail "empty operator file exited $RC: $OUT"; fi
expect_line "an empty operator file is a true zero" \
  "=== Silent No-Op Check: 0 removed by upgrade, 0 never declared ==="

# expect_no_skip_count <name> — OUT carries no NOT COMPARED line.
expect_no_skip_count() {
  if grep -Fq 'NOT COMPARED' <<<"$OUT"; then fail "$1 — got: $OUT"; else ok "$1"; fi
}

run "$TMP/stub" "$TMP/user.yaml" "$TMP/old.yaml" "$TMP/new.yaml" ""
expect_no_skip_count "a run with no VALUES_ROOT prints no NOT COMPARED count"

run "$TMP/stub" "$TMP/wrap-user.yaml" "$TMP/wrap-old.yaml" "$TMP/wrap-new.yaml" wrap
if [ "$RC" -eq 0 ]; then ok "a VALUES_ROOT walk exits 0"; else fail "VALUES_ROOT walk exited $RC: $OUT"; fi
expect_line "wrapper-level keys leave the header unchanged" \
  "=== Silent No-Op Check: 0 removed by upgrade, 0 never declared ==="
expect_line "operator keys outside VALUES_ROOT are counted as NOT COMPARED" \
  "  NOT COMPARED: 2 key(s) outside the 'wrap' block — they belong to the wrapper chart, not the upgraded dependency"

run "$TMP/stub" "$TMP/wrap-only.yaml" "$TMP/wrap-old.yaml" "$TMP/wrap-new.yaml" wrap
expect_no_skip_count "an operator file holding only the VALUES_ROOT block prints no NOT COMPARED count"

echo "--- chart dirs with vendored subchart ---"
SUBS="$TMP/subs"
for side in dep tgt; do
  mk "$SUBS/$side/values.yaml" "{}"
  mk "$SUBS/$side/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
  mk "$SUBS/$side/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '17.1.0'}"
done
mk "$SUBS/dep/charts/redis/values.yaml" "{'old': 1, 'keep': 1, 'global': {'sc': ''}}"
mk "$SUBS/tgt/charts/redis/values.yaml" "{'keep': 1, 'global': {'sc': ''}}"
echo "{'cache': {'old': 5, 'keep': 1}, 'global': {'sc': 'fast'}}" > "$TMP/sub-user.yaml"

run "$TMP/stub" "$TMP/sub-user.yaml" "$SUBS/dep" "$SUBS/tgt" ""
if [ "$RC" -eq 0 ]; then ok "chart dirs walk and exit 0"; else fail "chart dirs exited $RC: $OUT"; fi
expect_line "an override of a key the target subchart dropped is REMOVED BY UPGRADE under its alias" \
  "  REMOVED BY UPGRADE: cache.old"
expect_line "only that override is counted" \
  "=== Silent No-Op Check: 1 removed by upgrade, 0 never declared ==="
expect_line "the SUBCHARTS line names the subchart" "  SUBCHARTS: cache (charts/redis 17.1.0)"
lacks "a top-level global a subchart declares is not NEVER DECLARED" "global.sc"

echo "{'global': {'nowhere': 1}}" > "$TMP/sub-user-global.yaml"
run "$TMP/stub" "$TMP/sub-user-global.yaml" "$SUBS/dep" "$SUBS/tgt" ""
expect_line "a top-level global no subchart declares is still NEVER DECLARED" "  NEVER DECLARED: global.nowhere"

GN="$TMP/globalnull"
for side in dep tgt; do
  mk "$GN/$side/values.yaml" "{'global': {'sc': None}}"
  mk "$GN/$side/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
  mk "$GN/$side/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '17.1.0'}"
  mk "$GN/$side/charts/redis/values.yaml" "{'keep': 1, 'global': {'sc': ''}}"
done
run "$TMP/stub" "$TMP/sub-user.yaml" "$GN/dep" "$GN/tgt" ""
expect_line "a parent global null removes the subchart's global default" "  NEVER DECLARED: global.sc  similarPaths: cache.global.sc"

mkdir -p "$TMP/dropped"
mk "$TMP/dropped/values.yaml" "{'other': 1}"
echo "{'cache': {'keep': 1}}" > "$TMP/dropped-user.yaml"
run "$TMP/stub" "$TMP/dropped-user.yaml" "$SUBS/dep" "$TMP/dropped" ""
expect_line "an override under a dropped dependency is REMOVED BY UPGRADE" "  REMOVED BY UPGRADE: cache.keep"
expect_line "the dropped dependency is listed as removed" "  SUBCHARTS: cache (removed, charts/redis 17.1.0)"

echo "--- thin wrapper with a vendored chart that has its own subchart ---"
WRAP="$TMP/wrapdirs"
mk "$WRAP/dep/values.yaml" "{'argo': {}}"
mk "$WRAP/dep/Chart.yaml" "{'dependencies': [{'name': 'argo'}]}"
mk "$WRAP/dep/charts/argo/Chart.yaml" "{'name': 'argo', 'version': '1'}"
mk "$WRAP/dep/charts/argo/values.yaml" "{'keep': 1}"
mk "$WRAP/dep/charts/argo/charts/redis-ha/Chart.yaml" "{'name': 'redis-ha', 'version': '1'}"
mk "$WRAP/dep/charts/argo/charts/redis-ha/values.yaml" "{'global': {'ha': ''}}"
mk "$WRAP/dep/charts/other/Chart.yaml" "{'name': 'other', 'version': '1'}"
mk "$WRAP/dep/charts/other/values.yaml" "{'global': {'sib': ''}}"
mk "$WRAP/tgt/values.yaml" "{'keep': 1}"
mk "$WRAP/tgt/Chart.yaml" "{'name': 'argo', 'version': '2'}"
mk "$WRAP/tgt/charts/redis-ha/Chart.yaml" "{'name': 'redis-ha', 'version': '1'}"
mk "$WRAP/tgt/charts/redis-ha/values.yaml" "{'global': {'ha': ''}}"
echo "{'argo': {'keep': 2, 'global': {'ha': 1, 'sib': 1}}}" > "$TMP/wrapdirs-user.yaml"
run "$TMP/stub" "$TMP/wrapdirs-user.yaml" "$WRAP/dep" "$WRAP/tgt" argo
if [ "$RC" -eq 0 ]; then ok "a VALUES_ROOT walk over chart dirs exits 0"; else fail "VALUES_ROOT dirs exited $RC: $OUT"; fi
lacks "a global the root's own subchart declares is not NEVER DECLARED" "NEVER DECLARED: argo.global.ha"
expect_line "a global only a wrapper sibling declares is still NEVER DECLARED" "  NEVER DECLARED: argo.global.sib"

echo "{'argo': {'global': {'gone': 1, 'keep': 1}}}" > "$TMP/wg-old.yaml"
echo "{'global': {'keep': 1}}" > "$TMP/wg-new.yaml"
echo "{'global': {'gone': 5, 'keep': 5, 'mine': 1}, 'argo': {'x': 1}}" > "$TMP/wg-user.yaml"
run "$TMP/stub" "$TMP/wg-user.yaml" "$TMP/wg-old.yaml" "$TMP/wg-new.yaml" argo
expect_line "a wrapper-level global the upgrade removed is REMOVED BY UPGRADE, unprefixed" \
  "  REMOVED BY UPGRADE: global.gone"
lacks "a wrapper-level global the dependency never declared is left to the wrapper" "global.mine"
lacks "a wrapper-level global the target still declares is not reported" "global.keep"
expect_no_skip_count "a wrapper-level global is compared, not counted as NOT COMPARED"

PLAIN="$TMP/plain"
mk "$PLAIN/dep/values.yaml" "{'a': 0}"
mk "$PLAIN/tgt/values.yaml" "{'b': 0}"
run "$TMP/stub" "$TMP/user.yaml" "$PLAIN/dep" "$PLAIN/tgt" ""
DIR_OUT="$OUT"
run "$TMP/stub" "$TMP/user.yaml" "$PLAIN/dep/values.yaml" "$PLAIN/tgt/values.yaml" ""
if [ "$DIR_OUT" = "$OUT" ]; then
  ok "a chart without subcharts prints the same in dir mode and file mode"
else
  fail "dir mode differs from file mode — dir: [$DIR_OUT] file: [$OUT]"
fi

echo "--- NOT CHECKED ---"
run "$TMP/stub" "" "$TMP/old.yaml" "$TMP/new.yaml" ""
expect_not_checked "unresolved VALUES_FILE" "operator values file: not resolved"
run "$TMP/stub" "$TMP/user.yaml" "$MISSING" "$TMP/new.yaml" ""
expect_not_checked "missing deployed values" "deployed chart values $MISSING: file not found"
run "$TMP/stub" "$TMP/user.yaml" "$TMP/old.yaml" "$TMP/empty.yaml" ""
expect_not_checked "empty target values" "target chart values $TMP/empty.yaml: empty"
run "$TMP/stub" "$TMP/user.yaml" "$TMP/old.yaml" "$TMP/new.yaml" wrap
expect_not_checked "a VALUES_ROOT the operator file lacks" "no 'wrap' block"
mk "$TMP/badsub/values.yaml" "{}"
mk "$TMP/badsub/charts/redis/values.yaml" "{'a': "
run "$TMP/stub" "$TMP/user.yaml" "$SUBS/dep" "$TMP/badsub" ""
expect_not_checked "an unparsable subchart values.yaml" "target chart values" "charts/redis/values.yaml" "YAMLError"
run "$TMP/noyaml" "$TMP/user.yaml" "$TMP/old.yaml" "$TMP/new.yaml" ""
expect_not_checked "PyYAML missing" "(PyYAML unavailable in this image)"

echo ""
if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: PASS"
  exit 0
fi
echo "RESULT: FAIL ($FAILURES)"
exit 1
