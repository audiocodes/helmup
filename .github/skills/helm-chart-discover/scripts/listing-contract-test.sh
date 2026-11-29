#!/usr/bin/env bash
#
# listing-contract-test.sh — assert discover.sh's listing contract holds.
#
# Why this exists: almost everything else enforcing "a version listing never omits a
# version" is prose in an agent card, and nothing checks prose. The trailer is the one
# machine-checkable half, so it is the one thing worth a test:
#
#   1. every listing mode emits the full trailer
#   2. LISTED_COUNT equals the number of version rows actually printed
#      (a count that disagrees with its own list is the exact shape of the bug —
#      a truncated listing that reads as complete)
#   3. --list-span / --list-all never report TRUNCATED=true
#   4. --list-recent reports TRUNCATED=true when it hides versions
#   5. no version appears twice, fed the doubled payload that caused the real bug
#   6. a span excludes its floor and includes everything above it, ordered numerically
#   7. exit codes are asserted, not swallowed
#
# It drives discover.sh through DISCOVER_FAKE_SEARCH_JSON rather than a real helm repo.
# That is deliberate and is what makes this runnable in CI: the only helm-bearing CI
# image has no python3, and helm has no file:// protocol handler, so a fixture-repo
# test could not run there. Every invariant above is a property of discover.sh's
# parse/filter/render pipeline, which the seam feeds directly — no helm, no server,
# no port, no network.
#
# Portability: macOS /bin/bash 3.2 and BSD userland. See CLAUDE.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DISCOVER="${SCRIPT_DIR}/discover.sh"

FAILURES=0
CHECKS=0

fail() {
  echo "FINDING: $*"
  FAILURES=$((FAILURES + 1))
}

pass() {
  CHECKS=$((CHECKS + 1))
}

field() {
  printf '%s\n' "$2" | grep "^${1}=" | head -n 1 | cut -d= -f2-
}

# Count rendered SPAN rows only. A span row leads with its tag ("  widget-2.1.0
# chart=..."); the "Deployed" line has no tag ("  chart=1.9.2 ...") and must not be
# counted, or the floor would look like a span member.
count_rows() {
  printf '%s\n' "$1" | grep -c '^  [^ ][^ ]*  *chart=' || true
}

assert_trailer_complete() {
  local label="$1" out="$2" f
  for f in LISTED_COUNT SPAN_FROM SPAN_TO TRUNCATED PRERELEASES_INCLUDED APPVERSION_FIDELITY; do
    if ! grep -q "^${f}=" <<<"$out"; then
      fail "${label}: trailer is missing ${f} — a consumer cannot tell whether this listing is complete"
      return 1
    fi
  done
  pass
  return 0
}

# THE core invariant: the stated count must match the printed list.
assert_count_matches_rows() {
  local label="$1" out="$2" stated actual
  stated=$(field LISTED_COUNT "$out")
  actual=$(count_rows "$out")
  if [ "${stated:-x}" != "${actual:-y}" ]; then
    fail "${label}: LISTED_COUNT=${stated} but ${actual} version rows were printed"
    return 1
  fi
  pass
  return 0
}

assert_no_duplicate_versions() {
  local label="$1" out="$2" dupes
  dupes=$(printf '%s\n' "$out" \
    | sed -n 's/^  .*chart=\([^ ]*\).*/\1/p' \
    | sort \
    | uniq -d)
  if [ -n "$dupes" ]; then
    fail "${label}: duplicate versions in one listing (helm-search alias doubling?): $(printf '%s' "$dupes" | tr '\n' ' ')"
    return 1
  fi
  pass
  return 0
}

assert_field() {
  local label="$1" out="$2" name="$3" want="$4" got
  got=$(field "$name" "$out")
  if [ "$got" != "$want" ]; then
    fail "${label}: expected ${name}=${want}, got ${name}=${got:-<absent>}"
    return 1
  fi
  pass
  return 0
}

assert_exit() {
  local label="$1" want="$2" got="$3"
  if [ "$got" != "$want" ]; then
    fail "${label}: expected exit ${want}, got ${got}"
    return 1
  fi
  pass
  return 0
}

# --- Fixtures ------------------------------------------------------------------

FIXTURE_DIR=$(mktemp -d) || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$FIXTURE_DIR" 2>/dev/null || true' EXIT INT TERM

ALIAS="_fixture"
CHART="widget"

