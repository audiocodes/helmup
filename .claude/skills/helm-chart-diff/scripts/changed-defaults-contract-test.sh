#!/usr/bin/env bash
# changed-defaults-contract-test.sh — assert changed-defaults.sh reports findings and fails closed.
# Needs no helm, network or PyYAML (a stub stands in), so helmup CI runs it with every *-test.sh.
# Portability: macOS /bin/bash 3.2 and BSD userland. See CLAUDE.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
S="${SCRIPT_DIR}/changed-defaults.sh"

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 not on PATH; changed-defaults.sh cannot run here"
  exit 0
fi

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
NL=$'\n'
NC='  CHANGED DEFAULTS: NOT CHECKED ('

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

echo "{'n': {'create': False}}" > "$TMP/off.yaml"
echo "{'n': {'create': True}}" > "$TMP/on.yaml"
echo "{'n': {'create': True}}" > "$TMP/user-on.yaml"
echo "{'n': {'create': " > "$TMP/broken.yaml"
echo "[1]" > "$TMP/list.yaml"
MISSING="$TMP/missing.yaml"
FLIP='  CHANGED DEFAULT: n.create: False -> True  [BREAKING (boolean flip — turns something on or off)]'
echo "{'argo-cd': {'global': {'networkPolicy': {'create': False}}}, 'wrapperOnly': 1}" > "$TMP/wrap-old.yaml"
echo "{'global': {'networkPolicy': {'create': True}}}" > "$TMP/wrap-new.yaml"
echo "{'argo-cd': {'server': {'replicas': 2}}, 'ingress': {'enabled': True}}" > "$TMP/wrap-user.yaml"
echo "{'wrapperOnly': 1}" > "$TMP/wrap-noroot.yaml"
echo "{'argo-cd': {}}" > "$TMP/wrap-emptyroot.yaml"
WRAP_FLIP='  CHANGED DEFAULT: argo-cd.global.networkPolicy.create: False -> True  [BREAKING (boolean flip — turns something on or off)]'
WRAP_BASIS="  CHANGED DEFAULTS BASIS: the wrapper's values.yaml under 'argo-cd' — a value the wrapper pins reads as its old default, and a default it does not copy is not compared"

# mk <file> <content> — writes a fixture file, creating its directory.
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }

# has_line <name> <exact-line> — OUT holds that whole line.
has_line() {
  if grep -Fxq -- "$2" <<<"$OUT"; then ok "$1"; else fail "$1 — wanted [$2], got: $OUT"; fi
}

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

# expect_not_checked <name> <needle...> — exit 2, one NOT CHECKED line naming every needle.
expect_not_checked() {
  local name="$1" n
  shift
  if [ "$RC" -ne 2 ]; then fail "$name — exit $RC, want 2; got: $OUT"; return; fi
  case "$OUT" in
    *"$NL"*) fail "$name — NOT CHECKED spans more than one line: $OUT"; return ;;
    "$NC"*) ;;
    *) fail "$name — output does not start with [$NC]: $OUT"; return ;;
  esac
  for n in "$@"; do
    if ! grep -Fq -- "$n" <<<"$OUT"; then fail "$name — lacks [$n]: $OUT"; return; fi
  done
  if grep -Fq 'CHANGED DEFAULT:' <<<"$OUT"; then fail "$name — a finding printed before NOT CHECKED"; return; fi
  ok "$name"
}

echo "--- findings ---"
run "$TMP/stub" "$TMP/off.yaml" "$TMP/on.yaml" /dev/null
if [ "$RC" -eq 0 ] && grep -Fxq -- "$FLIP" <<<"$OUT"; then
  ok "a boolean flip is reported as BREAKING and exits 0"
else
  fail "boolean flip — exit $RC; got: $OUT"
fi

run "$TMP/stub" "$TMP/off.yaml" "$TMP/on.yaml" "$TMP/user-on.yaml"
if [ "$RC" -eq 0 ] && [ -z "$OUT" ]; then
  ok "an operator override suppresses the finding"
