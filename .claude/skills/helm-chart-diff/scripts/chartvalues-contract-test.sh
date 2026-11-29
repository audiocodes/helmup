#!/usr/bin/env bash
# chartvalues-contract-test.sh — assert chartvalues.py composes subchart defaults and fails closed.
# Needs no helm, network or PyYAML (a stub stands in), so helmup CI runs it with every *-test.sh.
# Portability: macOS /bin/bash 3.2 and BSD userland. See CLAUDE.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 not on PATH; chartvalues.py cannot run here"
  exit 0
fi

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "  FAIL: $*"; FAILURES=$((FAILURES + 1)); }
ok() { echo "  ok: $*"; }

mkdir -p "$TMP/stub"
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

# mk <file> <content> — writes a fixture file, creating its directory.
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }

# pack <stage-dir> <chart-dir-name> <out.tgz> — a chart archive rooted at <chart-dir-name>/.
pack() { mkdir -p "$(dirname "$3")"; tar -czf "$3" -C "$1" "$2"; }

cat > "$TMP/driver.py" <<'EOF2'
import json, os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[2])
import chartvalues
if os.environ.get("CV_MAX"): chartvalues.MAX_ARCHIVE_BYTES = int(os.environ["CV_MAX"])
try:
    tree, rows, glob = chartvalues.compose(sys.argv[1])
except chartvalues.ChartValuesError as e:
    print("ERR " + e.path + " :: " + e.reason); sys.exit(0)
print("TREE " + json.dumps(tree, sort_keys=True))
for r in rows: print("ROW " + "|".join(r))
print("GLOBAL " + json.dumps(glob, sort_keys=True))
EOF2

# compose <dir> [max-bytes] — sets OUT to the module's result, one line per member.
compose() {
  OUT=$(CV_MAX="${2:-}" PYTHONPATH="$TMP/stub" python3 "$TMP/driver.py" "$1" "$SCRIPT_DIR" 2>&1) || OUT="python3 exited $?: $OUT"
}

cat > "$TMP/line.py" <<'EOF3'
import json, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import chartvalues
rows = lambda j: [tuple(r) for r in json.loads(j)]
print("LINE " + chartvalues.subcharts_line(rows(sys.argv[2]), rows(sys.argv[3]), sys.argv[4] if len(sys.argv) > 4 else ""))
EOF3

# line <old-rows-json> <new-rows-json> [root] — sets OUT to the SUBCHARTS: line, prefixed LINE.
line() {
  OUT=$(PYTHONPATH="$TMP/stub" python3 "$TMP/line.py" "$SCRIPT_DIR" "$1" "$2" "${3:-}" 2>&1) || OUT="python3 exited $?: $OUT"
}

# expect_line <name> <exact-line> — OUT holds that whole line.
expect_line() {
  if grep -Fxq -- "$2" <<<"$OUT"; then ok "$1"; else fail "$1 — wanted [$2], got: $OUT"; fi
}

# expect_no_row <name> — OUT lists no subchart at all.
expect_no_row() {
  if grep -q '^ROW ' <<<"$OUT"; then fail "$1 — got: $OUT"; else ok "$1"; fi
}

# expect_err <name> <path-suffix> <reason-needle> — one ERR line naming the file and the reason.
expect_err() {
  local line
  line=$(grep '^ERR ' <<<"$OUT" || true)
  case "$line" in
    "ERR "*"$2 :: "*"$3"*) ok "$1" ;;
    *) fail "$1 — wanted ERR ...$2 :: ...$3, got: $OUT" ;;
  esac
}

echo "--- a chart without subcharts ---"
D="$TMP/plain"
mk "$D/values.yaml" "{'a': 1}"
compose "$D"
expect_line "the tree is the chart's own values" 'TREE {"a": 1}'
expect_no_row "no subchart row"
expect_line "no global defaults" 'GLOBAL {}'

mk "$TMP/emptyvals/values.yaml" ""
compose "$TMP/emptyvals"
expect_line "an empty values.yaml is an empty tree" 'TREE {}'