# One entry per line, exactly the shape `helm search repo --versions -o json` emits.
# 1.9.10 is present specifically to catch lexical ordering: "1.9.10" < "1.9.2" as a
# string, so a lexical sort drops it out of a span floored at 1.9.2.
emit_entry() {
  printf '{"name":"%s","version":"%s","app_version":"%s","description":"d"}' "$1" "$2" "$3"
}

build_fixture() {
  # $1 = output path, $2 = "double" to also emit a shadow-alias copy of every entry
  #
  # 2.0.2|v8.9.0 is a BACKPORT: a higher chart version carrying a LOWER appVersion than
  # its neighbours. It exists so the unpinned-appVersion neighbour search cannot pass by
  # keying on chart order — the greatest app below v9.1.5 is v9.1.0 (chart 2.0.1), and a
  # chart-ordered scan would hit this row first and report v8.9.0.
  #
  # 1.7.0-dev is a prerelease that is NOT -rc/-alpha/-beta, so a hand-picked exclusion
  # list would let it into the stable listing.
  local out="$1" mode="${2:-single}" first=1 e n
  {
    printf '['
    for e in "2.1.0|v9.2.0" "2.0.2|v8.9.0" "2.0.1|v9.1.0" "2.0.0|v9.1.0" "1.9.10|v9.0.0" "1.9.2|v9.0.0" "1.9.0|v8.4.0" "1.8.0-rc.1|v8.3.0-rc.1" "1.7.0-dev|v8.2.0-dev"; do
      for n in "${ALIAS}" "_helm-upgrade-${CHART}"; do
        if [ "$mode" != "double" ] && [ "$n" != "${ALIAS}" ]; then
          continue
        fi
        [ "$first" -eq 1 ] || printf ','
        first=0
        emit_entry "${n}/${CHART}" "${e%%|*}" "${e##*|}"
      done
    done
    printf ']'
  } > "$out"
}

FIXTURE="${FIXTURE_DIR}/single.json"
FIXTURE_DOUBLED="${FIXTURE_DIR}/doubled.json"
build_fixture "$FIXTURE" single
build_fixture "$FIXTURE_DOUBLED" double

# Drive discover.sh through the seam. --helm-repo is still required (it selects the
# helm branch) but is never dialled.
run_discover() {
  local json="$1"; shift
  DISCOVER_FAKE_SEARCH_JSON="$json" bash "$DISCOVER" \
    --helm-repo "http://fixture.invalid" --helm-repo-name "$ALIAS" --chart-name "$CHART" "$@" 2>&1
}

# Same, capturing the exit status instead of the output.
run_discover_status() {
  local json="$1"; shift
  DISCOVER_FAKE_SEARCH_JSON="$json" bash "$DISCOVER" \
    --helm-repo "http://fixture.invalid" --helm-repo-name "$ALIAS" --chart-name "$CHART" "$@" >/dev/null 2>&1
}

echo "--- 1. --list-all: complete, untruncated, no duplicates ---"
OUT_ALL=$(run_discover "$FIXTURE" --list-all || true)
assert_trailer_complete "--list-all" "$OUT_ALL" || true
assert_count_matches_rows "--list-all" "$OUT_ALL" || true
assert_no_duplicate_versions "--list-all" "$OUT_ALL" || true
assert_field "--list-all" "$OUT_ALL" TRUNCATED false || true
assert_field "--list-all" "$OUT_ALL" PRERELEASES_INCLUDED false || true
assert_field "--list-all" "$OUT_ALL" LISTED_COUNT 7 || true
# Negative control for section 11: every fixture entry carries an app_version, so `full`
# here is what makes `partial` there meaningful rather than a value nothing avoids.
assert_field "--list-all" "$OUT_ALL" APPVERSION_FIDELITY full || true
if grep -q 'chart=1.8.0-rc.1' <<<"$OUT_ALL"; then
  fail "--list-all: a pre-release was listed while PRERELEASES_INCLUDED=false"
else
  pass
fi
# -dev is a SemVer prerelease but not -rc/-alpha/-beta: a hand-picked exclusion list
# lets it through, and it then inflates the count and the span.
if grep -q 'chart=1.7.0-dev' <<<"$OUT_ALL"; then
  fail "--list-all: prerelease 1.7.0-dev leaked in — the filter is matching a fixed list of identifiers instead of any prerelease"