else
  fail "operator override — exit $RC; got: $OUT"
fi

run "$TMP/stub" "$TMP/off.yaml" "$TMP/on.yaml" "$MISSING"
if [ "$RC" -eq 0 ] && grep -Fxq -- "$FLIP" <<<"$OUT"; then
  ok "a missing operator file means no overrides, not NOT CHECKED"
else
  fail "missing operator file — exit $RC; got: $OUT"
fi

run "$TMP/stub" "$TMP/wrap-old.yaml" "$TMP/wrap-new.yaml" "$TMP/wrap-user.yaml" argo-cd
if [ "$RC" -eq 0 ] && grep -Fxq -- "$WRAP_FLIP" <<<"$OUT" && grep -Fxq -- "$WRAP_BASIS" <<<"$OUT"; then
  ok "a thin wrapper's flip under VALUES_ROOT is reported with the root prefix and both BASIS caveats"
else
  fail "thin-wrapper flip — exit $RC; got: $OUT"
fi

echo "{'global': {'networkPolicy': {'create': True}}, 'argo-cd': {'server': {'replicas': 2}}}" > "$TMP/wrap-user-global.yaml"
run "$TMP/stub" "$TMP/wrap-old.yaml" "$TMP/wrap-new.yaml" "$TMP/wrap-user-global.yaml" argo-cd
lacks "a wrapper-level global overrides the root's own global default" "networkPolicy"

echo "--- chart dirs with vendored subcharts ---"
SUBS="$TMP/subs"
for side in dep tgt; do
  mk "$SUBS/$side/values.yaml" "{'a': 1}"
  mk "$SUBS/$side/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache', 'condition': 'cache.enabled'}]}"
done
mk "$SUBS/dep/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '17.1.0'}"
mk "$SUBS/dep/charts/redis/values.yaml" "{'auth': {'enabled': False}, 'global': {'sc': ''}}"
mk "$SUBS/tgt/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '18.0.0'}"
mk "$SUBS/tgt/charts/redis/values.yaml" "{'auth': {'enabled': True}, 'global': {'sc': 'x'}}"
SUB_LINE='  SUBCHARTS: cache (charts/redis 17.1.0 -> 18.0.0, condition: cache.enabled)'
SUB_FLIP='  CHANGED DEFAULT: cache.auth.enabled: False -> True  [BREAKING (boolean flip — turns something on or off)]'
SUB_GLOBAL="  CHANGED DEFAULT: cache.global.sc: '' -> 'x'  [ADDITIVE]"

run "$TMP/stub" "$SUBS/dep" "$SUBS/tgt" /dev/null
if [ "$RC" -eq 0 ]; then ok "chart dirs walk and exit 0"; else fail "chart dirs exited $RC: $OUT"; fi
has_line "a subchart default that flips is reported under its alias" "$SUB_FLIP"
has_line "a subchart's other moved default is reported too" "$SUB_GLOBAL"
has_line "the SUBCHARTS line names the source, versions and condition" "$SUB_LINE"

echo "{'global': {'sc': 'mine'}}" > "$TMP/user-global.yaml"
run "$TMP/stub" "$SUBS/dep" "$SUBS/tgt" "$TMP/user-global.yaml"
has_line "the flip still reports when only global is overridden" "$SUB_FLIP"
lacks "the operator's top-level global overrides <sub>.global" "cache.global.sc"

echo "{'cache': {'auth': {'enabled': True}}}" > "$TMP/user-pin.yaml"
run "$TMP/stub" "$SUBS/dep" "$SUBS/tgt" "$TMP/user-pin.yaml"
lacks "an operator override under the subchart's alias suppresses the finding" "cache.auth.enabled"