echo "--- alias, name and directory keys ---"
D="$TMP/alias"
mk "$D/values.yaml" "{'a': 1}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache', 'condition': 'cache.enabled'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '17.1.0'}"
mk "$D/charts/redis/values.yaml" "{'auth': {'enabled': False}, 'global': {'x': 1}}"
compose "$D"
expect_line "a subchart nests under its dependency alias" \
  'TREE {"a": 1, "cache": {"auth": {"enabled": false}, "global": {"x": 1}}}'
expect_line "the row carries source, version and condition" 'ROW cache|charts/redis|17.1.0|cache.enabled'
expect_line "the subchart's global defaults are returned" 'GLOBAL {"x": 1}'

D="$TMP/byname"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '1.0.0'}"
mk "$D/charts/redis/values.yaml" "{'k': 1}"
compose "$D"
expect_line "a dependency without an alias keys by name" 'ROW redis|charts/redis|1.0.0|'

D="$TMP/undeclared"
mk "$D/values.yaml" "{}"
mk "$D/charts/r/Chart.yaml" "{'name': 'redis'}"
mk "$D/charts/r/values.yaml" "{'k': 1}"
mk "$D/charts/foo/values.yaml" "{'k': 2}"
compose "$D"
expect_line "an undeclared subchart keys by its Chart.yaml name" 'ROW redis|charts/r||'
expect_line "a subchart without a Chart.yaml keys by directory name" 'ROW foo|charts/foo||'
expect_line "a subchart without a Chart.yaml still composes" \
  'TREE {"foo": {"k": 2}, "redis": {"k": 1}}'

D="$TMP/multi"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'a'}, {'name': 'redis', 'alias': 'b'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis'}"
mk "$D/charts/redis/values.yaml" "{'k': 1}"
compose "$D"
expect_line "one chart under two aliases composes under both" 'TREE {"a": {"k": 1}, "b": {"k": 1}}'
expect_line "and gets a row for each" 'ROW b|charts/redis||'

echo "--- precedence ---"
D="$TMP/parentwins"
mk "$D/values.yaml" "{'cache': {'auth': {'enabled': True}, 'nul': None}}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis'}"
mk "$D/charts/redis/values.yaml" "{'auth': {'enabled': False, 'port': 6379}, 'nul': 5}"
compose "$D"
expect_line "the parent's block wins, and a null it sets removes the subchart's key" \
  'TREE {"cache": {"auth": {"enabled": true, "port": 6379}}}'

echo "--- null deletes ---"
D="$TMP/nulldel"
mk "$D/values.yaml" "{'cache': {'legacy': None, 'auth': {'enabled': None}, 'undeclared': None}, 'top': None}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis'}"
mk "$D/charts/redis/values.yaml" "{'legacy': 1, 'auth': {'enabled': True, 'port': 6379}, 'keep': 2}"
compose "$D"
expect_line "a null removes a declared key, nested ones too, and the rest stays" \
  'TREE {"cache": {"auth": {"port": 6379}, "keep": 2, "undeclared": null}, "top": null}'

D="$TMP/nullblock"
mk "$D/values.yaml" "{'cache': None}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis'}"
mk "$D/charts/redis/values.yaml" "{'a': 1}"
compose "$D"
expect_line "a null for a whole subchart block removes the block" 'TREE {}'

D="$TMP/nullchain"
mk "$D/values.yaml" "{'cache': {'lib': {'keep': None}}}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis', 'dependencies': [{'name': 'common', 'alias': 'lib'}]}"
mk "$D/charts/redis/values.yaml" "{'lib': {'drop': None}, 'own': None}"
mk "$D/charts/redis/charts/common/Chart.yaml" "{'name': 'common'}"
mk "$D/charts/redis/charts/common/values.yaml" "{'drop': 1, 'keep': 2, 'stay': 3}"
compose "$D"
expect_line "each level's null removes the level below it, and an undeclared one stays" \
  'TREE {"cache": {"lib": {"stay": 3}, "own": null}}'

echo "--- recursion ---"
D="$TMP/nested"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '2.0.0', 'dependencies': [{'name': 'common', 'alias': 'lib'}]}"
mk "$D/charts/redis/values.yaml" "{'global': {'a': 1}}"
mk "$D/charts/redis/charts/common/Chart.yaml" "{'name': 'common', 'version': '1.0.0'}"
mk "$D/charts/redis/charts/common/values.yaml" "{'global': {'b': 2}, 'k': 3}"
compose "$D"
expect_line "a nested subchart chains its keys" \
  'TREE {"cache": {"global": {"a": 1}, "lib": {"global": {"b": 2}, "k": 3}}}'