else
  pass
fi
run_discover_status "$FIXTURE" --list-all && st=0 || st=$?
assert_exit "--list-all" 0 "$st" || true

echo "--- 2. the doubling that caused the bug is deduplicated ---"
# This is the real reproduction: the payload carries every version twice, once per
# alias, exactly as helm returns it when a user-added alias shadows _helm-upgrade-*.
OUT_DOUBLED=$(run_discover "$FIXTURE_DOUBLED" --list-all || true)
assert_no_duplicate_versions "doubled payload" "$OUT_DOUBLED" || true
assert_count_matches_rows "doubled payload" "$OUT_DOUBLED" || true
assert_field "doubled payload" "$OUT_DOUBLED" LISTED_COUNT 7 || true

echo "--- 3. --include-prereleases widens the listing and says so ---"
OUT_PRE=$(run_discover "$FIXTURE" --list-all --include-prereleases || true)
assert_field "--include-prereleases" "$OUT_PRE" PRERELEASES_INCLUDED true || true
assert_count_matches_rows "--include-prereleases" "$OUT_PRE" || true
assert_field "--include-prereleases" "$OUT_PRE" LISTED_COUNT 9 || true

echo "--- 4. --list-span excludes the floor, includes everything above ---"
OUT_SPAN=$(run_discover "$FIXTURE" --list-span 1.9.2 || true)
assert_trailer_complete "--list-span" "$OUT_SPAN" || true
assert_count_matches_rows "--list-span" "$OUT_SPAN" || true
assert_no_duplicate_versions "--list-span" "$OUT_SPAN" || true
assert_field "--list-span" "$OUT_SPAN" TRUNCATED false || true
assert_field "--list-span" "$OUT_SPAN" SPAN_FROM 1.9.2 || true
assert_field "--list-span" "$OUT_SPAN" SPAN_TO 2.1.0 || true
# Above 1.9.2: 1.9.10, 2.0.0, 2.0.1, 2.0.2, 2.1.0 — five.
assert_field "--list-span" "$OUT_SPAN" LISTED_COUNT 5 || true
if grep -q "^  ${CHART}-1\.9\.2  " <<<"$OUT_SPAN"; then
  fail "--list-span: the floor 1.9.2 appeared as a span member (span is exclusive of its floor)"
else
  pass
fi
if grep -q 'chart=1.9.10' <<<"$OUT_SPAN"; then
  pass
else
  fail "--list-span: 1.9.10 is missing — versions are being compared lexically, not numerically"
fi

echo "--- 5. --list-recent declares its own truncation ---"
OUT_RECENT=$(run_discover "$FIXTURE" --list-recent 2 || true)
assert_trailer_complete "--list-recent 2" "$OUT_RECENT" || true
assert_count_matches_rows "--list-recent 2" "$OUT_RECENT" || true
assert_field "--list-recent 2" "$OUT_RECENT" TRUNCATED true || true
assert_field "--list-recent 2" "$OUT_RECENT" LISTED_COUNT 2 || true

echo "--- 6. --list-recent large enough to hide nothing is not truncated ---"
OUT_RECENT_ALL=$(run_discover "$FIXTURE" --list-recent 99 || true)
assert_field "--list-recent 99" "$OUT_RECENT_ALL" TRUNCATED false || true
assert_count_matches_rows "--list-recent 99" "$OUT_RECENT_ALL" || true

echo "--- 7. an unresolvable span floor degrades LOUDLY and omits nothing ---"
OUT_NOFLOOR=$(run_discover "$FIXTURE" --list-span 0.0.1 || true)
if grep -q 'SPAN UNAVAILABLE' <<<"$OUT_NOFLOOR"; then
  pass
else
  fail "--list-span with an unknown floor: expected a SPAN UNAVAILABLE banner"
fi
assert_field "unknown floor" "$OUT_NOFLOOR" LISTED_COUNT 7 || true
assert_field "unknown floor" "$OUT_NOFLOOR" TRUNCATED false || true
assert_count_matches_rows "unknown floor" "$OUT_NOFLOOR" || true

echo "--- 8. an appVersion no chart pins is a stated finding, and exits 3 ---"
OUT_UNPINNED=$(run_discover "$FIXTURE" v9.1.5 || true)
if grep -q '^APP_VERSION_UNPINNED=v9.1.5' <<<"$OUT_UNPINNED"; then
  pass
