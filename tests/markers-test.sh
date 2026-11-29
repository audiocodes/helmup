#!/usr/bin/env bash
# markers-test.sh — fixture test for lib/helmup/markers.sh and bin/helmup-markers. Offline; no helm.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
MK="${HERE}/../lib/helmup/markers.sh"
SHIM="${HERE}/../bin/helmup-markers"
C="${HERE}/fixtures/values-diff/changed"
W=$(mktemp -d -t helmup-markers-test.XXXXXX)
trap 'rm -rf "$W"' EXIT
fail=0; n=0
ok() { n=$((n + 1)); if eval "$2"; then :; else fail=$((fail + 1)); echo "FAIL: $1"; fi; }
# cp would keep a read-only fixture read-only (the ac-skills suite runs from a read-only copy).
put() { cat "$1" > "$2"; }
HDR='# helmup: 5.4.2 -> 6.11.2: 10 upstream defaults changed (1 boolean flip, 9 other)'

# strip: only "# helmup: " lines go, wherever they are indented.
printf '%s\n# helmup:   app.replicas: 1 -> 2\napp:\n  # helmup: 5.4.2 -> 6.11.2: the chart no longer reads this key\n  legacy: true\n  # keep me\n' "$HDR" > "$W/a.yaml"
printf 'app:\n  legacy: true\n  # keep me\n' > "$W/a.want"
out=$(bash "$MK" strip "$W/a.yaml")
ok "strip removes every marker line"        'cmp -s "$W/a.yaml" "$W/a.want"'
ok "strip reports the count"                '[ "$out" = "STRIPPED 3 $W/a.yaml" ]'
printf '# see helmup docs\n#helmup: x\n# helmup x\na: 1\n' > "$W/b.yaml"; put "$W/b.yaml" "$W/b.want"
bash "$MK" strip "$W/b.yaml" >/dev/null
ok "strip keeps comments that only mention helmup" 'cmp -s "$W/b.yaml" "$W/b.want"'
printf 'a: 1\r\n# helmup: x\r\nb: 2\r\n' > "$W/crlf.yaml"; printf 'a: 1\r\nb: 2\r\n' > "$W/crlf.want"
bash "$MK" strip "$W/crlf.yaml" >/dev/null
ok "strip keeps CRLF line endings"          'cmp -s "$W/crlf.yaml" "$W/crlf.want"'
printf 'a: 1\n# helmup: x\nb: 2' > "$W/nonl.yaml"; printf 'a: 1\nb: 2' > "$W/nonl.want"
bash "$MK" strip "$W/nonl.yaml" >/dev/null
ok "strip keeps a missing final newline"    'cmp -s "$W/nonl.yaml" "$W/nonl.want"'
chmod +x "$W/a.yaml"; bash "$MK" strip "$W/a.yaml" >/dev/null
ok "strip keeps the file mode"              '[ -x "$W/a.yaml" ]'