PLAIN="$TMP/plain"
mk "$PLAIN/dep/values.yaml" "{'n': {'create': False}}"
mk "$PLAIN/tgt/values.yaml" "{'n': {'create': True}}"
run "$TMP/stub" "$PLAIN/dep" "$PLAIN/tgt" /dev/null
DIR_OUT="$OUT"
run "$TMP/stub" "$PLAIN/dep/values.yaml" "$PLAIN/tgt/values.yaml" /dev/null
if [ "$DIR_OUT" = "$OUT" ] && [ "$OUT" = "$FLIP" ]; then
  ok "a chart without subcharts prints the same in dir mode and file mode"
else
  fail "dir mode differs from file mode — dir: [$DIR_OUT] file: [$OUT]"
fi

WRAP="$TMP/wrapdirs"
mk "$WRAP/dep/Chart.yaml" "{'dependencies': [{'name': 'argo-cd'}]}"
mk "$WRAP/dep/values.yaml" "{'argo-cd': {'server': {'replicas': 2}}}"
mk "$WRAP/dep/charts/argo-cd/Chart.yaml" "{'name': 'argo-cd', 'version': '1.0.0'}"
mk "$WRAP/dep/charts/argo-cd/values.yaml" "{'global': {'networkPolicy': {'create': False}}}"
mk "$WRAP/tgt/Chart.yaml" "{'name': 'argo-cd', 'version': '2.0.0'}"
mk "$WRAP/tgt/values.yaml" "{'global': {'networkPolicy': {'create': True}}}"
run "$TMP/stub" "$WRAP/dep" "$WRAP/tgt" /dev/null argo-cd
has_line "a wrapper that vendors the chart reports the flip under the root" "$WRAP_FLIP"
has_line "and says the old side is the wrapper's block over the vendored defaults" \
  "  CHANGED DEFAULTS BASIS: the wrapper's values.yaml under 'argo-cd' over the vendored chart's defaults"
lacks "the root's own vendored chart is not listed as a subchart" "SUBCHARTS"
lacks "a vendored wrapper does not print the sparse-wrapper caveats" "is not compared"

echo "--- NOT CHECKED ---"
run "$TMP/stub" "$TMP/wrap-noroot.yaml" "$TMP/wrap-new.yaml" "$TMP/wrap-user.yaml" argo-cd
expect_not_checked "a VALUES_ROOT the deployed values lack" "deployed chart values" "no 'argo-cd' block"
run "$TMP/stub" "$TMP/wrap-emptyroot.yaml" "$TMP/wrap-new.yaml" /dev/null argo-cd
expect_not_checked "an empty VALUES_ROOT block in the deployed values" "deployed chart values" "the 'argo-cd' block is empty"
run "$TMP/stub" "$TMP/broken.yaml" "$TMP/on.yaml" /dev/null
expect_not_checked "unparsable deployed values" "deployed chart values"
run "$TMP/stub" "$TMP/off.yaml" "$MISSING" /dev/null
expect_not_checked "missing target values" "target chart values" "file not found"
run "$TMP/stub" "$TMP/off.yaml" "$TMP/list.yaml" /dev/null
expect_not_checked "target top level is a list" "target chart values" "not a mapping"
run "$TMP/stub" "$TMP/off.yaml" "$TMP/on.yaml" "$TMP/broken.yaml"
expect_not_checked "unparsable operator file" "operator values file"
mk "$TMP/badsub/dep/values.yaml" "{}"
mk "$TMP/badsub/dep/charts/redis/values.yaml" "{'a': "
run "$TMP/stub" "$TMP/badsub/dep" "$SUBS/tgt" /dev/null
expect_not_checked "an unparsable subchart values.yaml" "deployed chart values" "charts/redis/values.yaml" "YAMLError"
mkdir -p "$TMP/novalues"
run "$TMP/stub" "$SUBS/dep" "$TMP/novalues" /dev/null
expect_not_checked "a chart dir without a values.yaml" "target chart values" "novalues/values.yaml" "file not found"
run "$TMP/noyaml" "$TMP/off.yaml" "$TMP/on.yaml" /dev/null
expect_not_checked "PyYAML missing" "(PyYAML unavailable in this image)"

echo ""
if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: PASS"
  exit 0
fi
echo "RESULT: FAIL ($FAILURES)"
exit 1