else
  fail "appVersion v9.1.5 is pinned by no chart version, but no APP_VERSION_UNPINNED finding was emitted"
fi
# The neighbours must be chosen by APP version, not by position in a chart-sorted list.
# Chart 2.0.2 carries the BACKPORTED v8.9.0 and sits above 2.0.1 in chart order, so a
# chart-ordered scan reports it as "nearest below" — v8.9.0 is below v9.1.5, but v9.1.0
# (chart 2.0.1) is nearer.
if grep -q '^NEAREST_BELOW=chart 2.0.1 -> v9.1.0$' <<<"$OUT_UNPINNED"; then
  pass
else
  fail "unpinned appVersion: expected NEAREST_BELOW=chart 2.0.1 -> v9.1.0, got '$(printf '%s\n' "$OUT_UNPINNED" | grep '^NEAREST_BELOW=' || echo none)' — neighbours are being picked by chart order, not appVersion order"
fi
if grep -q '^NEAREST_ABOVE=chart 2.1.0 -> v9.2.0$' <<<"$OUT_UNPINNED"; then
  pass
else
  fail "unpinned appVersion: expected NEAREST_ABOVE=chart 2.1.0 -> v9.2.0, got '$(printf '%s\n' "$OUT_UNPINNED" | grep '^NEAREST_ABOVE=' || echo none)'"
fi
# A second probe, from just above the backport. Here the backport IS the correct nearest
# below (v8.9.0 is the greatest app under v8.9.5). The nearest above is v9.0.0, which two
# charts carry — and the tie must resolve to the LOWEST of them (1.9.2), the smallest
# upgrade that reaches v9.0.0, not the newest carrier.
OUT_UNPINNED2=$(run_discover "$FIXTURE" v8.9.5 || true)
if grep -q '^NEAREST_BELOW=chart 2.0.2 -> v8.9.0$' <<<"$OUT_UNPINNED2"; then
  pass
else
  fail "v8.9.5: expected NEAREST_BELOW=chart 2.0.2 -> v8.9.0, got '$(printf '%s\n' "$OUT_UNPINNED2" | grep '^NEAREST_BELOW=' || echo none)'"
fi
if grep -q '^NEAREST_ABOVE=chart 1.9.2 -> v9.0.0$' <<<"$OUT_UNPINNED2"; then
  pass
else
  fail "v8.9.5: expected NEAREST_ABOVE=chart 1.9.2 -> v9.0.0 (LOWEST carrier of the nearest app above — the smallest upgrade that reaches it), got '$(printf '%s\n' "$OUT_UNPINNED2" | grep '^NEAREST_ABOVE=' || echo none)'"
fi
# No CHART_VERSION key at all — an absent key is unambiguous where an empty one
# invites a consumer to use it unguarded.
if grep -q '^CHART_VERSION=' <<<"$OUT_UNPINNED"; then
  fail "unpinned appVersion: emitted a CHART_VERSION= key; it must be absent, not empty"
else
  pass
fi
run_discover_status "$FIXTURE" v9.1.5 && st=0 || st=$?
assert_exit "unpinned appVersion" 3 "$st" || true

echo "--- 9. an appVersion carried by several charts reports all of them ---"
OUT_MULTI=$(run_discover "$FIXTURE" v9.1.0 || true)
if grep -q '^CARRIER_COUNT=2' <<<"$OUT_MULTI"; then
  pass
else
  fail "appVersion v9.1.0 is carried by charts 2.0.0 and 2.0.1, but CARRIER_COUNT=2 was not reported"
fi
if grep -q '^ALL_CARRIERS=.*2\.0\.0' <<<"$OUT_MULTI"; then
  pass
else
  fail "appVersion v9.1.0: ALL_CARRIERS must name 2.0.0, not only the newest carrier"
fi
run_discover_status "$FIXTURE" v9.1.0 && st=0 || st=$?
assert_exit "resolved appVersion" 0 "$st" || true

echo "--- 10. git mode excludes EVERY prerelease, not a hand-picked list ---"
# The git listing path has its own filter (it works on tags, not on search JSON), so the
# helm-path assertions above do not cover it. A throwaway repo with tags is the only way to
# reach it. Skipped loudly if git is unavailable.
if ! command -v git >/dev/null 2>&1; then
  echo "SKIP: git not available — the git-mode prerelease filter was NOT checked."