expect_line "the nested row is dotted" 'ROW cache.lib|charts/redis/charts/common|1.0.0|'
expect_line "global defaults of every level are united" 'GLOBAL {"a": 1, "b": 2}'

echo "--- archives ---"
D="$TMP/tgz"
S="$TMP/stage-redis"
mk "$S/redis/Chart.yaml" "{'name': 'redis', 'version': '17.1.0'}"
mk "$S/redis/values.yaml" "{'auth': {'enabled': False}}"
mk "$S/redis/templates/bad.yaml" "not yaml {"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
pack "$S" redis "$D/charts/redis-17.1.0.tgz"
compose "$D"
expect_line "a .tgz subchart is read in memory under its alias" 'TREE {"cache": {"auth": {"enabled": false}}}'
expect_line "its row names the archive" 'ROW cache|charts/redis-17.1.0.tgz|17.1.0|'

D="$TMP/tgz-nested"
IN="$TMP/stage-inner"
OUTER="$TMP/stage-outer"
mk "$IN/common/Chart.yaml" "{'name': 'common', 'version': '1.0.0'}"
mk "$IN/common/values.yaml" "{'z': 1}"
mk "$OUTER/outer/Chart.yaml" "{'name': 'outer', 'version': '2.0.0'}"
mk "$OUTER/outer/values.yaml" "{'k': 1}"
pack "$IN" common "$OUTER/outer/charts/common-1.0.0.tgz"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'outer', 'alias': 'o'}]}"
pack "$OUTER" outer "$D/charts/outer-2.0.0.tgz"
compose "$D"
expect_line "an archive inside an archive is read" 'TREE {"o": {"common": {"z": 1}, "k": 1}}'
expect_line "its row chains both archives" \
  'ROW o.common|charts/outer-2.0.0.tgz/charts/common-1.0.0.tgz|1.0.0|'

D="$TMP/appledouble"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/._redis-17.1.0.tgz" "AppleDouble junk"
pack "$S" redis "$D/charts/redis-17.1.0.tgz"
compose "$D"
expect_line "a ._ AppleDouble file beside an archive is not read" 'ROW cache|charts/redis-17.1.0.tgz|17.1.0|'

D="$TMP/appledouble-member"
AD="$TMP/stage-ad"
mk "$AD/redis/Chart.yaml" "{'name': 'redis', 'version': '1.0.0'}"
mk "$AD/redis/values.yaml" "{'k': 1}"
mk "$AD/redis/charts/._junk.tgz" "AppleDouble junk"
mk "$AD/redis/._values.yaml" "AppleDouble junk"
mk "$D/values.yaml" "{}"
pack "$AD" redis "$D/charts/redis-1.0.0.tgz"
compose "$D"
expect_line "._ members inside an archive are not read" 'TREE {"redis": {"k": 1}}'

D="$TMP/dirwins"
mk "$D/values.yaml" "{}"
mk "$D/Chart.yaml" "{'dependencies': [{'name': 'redis', 'alias': 'cache'}]}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis', 'version': '9.9.9'}"
mk "$D/charts/redis/values.yaml" "{'from': 'dir'}"
pack "$S" redis "$D/charts/redis-17.1.0.tgz"
compose "$D"
expect_line "a directory wins over an archive of the same chart" 'TREE {"cache": {"from": "dir"}}'
expect_line "and only the directory gets a row" 'ROW cache|charts/redis|9.9.9|'

echo "--- fails closed ---"
D="$TMP/badvals"
mk "$D/values.yaml" "{}"
mk "$D/charts/redis/values.yaml" "not yaml {"
compose "$D"
expect_err "an unparsable subchart values.yaml names the file" "charts/redis/values.yaml" "YAMLError"

