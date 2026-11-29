#!/usr/bin/env bash
# gap.sh — the version steps an upgrade crosses, and a recommended stop in each.
# Usage: gap.sh --current <v> --target <v> (--listing <file> | --helm-repo <url> --chart-name <name>)
#   --listing      a discover.sh listing (rows with "chart=<v>", then its LISTED_COUNT trailer)
#   --helm-repo    run discover.sh --list-all for the chart instead; an oci:// registry has no
#                  index to list, so its stops are not checked
# A step is a major version, or a minor version while the major is 0 (semver lets any 0.x minor
# break). A stop is the newest stable version of each step from the current one up to the
# target's, newer than current and not newer than the target. It is a rule of thumb, never an
# upstream claim: an upstream migration guide that names another path wins.
# Output, exit 0: GAP_STATUS (ok | not-checked (<reason>)), GAP_CROSSED (steps crossed; leaving
# 0.x, its later minors are counted from the listing), GAP_FROM, GAP_TO (step labels: 5, 0.25),
# GAP_STOPS (space-separated, as listed), GAP_LINE (the summary line).
# Exit 1: a missing argument, an unparseable version, or a target not newer than current.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "gap.sh: $1" >&2; exit 1; }
CUR=""; TGT=""; LISTING=""; REPO=""; NAME=""
while [ $# -gt 0 ]; do
  case "$1" in
    --current) CUR="${2:-}"; shift 2 || die "--current needs a value" ;;
    --target) TGT="${2:-}"; shift 2 || die "--target needs a value" ;;
    --listing) LISTING="${2:-}"; shift 2 || die "--listing needs a file" ;;
    --helm-repo) REPO="${2:-}"; shift 2 || die "--helm-repo needs a URL" ;;
    --chart-name) NAME="${2:-}"; shift 2 || die "--chart-name needs a name" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$CUR" ] && [ -n "$TGT" ] || { usage >&2; exit 1; }
[ -n "$LISTING" ] || { [ -n "$REPO" ] && [ -n "$NAME" ]; } || { usage >&2; exit 1; }
for v in "$CUR" "$TGT"; do
  printf '%s\n' "$v" | grep -Eq '^v?[0-9]+(\.[0-9]+){0,2}$' || die "not a MAJOR.MINOR.PATCH version: $v"
done

TMP=$(mktemp -d -t helmup-gap.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
REASON=""
if [ -n "$LISTING" ]; then
  [ -r "$LISTING" ] || die "cannot read: $LISTING"
  cp "$LISTING" "$TMP/listing"
else
  case "$REPO" in
    oci://*) REASON="OCI registry"; : > "$TMP/listing" ;;
    *) HELMUP_STANDALONE=1 bash "${ROOT}/.claude/skills/helm-chart-discover/scripts/discover.sh" \
         --list-all --helm-repo "$REPO" --chart-name "$NAME" > "$TMP/listing" 2>/dev/null || : > "$TMP/listing" ;;
  esac
fi

awk -v cur="$CUR" -v tgt="$TGT" -v reason="$REASON" '
  function key(v,   a) { sub(/^v/, "", v); split(v, a, "."); return sprintf("%09d%09d%09d", a[1] + 0, a[2] + 0, a[3] + 0) }
  function unit(v,   a) { sub(/^v/, "", v); split(v, a, "."); return (a[1] + 0 > 0) ? 1000000 + a[1] : a[2] + 0 }
  function label(v,   a) { sub(/^v/, "", v); split(v, a, "."); return (a[1] + 0 > 0) ? a[1] + 0 : "0." (a[2] + 0) }
  BEGIN { ck = key(cur); tk = key(tgt); cu = unit(cur); tu = unit(tgt); cl = label(cur); tl = label(tgt) }
  /^TRUNCATED=true$/ { truncated = 1 }
  match($0, /chart=[^ ]+/) {
    v = substr($0, RSTART + 6, RLENGTH - 6); rows++
    if (v !~ /^v?[0-9]+([.][0-9]+)?([.][0-9]+)?$/) next  # mawk: no {m,n} intervals
    k = key(v); u = unit(v)
    if (u < 1000000 && u > cu) zero[u] = 1
    if (k > ck && k <= tk && u < tu && (!(u in bk) || k > bk[u])) { bk[u] = k; best[u] = v }
  }
  END {
    if (tk <= ck) exit 3
    if (cu >= 1000000) kind = "major"; else if (tu < 1000000) kind = "minor"; else kind = "leave"
    if (kind == "leave") { n = tu - 1000000; for (u in zero) n++ }
    else n = tu - cu
    ns = 0; for (u in best) { ns++; us[ns] = u + 0 }
    for (i = 2; i <= ns; i++) { x = us[i]; j = i - 1; while (j > 0 && us[j] > x) { us[j + 1] = us[j]; j-- }; us[j + 1] = x }
    stops = ""; for (i = 1; i <= ns; i++) stops = stops (i > 1 ? " " : "") best[us[i]]
    if (n > 0 && reason == "" && truncated) reason = "listing truncated"
    if (n > 0 && reason == "" && !rows) reason = "listing unavailable"
    zero_note = "; before 1.0 any minor release may break"
    if (kind == "major") span = sprintf("crosses %d %s (%s -> %s)", n, (n == 1) ? "major" : "majors", cl, tl)
    else if (kind == "minor") span = sprintf("crosses %d minor %s of a 0.x chart (%s -> %s)%s", n, (n == 1) ? "version" : "versions", cl, tl, zero_note)
    else span = sprintf("crosses from 0.x to %s.x (%s -> %s)%s", tl, cl, tl, zero_note)
    if (n == 0) { status = "ok"; stops = ""; line = (kind == "major") ? "Gap: none (same major)" : "Gap: none (same minor of a 0.x chart)" }
    else if (reason != "") { status = "not-checked (" reason ")"; stops = ""
      line = sprintf("Gap: %s. Stops not checked (%s)", span, reason) }
    else if (stops == "") { status = "ok"
      line = sprintf("Gap: %s. No earlier stop: %s is the newest %s.x (rule of thumb)", span, cur, cl) }
    else { status = "ok"; first = stops; sub(/ .*/, "", first)
      line = sprintf("Gap: %s. Recommended first stop: %s (rule of thumb)", span, first) }
    printf "GAP_STATUS=%s\nGAP_CROSSED=%d\nGAP_FROM=%s\nGAP_TO=%s\nGAP_STOPS=%s\nGAP_LINE=%s\n", status, n, cl, tl, stops, line
  }' "$TMP/listing"
rc=$?
[ "$rc" -eq 3 ] && die "target $TGT is not newer than current $CUR"
exit "$rc"