else
  GITREPO="${FIXTURE_DIR}/repo"
  mkdir -p "$GITREPO"
  (
    cd "$GITREPO" || exit 1
    git init -q . 2>/dev/null || exit 1
    git config user.email t@t; git config user.name t
    git config commit.gpgsign false
    printf 'x\n' > f; git add f; git commit -qm init 2>/dev/null
    # Stable, plus one prerelease per identifier family. -dev/-preview/-SNAPSHOT/-next
    # are the ones a fixed -rc/-alpha/-beta list lets through. -preview.1 is the DOTTED
    # form: a filter keyed on the identifier word rather than on "anything after the
    # semver core" can match one form and miss the other.
    for t in widget-1.0.0 widget-1.1.0 widget-1.2.0-rc.1 widget-1.3.0-dev \
             widget-1.4.0-preview widget-1.5.0-SNAPSHOT widget-1.6.0-alpha.2 \
             widget-1.7.0-preview.1 widget-1.8.0-next widget-2.0.0+build9; do
      git tag "$t" 2>/dev/null
    done
  ) || true

  OUT_GIT=$(bash "$DISCOVER" --list-all --repo-path "$GITREPO" --tag-prefix 'widget-' 2>&1 || true)
  assert_trailer_complete "git --list-all" "$OUT_GIT" || true
  assert_count_matches_rows "git --list-all" "$OUT_GIT" || true
  # Only widget-1.0.0 and widget-1.1.0 are stable.
  assert_field "git --list-all" "$OUT_GIT" LISTED_COUNT 2 || true
  # No --chart-yaml-path, so appVersion is unrecoverable for every tag — `none`, which is
  # a stronger claim than `partial` and must never be softened into it.
  assert_field "git --list-all" "$OUT_GIT" APPVERSION_FIDELITY none || true
  for bad in 1.2.0-rc.1 1.3.0-dev 1.4.0-preview 1.5.0-SNAPSHOT 1.6.0-alpha.2 \
             1.7.0-preview.1 1.8.0-next 2.0.0+build9; do
    if grep -qF "widget-${bad}" <<<"$OUT_GIT"; then
      fail "git mode listed prerelease/build tag widget-${bad} while PRERELEASES_INCLUDED=false — the filter is matching a fixed list of identifiers instead of anything after MAJOR.MINOR.PATCH"
    else
      pass
    fi
  done
  # A chart whose NAME contains a prerelease word must not be excluded by it.
  (cd "$GITREPO" && git tag 'beta-tool-3.1.0' 2>/dev/null) || true
  OUT_GIT2=$(bash "$DISCOVER" --list-all --repo-path "$GITREPO" --tag-prefix 'beta-tool-' 2>&1 || true)
  if grep -qF 'beta-tool-3.1.0' <<<"$OUT_GIT2"; then
    pass
  else
    fail "git mode dropped stable tag beta-tool-3.1.0 — the filter is matching 'beta' anywhere in the tag instead of after the semver core"
  fi

  OUT_GIT3=$(bash "$DISCOVER" --list-all --include-prereleases --repo-path "$GITREPO" --tag-prefix 'widget-' 2>&1 || true)
  assert_field "git --include-prereleases" "$OUT_GIT3" PRERELEASES_INCLUDED true || true
  assert_field "git --include-prereleases" "$OUT_GIT3" LISTED_COUNT 10 || true
fi

echo "--- 11. a listed row with no appVersion downgrades fidelity to partial ---"
# A chart CAN publish without an appVersion. The row already rendered `app=unknown`, so
# the TABLE was honest — but the trailer said `full`, and the trailer is the half a
# consumer parses. Reading `full` it treats the app column as authoritative for every
# row, and the one thing it cannot see is where the hole is.
FIXTURE_GAP="${FIXTURE_DIR}/gap.json"
{
  printf '['
  emit_entry "${ALIAS}/${CHART}" "3.1.0" "v10.1.0"; printf ','
  emit_entry "${ALIAS}/${CHART}" "3.0.0" ""; printf ','
  emit_entry "${ALIAS}/${CHART}" "2.9.0" "v10.0.0"
  printf ']'
} > "$FIXTURE_GAP"