# record on the changed-defaults fixture: no image rows, so the summary line alone.
rec() { bash "$MK" record "$1" --from 5.4.2 --to 6.11.2 --prefix app --old "$C/old.yaml" --new "$C/new.yaml" --user "$1" --user "$C/values-prod.yaml"; }
put "$C/values.yaml" "$W/values.yaml"
out=$(rec "$W/values.yaml")
ok "record reports its counts"              '[ "$out" = "RECORDED 10 $W/values.yaml images=0 flips=1 other=9 placed=0 pins=0" ]'
ok "record opens with the summary line"     '[ "$(sed -n 1p "$W/values.yaml")" = "$HDR" ]'
ok "the summary is the only line added"     '[ "$(wc -l < "$W/values.yaml")" -eq 3 ]'
ok "record never writes a credential"       '! grep -qE "oldpw1|newpw2" "$W/values.yaml"'
ok "the user keys follow the summary"       '[ "$(sed -n 2,3p "$W/values.yaml")" = "$(printf "app:\n  logLevel: info")" ]'
put "$W/values.yaml" "$W/once.yaml"; rec "$W/values.yaml" >/dev/null
ok "a second record changes nothing"        'cmp -s "$W/values.yaml" "$W/once.yaml"'
mkdir -p "$W/doc"
printf -- '---\napp:\n  logLevel: info\n' > "$W/doc/values.yaml"; rec "$W/doc/values.yaml" >/dev/null
ok "a leading --- stays the first line"     '[ "$(sed -n 1p "$W/doc/values.yaml")" = "---" ] && [ "$(sed -n 2p "$W/doc/values.yaml")" = "$HDR" ]'
put "$C/values.yaml" "$W/inj.yaml"
bash "$MK" record "$W/inj.yaml" --from $'5.4.2\nevil: true' --to 6.11.2 --prefix app --old "$C/old.yaml" --new "$C/new.yaml" --user "$W/inj.yaml" >/dev/null 2>&1; rc=$?
ok "a multi-line --from is refused"         '[ "$rc" -eq 1 ] && cmp -s "$W/inj.yaml" "$C/values.yaml"'
bash "$MK" record "$W/inj.yaml" --from 5.4.2 --to 6.11.2 --prefix 'app\nevil: true' --old "$C/old.yaml" --new "$C/new.yaml" --user "$W/inj.yaml" >/dev/null 2>&1; rc=$?
ok "a --prefix with an escape is refused"   '[ "$rc" -eq 1 ] && cmp -s "$W/inj.yaml" "$C/values.yaml"'
put "$C/values.yaml" "$W/same.yaml"
out=$(bash "$MK" record "$W/same.yaml" --from 1 --to 2 --prefix app --old "$C/old.yaml" --new "$C/old.yaml" --user "$W/same.yaml")
ok "no changed default writes no line"      '[ "$out" = "RECORDED 0 $W/same.yaml images=0 flips=0 other=0 placed=0 pins=0" ] && cmp -s "$W/same.yaml" "$C/values.yaml"'
put "$C/values.yaml" "$W/bad.yaml"
bash "$MK" record "$W/bad.yaml" --from 1 --to 2 --old "$W/missing.yaml" --new "$C/new.yaml" >/dev/null 2>&1; rc=$?
ok "a failed diff exits 1 and writes nothing" '[ "$rc" -eq 1 ] && cmp -s "$W/bad.yaml" "$C/values.yaml"'
bash "$MK" record "$W/bad.yaml" --from 1 --to 2 --old "$C/old.yaml" --new "$C/new.yaml" --user "$W/missing.yaml" >/dev/null 2>&1; rc=$?
ok "a missing --user exits 1 and writes nothing" '[ "$rc" -eq 1 ] && cmp -s "$W/bad.yaml" "$C/values.yaml"'
bash "$MK" block "$W/bad.yaml" --from 1 --to 2 --old "$C/old.yaml" --new "$C/new.yaml" >/dev/null 2>&1; rc=$?
ok "block is an unknown command now"        '[ "$rc" -eq 1 ] && cmp -s "$W/bad.yaml" "$C/values.yaml"'
printf 'a: 1\n' > "$W/one-old.yaml"; printf 'a: 2\n' > "$W/one-new.yaml"; printf 'b: 1\n' > "$W/one.yaml"
bash "$MK" record "$W/one.yaml" --from 1 --to 2 --old "$W/one-old.yaml" --new "$W/one-new.yaml" --user "$W/one.yaml" >/dev/null
ok "one change reads in the singular"       '[ "$(sed -n 1p "$W/one.yaml")" = "# helmup: 1 -> 2: 1 upstream default changed (1 other)" ]'
# --interactive writes a pin before record and its marker after: record strips every marker.
PIN='  # helmup: 5.4.2 -> 6.11.2: upstream default changed 1 -> 2, pinned'
mkdir -p "$W/pin"
printf 'app:\n  logLevel: info\n%s\n  replicas: 1\n' "$PIN" > "$W/pin/values.yaml"
out=$(rec "$W/pin/values.yaml")
ok "record drops a pin marker and counts no pinned row" '[ "$out" = "RECORDED 9 $W/pin/values.yaml images=0 flips=1 other=8 placed=0 pins=0" ] && ! grep -q "pinned" "$W/pin/values.yaml" && grep -qxF "  replicas: 1" "$W/pin/values.yaml"'