D="$TMP/linkvals"
mk "$TMP/outside.yaml" "{'secret': 1}"
mk "$D/values.yaml" "{}"
mk "$D/charts/redis/Chart.yaml" "{'name': 'redis'}"
ln -s "$TMP/outside.yaml" "$D/charts/redis/values.yaml"
compose "$D"
expect_err "a symlinked subchart values.yaml is refused, not read" "charts/redis/values.yaml" "symlink not followed"

D="$TMP/linkcharts"
mk "$TMP/outside-charts/redis/values.yaml" "{'secret': 1}"
mk "$D/values.yaml" "{}"
ln -s "$TMP/outside-charts" "$D/charts"
compose "$D"
expect_err "a symlinked charts/ directory is refused, not followed" "linkcharts/charts" "symlink not followed"

D="$TMP/linksubdir"
mk "$D/values.yaml" "{}"
mkdir -p "$D/charts"
ln -s "$TMP/outside-charts/redis" "$D/charts/redis"
compose "$D"
expect_err "a symlinked subchart directory is refused, not skipped" "charts/redis" "symlink not followed"

D="$TMP/linkdangling"
mk "$D/values.yaml" "{}"
mkdir -p "$D/charts"
ln -s "$TMP/does-not-exist" "$D/charts/redis"
compose "$D"
expect_err "a dangling symlink under charts/ is refused, not skipped" "charts/redis" "symlink not followed"

D="$TMP/linkfile"
mk "$D/values.yaml" "{}"
mkdir -p "$D/charts"
ln -s "$TMP/outside.yaml" "$D/charts/redis"
compose "$D"
expect_err "a file-target symlink under charts/ is refused, not skipped" "charts/redis" "symlink not followed"

D="$TMP/linktgz"
mk "$D/values.yaml" "{}"
pack "$S" redis "$TMP/real.tgz"
mkdir -p "$D/charts"
ln -s "$TMP/real.tgz" "$D/charts/redis-17.1.0.tgz"
compose "$D"
expect_err "a symlinked subchart archive is refused, not read" "charts/redis-17.1.0.tgz" "symlink not followed"

D="$TMP/badchart"
mk "$D/values.yaml" "{}"
mk "$D/charts/redis/Chart.yaml" "[1, 2]"
compose "$D"
expect_err "a subchart Chart.yaml that is not a mapping names the file" "charts/redis/Chart.yaml" "not a mapping"

D="$TMP/badtgz"
mk "$D/values.yaml" "{}"
mk "$D/charts/junk.tgz" "this is not gzip"
compose "$D"
expect_err "a corrupt archive names the file" "charts/junk.tgz" "not a readable chart archive"

D="$TMP/badintgz"
BAD="$TMP/stage-bad"
mk "$BAD/redis/Chart.yaml" "{'name': 'redis'}"
mk "$BAD/redis/values.yaml" "not yaml {"
mk "$D/values.yaml" "{}"
pack "$BAD" redis "$D/charts/redis-1.tgz"
compose "$D"
expect_err "an unparsable file inside an archive names archive and member" \
  "charts/redis-1.tgz!/redis/values.yaml" "YAMLError"

compose "$TMP/plain" "0"
expect_line "a chart with no archive ignores the byte cap" 'TREE {"a": 1}'
compose "$TMP/tgz" "5"
expect_err "an archive file over the byte cap is refused unread" "charts/redis-17.1.0.tgz" "archive file size exceeds"

D="$TMP/bomb"
BOMB="$TMP/stage-bomb"
mk "$BOMB/redis/Chart.yaml" "{'name': 'redis'}"
mk "$BOMB/redis/values.yaml" "{'k': 1}"
mkdir -p "$BOMB/redis/templates"
head -c 5000 /dev/zero | tr '\0' 'a' > "$BOMB/redis/templates/big.yaml"
mk "$D/values.yaml" "{}"
pack "$BOMB" redis "$D/charts/redis-1.tgz"
compose "$D"
expect_line "an archive with a large template member is read under the default cap" 'TREE {"redis": {"k": 1}}'
compose "$D" 1000
expect_err "a large non-chart member still counts against the decompressed cap" \
  "charts/redis-1.tgz" "decompressed size exceeds"