# A deployed Chart.yaml is what supplies `dav`, without which no row gets a badge and
# the badge assertions below would pass vacuously.
DEPLOYED="${FIXTURE_DIR}/deployed"
mkdir -p "$DEPLOYED"
printf 'apiVersion: v2\nname: %s\nversion: 2.9.0\nappVersion: v10.0.0\n' "$CHART" > "${DEPLOYED}/Chart.yaml"

OUT_GAP=$(run_discover "$FIXTURE_GAP" --list-all --env-chart "test=${DEPLOYED}" || true)
assert_trailer_complete "gap --list-all" "$OUT_GAP" || true
assert_count_matches_rows "gap --list-all" "$OUT_GAP" || true
assert_field "gap --list-all" "$OUT_GAP" APPVERSION_FIDELITY partial || true
# The CHART listing stays complete — the hole is in the app column, and a gap must never
# cost a row.
assert_field "gap --list-all" "$OUT_GAP" LISTED_COUNT 3 || true
if grep -q 'chart=3.0.0.*app=unknown' <<<"$OUT_GAP"; then
  pass
else
  fail "gap --list-all: the row with no app_version should render app=unknown"
fi
if grep -q 'APPVERSION_FIDELITY=partial' <<<"$OUT_GAP"; then
  if grep -q 'app=unknown' <<<"$OUT_GAP"; then
    pass
  else
    fail "gap --list-all: fidelity=partial but no row renders app=unknown"
  fi
else
  pass  # counted by the assert_field above; this arm only guards the pairing
fi
# The human-visible note, so the gap is not machine-readable-only.
if grep -q 'publishes no appVersion' <<<"$OUT_GAP"; then
  pass
else
  fail "gap --list-all: fidelity=partial printed no note — a reader of the table sees only 'unknown' with no statement that the listing knows it is incomplete"
fi
# fidelity is per-LISTING, the gap is per-ROW: one holed row must not blank the badge on
# the sound rows. This is the assertion that fails if the badge gate tests == "full".
if grep -q 'chart=3.1.0.*app upgrade' <<<"$OUT_GAP"; then
  pass
else
  fail "gap --list-all: chart 3.1.0 carries an appVersion and differs from the deployed one, so it must still be badged 'app upgrade' — a per-listing fidelity check is blanking per-row badges"
fi
# ...and the holed row itself must carry no badge, since there is nothing to compare.
GAP_ROW="$(grep 'chart=3.0.0' <<<"$OUT_GAP" || true)"
if grep -q 'app upgrade\|app unchanged' <<<"$GAP_ROW"; then
  fail "gap --list-all: the row with no app_version was badged — a badge on unknown data is exactly the confident wrong answer this contract exists to prevent"
else
  pass
fi
run_discover_status "$FIXTURE_GAP" --list-all --env-chart "test=${DEPLOYED}" && st=0 || st=$?
assert_exit "gap --list-all" 0 "$st" || true

echo "--- 12. v-prefixed versions sort by major too (v0.x never lands inside a v1.x span) ---"
FIXTURE_VPREFIX="${FIXTURE_DIR}/vprefix.json"
{
  printf '['
  emit_entry "${ALIAS}/${CHART}" "v1.16.2" "v1.16.2"; printf ','
  emit_entry "${ALIAS}/${CHART}" "v1.16.1" "v1.16.1"; printf ','
  emit_entry "${ALIAS}/${CHART}" "v0.16.1" "v0.16.1"; printf ','
  emit_entry "${ALIAS}/${CHART}" "v1.15.0" "v1.15.0"; printf ','
  emit_entry "${ALIAS}/${CHART}" "v0.15.0" "v0.15.0"; printf ','
  emit_entry "${ALIAS}/${CHART}" "v1.14.5" "v1.14.5"
  printf ']'
} > "$FIXTURE_VPREFIX"
OUT_VP=$(run_discover "$FIXTURE_VPREFIX" --list-span v1.14.5 || true)
assert_field "v-prefix --list-span" "$OUT_VP" LISTED_COUNT 3 || true
assert_count_matches_rows "v-prefix --list-span" "$OUT_VP" || true
if grep -q 'chart=v0\.' <<<"$OUT_VP"; then
  fail "v-prefix --list-span: a v0.x version appeared in a span above v1.14.5 — the sort ignored the major version"
else
  pass
fi

echo ""
if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: PASS — ${CHECKS} assertion(s)"
  exit 0
fi
echo "RESULT: FAIL — ${FAILURES} finding(s), ${CHECKS} assertion(s) passed"
exit 1