# Image tags: in-place lines above the nearest key the file has, none under a section that is off.
I="$W/img"; mkdir -p "$I"
printf 'image:\n  tag: 1.0.0\ndex:\n  enabled: true\n  image:\n    tag: d1\n  sidecar:\n    tag: s1\nredis:\n  enabled: true\n  image:\n    tag: r1\nexporter:\n  enabled: false\n  image:\n    tag: e1\nweb:\n  image:\n    tag: w1\n    pullPolicy: IfNotPresent\nreplicas: 1\nflag: false\n' > "$I/old.yaml"
sed -e 's/1\.0\.0/1.1.0/; s/d1/d2/; s/s1/s2/; s/r1/r2/; s/e1/e2/; s/w1/w2/; s/replicas: 1/replicas: 2/; s/flag: false/flag: true/' "$I/old.yaml" > "$I/new.yaml"
BASE='app:\n  dex:\n    enabled: true\n  exporter:\n    resources: {}\n  redis:\n    enabled: false\n  web:\n    image:\n      pullPolicy: Always\n'
irec() { local f="$1"; shift; bash "$MK" record "$f" --from 1.0 --to 2.0 --prefix app --old "$I/old.yaml" --new "$I/new.yaml" "$@"; }
SUM='# helmup: 1.0 -> 2.0: 8 upstream defaults changed (6 image tags, 1 boolean flip, 1 other)'
mkdir -p "$I/a"; printf "$BASE" > "$I/a/values.yaml"
out=$(irec "$I/a/values.yaml" --user "$I/a/values.yaml")
printf '%s\napp:\n  # helmup: dex.image.tag d1 -> d2 (inherited)\n  # helmup: dex.sidecar.tag s1 -> s2 (inherited)\n  dex:\n    enabled: true\n  exporter:\n    resources: {}\n  redis:\n    enabled: false\n  web:\n    # helmup: web.image.tag w1 -> w2 (inherited)\n    image:\n      pullPolicy: Always\n' "$SUM" > "$I/a.want"
ok "image rows count, off rows too"         '[ "$out" = "RECORDED 8 $I/a/values.yaml images=6 flips=1 other=1 placed=3 pins=0" ]'
ok "image lines sit above their keys, in path order, root and off rows left out" 'cmp -s "$I/a/values.yaml" "$I/a.want"'
put "$I/a/values.yaml" "$I/a.once"; irec "$I/a/values.yaml" --user "$I/a/values.yaml" >/dev/null
ok "a second record of image lines changes nothing" 'cmp -s "$I/a/values.yaml" "$I/a.once"'
mkdir -p "$I/b"; printf "$BASE" > "$I/b/values.yaml"
printf 'app:\n  exporter:\n    enabled: true\n  web:\n    image:\n      tag: w9\n' > "$I/b/values-prod.yaml"; put "$I/b/values-prod.yaml" "$I/b/prod.orig"
out=$(irec "$I/b/values.yaml" --user "$I/b/values.yaml" --user "$I/b/values-prod.yaml")
ok "a section another file turns on gets its line" '[ "$out" = "RECORDED 8 $I/b/values.yaml images=6 flips=1 other=1 placed=4 pins=0" ] && [ "$(grep -B1 "^  exporter:" "$I/b/values.yaml" | head -1)" = "  # helmup: exporter.image.tag e1 -> e2 (inherited)" ]'
ok "a tag only another file sets says where" 'grep -qxF "    # helmup: web.image.tag w1 -> w2 (inherited, set in: values-prod.yaml)" "$I/b/values.yaml"'
ok "the base gets no line for the other file's pin" '! grep -q "pin kept" "$I/b/values.yaml"'
out=$(irec "$I/b/values-prod.yaml" --user "$I/b/values.yaml" --user "$I/b/values-prod.yaml" --pins-only)
ok "--pins-only counts only its pins"       '[ "$out" = "RECORDED 0 $I/b/values-prod.yaml images=0 flips=0 other=0 placed=0 pins=1" ]'
ok "--pins-only writes the pin line and no summary" '[ "$(sed -n 1p "$I/b/values-prod.yaml")" = "app:" ] && [ "$(grep -B1 "^      tag: w9" "$I/b/values-prod.yaml" | head -1)" = "      # helmup: upstream default tag w1 -> w2, pin kept" ] && [ "$(grep -c "# helmup: " "$I/b/values-prod.yaml")" -eq 1 ]'
mkdir -p "$I/c"; printf 'app:\n  dex:\n    enabled: true\n    image:\n      tag: d0\n' > "$I/c/values.yaml"
out=$(irec "$I/c/values.yaml" --user "$I/c/values.yaml")
ok "a stale pin is not in the summary count" '[ "$out" = "RECORDED 7 $I/c/values.yaml images=5 flips=1 other=1 placed=1 pins=1" ] && [ "$(sed -n 1p "$I/c/values.yaml")" = "# helmup: 1.0 -> 2.0: 7 upstream defaults changed (5 image tags, 1 boolean flip, 1 other)" ]'
ok "a stale pin gets its line above the tag" '[ "$(grep -B1 "^      tag: d0" "$I/c/values.yaml" | head -1)" = "      # helmup: upstream default tag d1 -> d2, pin kept" ]'
ok "a tag the file sets gets no inherited line" '! grep -q "dex.image.tag" "$I/c/values.yaml"'
mkdir -p "$I/d"; printf "app:\n  dex:\n    image:\n      tag: d2\n  redis:\n    enabled: false\n    image:\n      tag: r0\n  web:\n    image:\n      tag: ''\n" > "$I/d/values.yaml"
out=$(irec "$I/d/values.yaml" --user "$I/d/values.yaml")
ok "a pin at the new default, an empty pin and a pin under an off section get no line" '[ "$out" = "RECORDED 5 $I/d/values.yaml images=3 flips=1 other=1 placed=1 pins=0" ] && ! grep -q "pin kept" "$I/d/values.yaml"'
mkdir -p "$I/e"; printf "$BASE" | sed 's/$/\r/' > "$I/e/values.yaml"
irec "$I/e/values.yaml" --user "$I/e/values.yaml" >/dev/null
ok "record lines in a CRLF file end in CRLF" '[ "$(awk "/\r\$/ { c++ } END { print c }" "$I/e/values.yaml")" -eq 14 ] && [ "$(wc -l < "$I/e/values.yaml")" -eq 14 ]'
mkdir -p "$I/f"; printf -- "---\n$BASE" > "$I/f/values.yaml"
irec "$I/f/values.yaml" --user "$I/f/values.yaml" >/dev/null
ok "the summary goes below a leading ---"   '[ "$(sed -n 1p "$I/f/values.yaml")" = "---" ] && [ "$(sed -n 2p "$I/f/values.yaml")" = "$SUM" ] && [ "$(grep -c "(inherited)" "$I/f/values.yaml")" -eq 3 ]'
mkdir -p "$I/g"; printf "$BASE" | awk '{ printf "%s%s", (NR > 1 ? "\n" : ""), $0 }' > "$I/g/values.yaml"; chmod +x "$I/g/values.yaml"
irec "$I/g/values.yaml" --user "$I/g/values.yaml" >/dev/null
ok "record keeps a missing final newline"   '[ -n "$(tail -c 1 "$I/g/values.yaml")" ] && [ "$(grep -c "# helmup: " "$I/g/values.yaml")" -eq 4 ]'
ok "record keeps the file mode"             '[ -x "$I/g/values.yaml" ]'
: > "$W/old35.yaml"; : > "$W/new35.yaml"; : > "$W/cap.yaml"
i=1; while [ "$i" -le 35 ]; do printf 'k%s:\n  tag: 1\n' "$i" >> "$W/old35.yaml"; printf 'k%s:\n  tag: 2\n' "$i" >> "$W/new35.yaml"; printf 'k%s:\n  x: 1\n' "$i" >> "$W/cap.yaml"; i=$((i + 1)); done
out=$(bash "$MK" record "$W/cap.yaml" --from 1 --to 2 --old "$W/old35.yaml" --new "$W/new35.yaml" --user "$W/cap.yaml")
ok "at most 30 image lines, all rows counted" '[ "$out" = "RECORDED 35 $W/cap.yaml images=35 flips=0 other=0 placed=30 pins=0" ] && [ "$(grep -c "(inherited)" "$W/cap.yaml")" -eq 30 ]'
ok "no prefix: bare paths, a top-level key as the anchor" '[ "$(sed -n 2,3p "$W/cap.yaml")" = "$(printf "# helmup: k1.tag 1 -> 2 (inherited)\nk1:")" ]'
printf 'jwt:\n  tag: eyJab.eyJcd.sigold1\n' > "$W/jwt-old.yaml"; printf 'jwt:\n  tag: eyJab.eyJcd.signew2\n' > "$W/jwt-new.yaml"
printf 'jwt:\n  x: 1\n' > "$W/jwt.yaml"; printf 'jwt:\n  tag: eyJab.eyJcd.pinsec3\n' > "$W/jwt-pin.yaml"
bash "$MK" record "$W/jwt.yaml" --from 1 --to 2 --old "$W/jwt-old.yaml" --new "$W/jwt-new.yaml" --user "$W/jwt.yaml" >/dev/null
bash "$MK" record "$W/jwt-pin.yaml" --from 1 --to 2 --old "$W/jwt-old.yaml" --new "$W/jwt-new.yaml" --user "$W/jwt-pin.yaml" >/dev/null
ok "a credential-like tag is written redacted" 'grep -qxF "# helmup: jwt.tag <redacted> -> <redacted> (inherited)" "$W/jwt.yaml" && ! grep -qE "sigold1|signew2" "$W/jwt.yaml"'
ok "a pin line never carries a credential"  'grep -qxF "  # helmup: upstream default tag <redacted> -> <redacted>, pin kept" "$W/jwt-pin.yaml" && ! bash "$MK" list "$W/jwt-pin.yaml" | grep -qE "sigold1|signew2|pinsec3"'