D="$TMP/paxbomb"
mk "$D/values.yaml" "{}"
mkdir -p "$D/charts"
python3 - "$D/charts/redis-1.tgz" <<'PYEOF'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w:gz", format=tarfile.PAX_FORMAT) as tf:
    for name, body in (("redis/Chart.yaml", b"{'name': 'redis'}"), ("redis/values.yaml", b"{'k': 1}")):
        ti = tarfile.TarInfo(name)
        ti.size = len(body)
        ti.pax_headers = {"comment": "a" * 5000}
        tf.addfile(ti, io.BytesIO(body))
PYEOF
compose "$D"
expect_line "an archive with PAX extension headers is read under the default cap" 'TREE {"redis": {"k": 1}}'
compose "$D" 1000
expect_err "PAX extension headers count against the decompressed cap" "charts/redis-1.tgz" "decompressed size exceeds"

D="$TMP/truncated"
mk "$D/values.yaml" "{}"
mkdir -p "$D/charts"
head -c 60 "$TMP/paxbomb/charts/redis-1.tgz" > "$D/charts/redis-1.tgz"
compose "$D"
expect_err "a truncated archive is refused" "charts/redis-1.tgz" "not a readable chart archive"

mkdir -p "$TMP/novals"
compose "$TMP/novals"
expect_err "a missing top-level values.yaml is refused" "novals/values.yaml" "file not found"

echo "--- the SUBCHARTS line ---"
R17='[["cache", "charts/redis", "17.1.0", "cache.enabled"]]'
line '[]' '[]'
expect_line "no subchart on either side prints nothing" 'LINE '
line "$R17" "$R17"
expect_line "an unchanged subchart names source, version and condition" \
  'LINE SUBCHARTS: cache (charts/redis 17.1.0, condition: cache.enabled)'
line "$R17" '[["cache", "charts/redis", "18.0.0", "cache.enabled"]]'
expect_line "a version bump in place shows old -> new" \
  'LINE SUBCHARTS: cache (charts/redis 17.1.0 -> 18.0.0, condition: cache.enabled)'
line "$R17" '[["cache", "charts/redis-18.0.0.tgz", "18.0.0", "cache.enabled"]]'
expect_line "a dir that becomes an archive shows both sides" \
  'LINE SUBCHARTS: cache (charts/redis 17.1.0 -> charts/redis-18.0.0.tgz 18.0.0, condition: cache.enabled)'
line '[]' "$R17"
expect_line "a new subchart is added" 'LINE SUBCHARTS: cache (added, charts/redis 17.1.0, condition: cache.enabled)'
line "$R17" '[]'
expect_line "a dropped subchart is removed" 'LINE SUBCHARTS: cache (removed, charts/redis 17.1.0, condition: cache.enabled)'
line '[["a", "charts/x", "1", ""], ["b", "charts/y", "", ""]]' '[["a", "charts/x", "1", ""], ["b", "charts/y", "", ""]]'
expect_line "subcharts list in key order and an empty version leaves no gap" \
  'LINE SUBCHARTS: a (charts/x 1), b (charts/y)'

ROOT_OLD='[["argo-cd", "charts/argo-cd", "1.0.0", ""], ["argo-cd.redis-ha", "charts/argo-cd/charts/redis-ha", "4.0.0", ""]]'
line "$ROOT_OLD" '[["redis-ha", "charts/redis-ha", "4.0.0", ""]]' argo-cd
expect_line "under a root only the subcharts below it count, keyed with the root" \
  'LINE SUBCHARTS: argo-cd.redis-ha (charts/argo-cd/charts/redis-ha 4.0.0 -> charts/redis-ha 4.0.0)'
line '[["argo-cd", "charts/argo-cd", "1.0.0", ""]]' '[]' argo-cd
expect_line "under a root, the root's own chart is not a subchart" 'LINE '

echo "--- writes nothing ---"
if [ -d "$SCRIPT_DIR/__pycache__" ]; then fail "importing chartvalues left a __pycache__ in the skill tree"; else ok "no __pycache__ in the skill tree"; fi

echo ""
if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: PASS"
  exit 0
fi
echo "RESULT: FAIL ($FAILURES)"
exit 1