# list
out=$(bash "$MK" list "$W/values.yaml" | head -1)
ok "list prints file, line and marker"      '[ "$out" = "$W/values.yaml:1: $HDR" ]'

# The shim writes only under ./upgrade/helmup/stage of the current directory.
P="$W/proj"; mkdir -p "$P/upgrade/helmup/stage/app" "$P/elsewhere"
printf 'a: 1\n# helmup: x\n' > "$P/upgrade/helmup/stage/app/values.yaml"
printf 'a: 1\n# helmup: x\n' > "$P/elsewhere/values.yaml"; put "$P/elsewhere/values.yaml" "$P/elsewhere.want"
ln -s ../../../elsewhere/values.yaml "$P/upgrade/helmup/stage/app/link.yaml"
printf 'a: 1\n' > "$P/upgrade/helmup/stage/app/notes.txt"
put "$C/old.yaml" "$P/upgrade/helmup/old.yaml"; put "$C/new.yaml" "$P/upgrade/helmup/new.yaml"
s_rc() { (cd "$P" && bash "$SHIM" "$@" >/dev/null 2>&1); echo $?; }
ok "the shim strips a staged file"          '[ "$(s_rc strip upgrade/helmup/stage/app/values.yaml)" -eq 0 ] && ! grep -q helmup "$P/upgrade/helmup/stage/app/values.yaml"'
ok "the shim refuses a file outside the stage" '[ "$(s_rc strip elsewhere/values.yaml)" -eq 2 ] && cmp -s "$P/elsewhere/values.yaml" "$P/elsewhere.want"'
ok "the shim refuses a symlink"             '[ "$(s_rc strip upgrade/helmup/stage/app/link.yaml)" -eq 2 ] && cmp -s "$P/elsewhere/values.yaml" "$P/elsewhere.want"'
ok "the shim refuses a non-yaml file"       '[ "$(s_rc strip upgrade/helmup/stage/app/notes.txt)" -eq 2 ]'
ok "the shim refuses --old outside the scratch area" '[ "$(s_rc record upgrade/helmup/stage/app/values.yaml --from 1 --to 2 --old elsewhere/values.yaml --new upgrade/helmup/new.yaml)" -eq 2 ]'
ok "the shim runs record in the scratch area" '[ "$(s_rc record upgrade/helmup/stage/app/values.yaml --from 1 --to 2 --old upgrade/helmup/old.yaml --new upgrade/helmup/new.yaml)" -eq 0 ]'
printf 'a: 1\n' > "$P/upgrade/helmup/stage/app/values-prod.yaml"; put "$P/upgrade/helmup/stage/app/values-prod.yaml" "$P/prod.want"
ok "the shim lets record write one file only" '[ "$(s_rc record upgrade/helmup/stage/app/values.yaml upgrade/helmup/stage/app/values-prod.yaml --from 1 --to 2 --old upgrade/helmup/old.yaml --new upgrade/helmup/new.yaml)" -eq 2 ] && cmp -s "$P/upgrade/helmup/stage/app/values-prod.yaml" "$P/prod.want"'
ok "the shim accepts record --pins-only"    '[ "$(s_rc record upgrade/helmup/stage/app/values-prod.yaml --from 1 --to 2 --old upgrade/helmup/old.yaml --new upgrade/helmup/new.yaml --user upgrade/helmup/stage/app/values-prod.yaml --pins-only)" -eq 0 ]'
ok "the shim refuses --pins-only on strip"  '[ "$(s_rc strip upgrade/helmup/stage/app/values.yaml --pins-only)" -eq 2 ]'
ok "block fails through the shim too"       '[ "$(s_rc block upgrade/helmup/stage/app/values-prod.yaml --from 1 --to 2 --old upgrade/helmup/old.yaml --new upgrade/helmup/new.yaml)" -eq 1 ] && cmp -s "$P/upgrade/helmup/stage/app/values-prod.yaml" "$P/prod.want"'
ok "the shim answers --help"                '[ "$(s_rc --help)" -eq 0 ]'
ln "$P/elsewhere/values.yaml" "$P/upgrade/helmup/stage/app/hard.yaml"
ok "the shim refuses a hard-linked staged file" '[ "$(s_rc strip upgrade/helmup/stage/app/hard.yaml)" -eq 2 ] && cmp -s "$P/elsewhere/values.yaml" "$P/elsewhere.want"'
# A stage that is a symlink to a chart inside the project must not be written through.
Q="$W/proj2"; mkdir -p "$Q/upgrade/helmup" "$Q/chart"
printf 'a: 1\n# helmup: x\n' > "$Q/chart/values.yaml"; put "$Q/chart/values.yaml" "$Q/chart.want"
ln -s ../../chart "$Q/upgrade/helmup/stage"
q_rc() { (cd "$Q" && bash "$SHIM" "$@" >/dev/null 2>&1); echo $?; }
ok "the shim refuses a symlinked stage"     '[ "$(q_rc strip upgrade/helmup/stage/values.yaml)" -eq 2 ] && cmp -s "$Q/chart/values.yaml" "$Q/chart.want"'
R="$W/proj3"; mkdir -p "$R/real/helmup/stage" ; ln -s real "$R/upgrade"
printf 'a: 1\n# helmup: x\n' > "$R/real/helmup/stage/values.yaml"; put "$R/real/helmup/stage/values.yaml" "$R/v.want"
r_rc() { (cd "$R" && bash "$SHIM" "$@" >/dev/null 2>&1); echo $?; }
ok "the shim refuses a symlinked scratch root" '[ "$(r_rc strip upgrade/helmup/stage/values.yaml)" -eq 2 ] && cmp -s "$R/real/helmup/stage/values.yaml" "$R/v.want"'

echo ""
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
