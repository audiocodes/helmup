#!/usr/bin/env bash
#
# discover.sh — Resolve the upstream Helm chart tag for a given appVersion
#
# Generic version: works with any Helm chart. Supports helm-repo (preferred),
# OCI, and git-hosted charts. Chart-specific values (repo URL, chart path,
# tag prefix) are passed as CLI flags. The calling agent reads these from the
# profile config and supplies them here.
#
# Usage:
#   ./discover.sh <appVersion> [OPTIONS]
#   ./discover.sh vX.Y.Z --helm-repo https://<org>.github.io/<helm-repo> --chart-name <chart-name>
#   ./discover.sh vX.Y.Z --repo-path ./upgrade/<helm-repo> --chart-yaml-path charts/<chart-name>/Chart.yaml --tag-prefix "<chart-name>-"
#   ./discover.sh --list-span <deployedVersion> --helm-repo https://<org>.github.io/<helm-repo> --chart-name <chart-name>
#   ./discover.sh --list-span <deployedVersion> --repo-path ./upgrade/<helm-repo> --tag-prefix "<chart-name>-" --chart-yaml-path charts/<chart-name>/Chart.yaml
#   ./discover.sh --list-recent --repo-path ./upgrade/<helm-repo> --tag-prefix "<chart-name>-"   # CAPPED — not a version table
#   ./discover.sh --tag <chart-name>-X.Y.Z --repo-path ./upgrade/<helm-repo> --chart-yaml-path charts/<chart-name>/Chart.yaml
#
# Exit codes:
#   0 — Success
#   1 — Invalid arguments
#   2 — Repository not found or not a git repo, or helm search repo failed (listing, appVersion
#       lookup or successor search could not get an answer)
#   3 — appVersion could not be resolved to a chart version: no git commit found for it,
#       or (helm-repo mode, terminal) no published chart version pins it — see
#       APP_VERSION_UNPINNED. The latter is a stated finding, not a failure.
#   4 — No matching tag found for commit
#   5 — Could not read chart metadata at tag
#   6 — Chart deprecated, successor candidate(s) found
#   7 — Chart deprecated, no successor found (a successor search that FAILED exits 2 instead)
#
# Portability: must run on macOS /bin/bash 3.2 and BSD userland — no declare -A, no mapfile,
# no grep -P, no \s in sed. See CLAUDE.md "Shell Command Style".

set -euo pipefail

# --- Cleanup infrastructure ---
# Track temp files and helm repo aliases for cleanup on exit/signal.
_DISCOVER_CLEANUP_FILES=()
_DISCOVER_CLEANUP_REPOS=()

_discover_cleanup() {
  for f in "${_DISCOVER_CLEANUP_FILES[@]+"${_DISCOVER_CLEANUP_FILES[@]}"}"; do
    rm -f "$f" 2>/dev/null || true
  done
  for r in "${_DISCOVER_CLEANUP_REPOS[@]+"${_DISCOVER_CLEANUP_REPOS[@]}"}"; do
    helm repo remove "$r" >/dev/null 2>&1 || true
  done
}
trap _discover_cleanup EXIT INT TERM

# --- Defaults ---

REPO_URL=""
CHART_YAML_PATH=""
TAG_PREFIX=""
REPO_PATH=""
APPVERSION=""
TAG=""
CLONE_REPO=false
SHOW_CURRENT=false
LIST_RECENT=false
LIST_COUNT=10
LIST_SPAN=false
SPAN_FROM_ARG=""
LIST_ALL=false
INCLUDE_PRERELEASES=false
VERBOSE=false
HELM_REPO=""
HELM_REPO_NAME=""
CHART_NAME=""
CHECK_DEPRECATED=false

# Listing trailer state — set by the listing paths, printed by emit_listing_trailer.
# TRUNCATED is the ONLY signal that a listing is incomplete: without it a capped
# listing is indistinguishable from a genuinely short one, which is the defect the
# span modes exist to close.
_LIST_MODE=""
_SPAN_FROM="-"
_SPAN_TO="-"
_TRUNCATED=false
_APPVERSION_FIDELITY="full"
_FLOOR_SOURCE=""

# Environment chart directories: indexed array of "name=path" entries
# (bash 3.2 compatible — no associative arrays)
ENV_CHARTS=()

# --- Helper functions ---

log() {
  if [[ "$VERBOSE" == true ]]; then
    echo "[DEBUG] $*" >&2
  fi
}

error() {
  echo "Error: $*" >&2
}

usage() {
  cat <<EOF
Usage: $(basename "$0") [appVersion] [OPTIONS]

Resolve the upstream Helm chart tag for a given appVersion.

Arguments:
  appVersion              Target application version (e.g., v3.2.6 or 3.2.6).
                          Required unless --tag, --list-span, --list-all or
                          --list-recent is specified.

Options:
  --repo-url URL          Upstream git repository URL (for --clone-repo).
  --repo-path PATH        Path to the local git repository clone.
                          Default: ./upgrade/repo
  --chart-yaml-path PATH  Path to Chart.yaml inside the git repo
                          (e.g., charts/<chart-name>/Chart.yaml).
  --tag-prefix PREFIX     Only match tags starting with this prefix
                          (e.g., "<chart-name>-"). Default: match all tags.
  --tag TAG               Use a known tag directly (e.g., <chart-name>-X.Y.Z).
                          Mutually exclusive with appVersion.
  --helm-repo URL         Helm repository URL (e.g., https://<org>.github.io/<helm-repo>).
                          Preferred over git for discovery. Requires --chart-name.
  --helm-repo-name ALIAS  Helm repo alias for 'helm repo add'. Default: _helm-upgrade-<chart-name>.
  --chart-name NAME       Chart name in the helm repo (e.g., <chart-name>). Required for --helm-repo.
  --check-deprecated      Check if the latest chart version is deprecated. If so,
                          search for successor charts in the same repo and GitHub.
                          Exit code 6 = deprecated + successor found.
                          Exit code 7 = deprecated + no successor found.
  --force-refresh         Force helm repo index refresh (bypass the 10-min TTL cache).
  --clone-repo            Clone the upstream repository if not already present.
  --show-current          Read and display current deployed chart versions.
  --env-chart NAME=PATH   Environment chart directory (repeatable).
                          E.g., --env-chart test=./charts/<chart-name>-test
  --list-span [FROM]      Enumerate EVERY version in (FROM, latest] — never capped.
                          The only listing mode a version table may be built from.
                          FROM defaults to the deployed version resolved from
                          --env-chart (dependencies[<chart-name>].version for a
                          thin wrapper, else top-level version:).
  --list-all              Enumerate the full published history. No floor, no cap.
  --list-recent [N]       The N most recent matching versions. Default: 10.
                          CAPPED — answers "what shipped lately", never "what can I
                          upgrade to". Sets TRUNCATED=true when more versions exist.
  --include-prereleases   Include EVERY pre-release and build-metadata version, i.e.
                          anything carrying a suffix after MAJOR.MINOR.PATCH: -rc,
                          -beta, -alpha, -dev, -preview, -SNAPSHOT, +build7.
                          Default: stable only.
  -v, --verbose           Enable verbose/debug output.
  -h, --help              Show this help message.

Output (single-version resolution):
  TAG=<chart-name>-X.Y.Z
  CHART_VERSION=X.Y.Z
  APP_VERSION=v3.2.6
  COMMIT=89981a6a

Output (listing modes) — one line per version, descending semver, plus a trailer:
  LISTED_COUNT=<N>        Number of version lines printed
  SPAN_FROM=<v>|-         Exclusive floor ('-' for --list-all)
  SPAN_TO=<v>|-           Inclusive ceiling
  TRUNCATED=true|false    true when a cap hid versions inside the span
  PRERELEASES_INCLUDED=true|false
  APPVERSION_FIDELITY=full|partial|none
                          'full'    = every listed line carries an appVersion.
                          'partial' = at least one line does not (rendered
                                      app=unknown). The listing is still complete
                                      in CHART versions; it is the app column that
                                      has a hole, and the hole also suppresses that
                                      row's badge and the '<- app moved here' marker
                                      on both sides of it.
                          'none'    = git mode without --chart-yaml-path; appVersion
                                      cannot be recovered at all.
                          Neither 'partial' nor 'none' can answer an appVersion
                          question for the affected rows — report the gap, never an
                          absence.
EOF
}

normalize_version() {
  local version="$1"
  version="${version## }"
  version="${version%% }"
  if [[ "$version" != v* ]]; then
    version="v${version}"
  fi
  echo "$version"
}

read_chart_field() {
  local file="$1"
  local field="$2"
  if [[ -f "$file" ]]; then
    grep -m1 "^${field}:" "$file" 2>/dev/null | cut -d: -f2 | tr -d '\r' | xargs
  fi
}

# Read the version of a specific dependency out of a Chart.yaml's dependencies:
# block. For a THIN-WRAPPER chart this — not the wrapper's own top-level
# `version:` — is the deployed upstream version: the wrapper versions
# independently, so a span computed from the top-level field is silently wrong.
# awk is required because read_chart_field's `^field:` anchor only sees top-level
# keys. Same parser shape as helm-version-check/scripts/version-check.sh.
read_dependency_version() {
  local file="$1"
  local dep="$2"
  [[ -f "$file" ]] || return 0
  awk -v want="$dep" '
    /^dependencies:/ { in_deps=1; next }
    in_deps && /^[^ ]/ { in_deps=0 }
    in_deps && /- name:/ {
      if (name == want && ver != "") { print ver; found=1; exit }
      name=""; ver=""
      val=$0; sub(/.*- name:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val)
      gsub(/"/, "", val); gsub(/'"'"'/, "", val)
      name=val
    }
    in_deps && !/- name:/ && /version:/ {
      val=$0; sub(/.*version:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val)
      gsub(/"/, "", val); gsub(/'"'"'/, "", val)
      ver=val
    }
    END { if (!found && name == want && ver != "") print ver }
  ' "$file" 2>/dev/null || true
}

# Resolve the span floor (the deployed upstream version) from --env-chart.
# Prefers dependencies[<chart-name>].version (correct for a thin wrapper), falls
# back to the top-level version: (correct for a fat/vendored chart).
#
# Prints "<version>\t<source>" — the source travels WITH the value rather than in a
# global, because callers use command substitution and a global set in that subshell
# never reaches the parent. A wrong floor changes the entire span, so the reader
# must be able to see which field answered.
resolve_span_floor() {
  local chart_dir chart_file v
  [[ ${#ENV_CHARTS[@]} -eq 0 ]] && return 0
  for entry in "${ENV_CHARTS[@]}"; do
    chart_dir="${entry#*=}"
    chart_file="${chart_dir}/Chart.yaml"
    [[ -f "$chart_file" ]] || continue
    if [[ -n "$CHART_NAME" ]]; then
      v=$(read_dependency_version "$chart_file" "$CHART_NAME")
      if [[ -n "$v" ]]; then
        printf '%s\t%s\n' "$v" "dependencies[${CHART_NAME}].version in ${chart_file}"
        return 0
      fi
    fi
    v=$(read_chart_field "$chart_file" "version")
    if [[ -n "$v" ]]; then
      printf '%s\t%s\n' "$v" "top-level version: in ${chart_file}"
      return 0
    fi
  done
  return 0
}

# A pre-release carries a hyphen after the semver core (1.2.3-rc.1); build metadata
# carries a plus (1.2.3+build7). Both are excluded by default — neither is a distinct
# upgrade target, and helm-version-check's SKILL.md already documents both as excluded.
# Matches ANY prerelease identifier rather than a hand-picked -rc/-alpha/-beta list, so
# -dev, -preview and -SNAPSHOT cannot slip into a stable listing. Mirrors the platform's
# internal/discovery/resolver.go prerelease filter.
#
# Safe to test the whole string here, unlike the git path: this receives an isolated
# version, never a prefixed tag, so a hyphen in a CHART NAME cannot reach it.
_is_prerelease() {
  case "$1" in
    *-* | *+*) return 0 ;;
    *) return 1 ;;
  esac
}

# --- appVersion ordering ------------------------------------------------------
#
# THE definition of appVersion precedence for this script, hoisted out of the neighbour
# search so it reads as the rule it is rather than an inline detail.
#
# Full SemVer precedence, not a numeric-triple shortcut. The earlier version stripped the
# prerelease (`sub(/[-+].*$/, "", a)`), which made v3.4.7-rc.1 tie with v3.4.7 so it landed
# in NEITHER neighbour set — and "no nearest above" reads like the end of the index rather
# than like a bug. It also coerced a non-semver appVersion to 0, silently making
# `alpine-3.19` the lowest thing in the repo and handing out a wrong neighbour with
# confidence. av_ok() now separates "cannot be ordered" from "orders lowest".
#
# The platform has its own comparator (appVersionCompare, internal/api/appversion.go) that
# implements the same SemVer rules for the same reason. They are deliberately NOT gated
# against each other: a shared fixture was tried and removed as not worth its upkeep, so if
# you change the rules here, change them there too — nothing will fail if you forget.
# Locals are declared as extra function parameters — the portable awk idiom for scoping,
# since bare names inside a function body are global.
_AV_CMP_AWK='
  # Orderable only when, after one optional leading v, it starts with a numeric core.
  function av_ok(s) {
    sub(/^[vV]/, "", s)
    return (s ~ /^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$/)
  }
  # Build metadata is dropped: SemVer 10 excludes it from precedence, so two charts
  # differing only in +build carry ONE appVersion.
  function av_core(s,   i) {
    sub(/^[vV]/, "", s); sub(/\+.*$/, "", s)
    i = index(s, "-")
    if (i > 0) s = substr(s, 1, i - 1)
    return s
  }
  function av_pre(s,   i) {
    sub(/^[vV]/, "", s); sub(/\+.*$/, "", s)
    i = index(s, "-")
    if (i > 0) return substr(s, i + 1)
    return ""
  }
  # Dotted numeric, component-wise, missing components zero. Lexically "3.4.10" < "3.4.7",
  # which named the wrong neighbour on any chart reaching a double-digit patch.
  function av_ncmp(a, b,   na, nb, x, y, m, i, xi, yi) {
    na = split(a, x, "."); nb = split(b, y, ".")
    m = (na > nb ? na : nb)
    for (i = 1; i <= m; i++) {
      xi = (i <= na ? x[i] + 0 : 0); yi = (i <= nb ? y[i] + 0 : 0)
      if (xi > yi) return 1
      if (xi < yi) return -1
    }
    return 0
  }
  # SemVer 11.4: identifiers left to right; numeric compare numerically and rank BELOW
  # alphanumeric; on an otherwise equal prefix, more identifiers wins.
  function av_prcmp(a, b,   na, nb, p, q, m, i, ai, bi, an, bn) {
    na = split(a, p, "."); nb = split(b, q, ".")
    m = (na < nb ? na : nb)
    for (i = 1; i <= m; i++) {
      ai = p[i]; bi = q[i]
      an = (ai ~ /^[0-9]+$/); bn = (bi ~ /^[0-9]+$/)
      if (an && bn) {
        if (ai + 0 > bi + 0) return 1
        if (ai + 0 < bi + 0) return -1
      } else if (an && !bn) {
        return -1
      } else if (!an && bn) {
        return 1
      } else {
        if (ai > bi) return 1
        if (ai < bi) return -1
      }
    }
    if (na > nb) return 1
    if (na < nb) return -1
    return 0
  }
  function vcmp(a, b,   c, pa, pb) {
    c = av_ncmp(av_core(a), av_core(b))
    if (c != 0) return c
    pa = av_pre(a); pb = av_pre(b)
    if (pa == "" && pb == "") return 0
    if (pa == "") return 1
    if (pb == "") return -1
    return av_prcmp(pa, pb)
  }
  # Chart-version tie-break. Returns 0 when either side cannot be ordered, so the incumbent
  # is kept — matching the Go side, where an unorderable pair leaves the extremum alone.
  function chart_beats(cand, best, want_higher,   c) {
    if (!av_ok(cand) || !av_ok(best)) return 0
    c = vcmp(cand, best)
    return (want_higher ? (c > 0) : (c < 0))
  }
'


# Count non-empty lines. NOT `grep -c . f || echo 0`: on an empty file grep prints
# "0" AND exits 1, so the fallback fires too and the caller gets "0\n0".
_count_lines() {
  local n
  n=$(grep -c . "$1" 2>/dev/null) || n=0
  [[ -n "$n" ]] || n=0
  printf '%s' "$n"
}

# --- appVersion fidelity ------------------------------------------------------
#
# `full` used to be the value for every helm listing, because it was set once at the
# top and only ever lowered to `none` by git mode. But a chart CAN publish without an
# appVersion, and such a row renders `app=unknown` — so the table was honest while the
# trailer was not, and the trailer is the machine-readable half a consumer trusts.
#
# `partial` is not cosmetic. A blank appVersion silently disables two things:
#   - that row's `app upgrade`/`app unchanged` badge, and
#   - `<- app moved here`, which needs BOTH neighbours — so ONE hole hides the app
#     transition on BOTH sides of it.
# That is precisely the failure this listing contract exists to prevent: a version is
# present, its app metadata is not, and a consumer reading APPVERSION_FIDELITY=full
# concludes the app column is authoritative and reports a confident wrong answer.
#
# Fidelity only ever LOWERS. `none` means the column was never populated at all, which
# is a stronger statement than "some rows lack it", so a gap must not overwrite it.
_note_appversion_gap() {
  [[ "$_APPVERSION_FIDELITY" == "none" ]] && return 0
  _APPVERSION_FIDELITY="partial"
  return 0
}

# Scan a "<chartVersion>\t<appVersion>" file for rows with no appVersion.
# Used by the helm path, which has the whole listing on disk before it renders.
_scan_appversion_gaps() {
  local blanks
  blanks=$(awk -F'\t' '$2 == "" { c++ } END { print c + 0 }' "$1" 2>/dev/null) || blanks=0
  [[ -n "$blanks" ]] || blanks=0
  [[ "$blanks" -gt 0 ]] && _note_appversion_gap
  return 0
}

# Printed whenever fidelity is `partial`, so the gap is visible to a human reading the
# table and not only to something parsing the trailer.
_print_appversion_gap_note() {
  echo "    NOTE: at least one listed version publishes no appVersion (shown as"
  echo "    app=unknown). The CHART listing is still complete — the hole is in the app"
  echo "    column, and it also suppresses that row's app badge and the"
  echo "    '<- app moved here' marker on both sides of it. APPVERSION_FIDELITY=partial."
  echo ""
}

# Emit the machine-readable listing trailer. This is the load-bearing half of the
# listing contract — the only part a consumer can check mechanically.
emit_listing_trailer() {
  local listed="$1"
  echo ""
  echo "LISTED_COUNT=${listed}"
  echo "SPAN_FROM=${_SPAN_FROM}"
  echo "SPAN_TO=${_SPAN_TO}"
  echo "TRUNCATED=${_TRUNCATED}"
  echo "PRERELEASES_INCLUDED=${INCLUDE_PRERELEASES}"
  echo "APPVERSION_FIDELITY=${_APPVERSION_FIDELITY}"
}

# Normalize `helm search repo --versions -o json` into a TAB-separated
# "<chartVersion>\t<appVersion>" stream, newest-first.
#
# Two things happen here that the old inline parser did not do:
#   1. EXACT-NAME FILTER. `helm search repo` is a fuzzy keyword index, not an
#      exact lookup — and our own default alias is _helm-upgrade-<chart>, which
#      CONTAINS a user-added <chart> alias as a substring. Searching argo-cd/argo-cd
#      therefore also matched _helm-upgrade-argo-cd/argo-cd and returned every
#      version exactly twice. Filtering on each entry's own "name" field is the fix;
#      `helm search repo -r` cannot do it (anchors never match a keyword index).
#   2. Explicit sort. helm's own order is not a contract we should lean on.
#
# TEST SEAM: DISCOVER_FAKE_SEARCH_JSON names a file whose contents replace what
# `helm search repo` would have returned. It exists so the listing contract can be
# gated in CI: the only helm-bearing CI image has no python3, and helm has no
# file:// protocol handler, so a fixture-repo test cannot run there — while every
# invariant worth gating (LISTED_COUNT vs rows, TRUNCATED, dedupe, span cut,
# numeric ordering) is a property of THIS pipeline, not of helm. Inert unless set.
_helm_search_json() {
  if [[ -n "${DISCOVER_FAKE_SEARCH_JSON:-}" ]]; then
    if [[ ! -f "$DISCOVER_FAKE_SEARCH_JSON" ]]; then
      error "DISCOVER_FAKE_SEARCH_JSON does not exist: ${DISCOVER_FAKE_SEARCH_JSON}"
      exit 1
    fi
    cat "$DISCOVER_FAKE_SEARCH_JSON"
    return 0
  fi
  helm search repo "${HELM_REPO_NAME}/${CHART_NAME}" --versions ${_HELM_DEVEL_FLAG} -o json 2>/dev/null
}

# $1 = search JSON. $2/$3 optionally override the alias/chart to match, so the successor
# verifier can reuse this exact filter against its throwaway alias instead of trusting
# helm's own ordering (`data[0]`), which a sibling chart can occupy.
_helm_versions_stream() {
  local json="$1"
  local want="${2:-$HELM_REPO_NAME}/${3:-$CHART_NAME}"
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$json" | python3 -c '
import sys, json
want = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for e in data:
    if e.get("name") != want:
        continue
    cv = e.get("version", "")
    if not cv:
        continue
    print("%s\t%s" % (cv, e.get("app_version", "")))
' "$want" 2>/dev/null && return 0
  fi
  # Fallback: split into objects, keep only our exact alias/chart, extract fields.
  # NOTE: the object split breaks if a chart description contains a '}' — a
  # pre-existing limitation of this fallback, not introduced here.
  printf '%s' "$json" \
    | grep -oE '[{][^}]+[}]' \
    | grep -F "\"name\":\"${want}\"" \
    | while IFS= read -r entry; do
        cv=$(printf '%s' "$entry" | sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' || true)
        av=$(printf '%s' "$entry" | sed -nE 's/.*"app_version"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' || true)
        [[ -n "$cv" ]] && printf '%s\t%s\n' "$cv" "$av"
      done
}

# Drop pre-releases unless asked for, then sort descending by SemVer precedence.
# `sort -V` is GNU-only and forbidden here. awk builds a key that sorts correctly as plain bytes:
# zero-padded X.Y.Z, then 1 for a release or 0 for a prerelease (1.2.3 > 1.2.3-rc.1), then each
# prerelease identifier behind a "!", numeric ones as "0"+zero-padded (rc.10 > rc.9) and others
# as "1"+text, so numeric < alphanumeric and a shorter identifier list sorts first.
_filter_and_sort_versions() {
  local line cv
  while IFS= read -r line; do
    cv="${line%%$'\t'*}"
    if [[ "$INCLUDE_PRERELEASES" != true ]] && _is_prerelease "$cv"; then
      continue
    fi
    printf '%s\n' "$line"
  # Key without a leading v: "v1" is not numeric, so every major would compare equal.
  done | awk -F'\t' '
      function pad(n) { return sprintf("%010d", n + 0) }
      {
        k = $1; sub(/^[vV]/, "", k); sub(/[+].*$/, "", k)    # build metadata never orders
        pre = ""; i = index(k, "-")
        if (i) { pre = substr(k, i + 1); k = substr(k, 1, i - 1) }
        split(k, n, ".")
        key = pad(n[1]) "." pad(n[2]) "." pad(n[3]) (pre == "" ? "1" : "0")
        m = (pre == "" ? 0 : split(pre, id, "."))
        for (j = 1; j <= m; j++) key = key "!" (id[j] ~ /^[0-9]+$/ ? "0" pad(id[j]) : "1" id[j])
        print key "\t" $0
      }' \
       | LC_ALL=C sort -r -t "$(printf '\t')" -k1,1 | cut -f2-
}

# Render a version listing and its trailer.
#   $1 = file of "<chartVersion>\t<appVersion>" lines, descending
#   $2 = deployed appVersion ("" when unknown)
# Per row: compare against the DEPLOYED app version (the platform's rule in
# internal/api/handlers.go — NOT against the row above) and use the platform's own
# two words so a reader who has seen the UI recognises this table. Separately mark
# the row where the app version moved relative to the next OLDER row, which is the
# fact that answers "which chart version moved the app" and is not derivable from
# the per-row badge.
_render_version_rows() {
  local file="$1" deployed_av="$2"
  awk -F'\t' -v chart="$CHART_NAME" -v dav="$deployed_av" -v fidelity="$_APPVERSION_FIDELITY" '
    { cv[NR]=$1; av[NR]=$2; n=NR }
    END {
      for (i = 1; i <= n; i++) {
        shown_av = (av[i] != "" ? av[i] : "unknown")
        badge = ""
        # `!= "none"` deliberately, NOT `== "full"`: fidelity is per-LISTING while the
        # gap is per-ROW, and `av[i] != ""` already handles the row. Testing for "full"
        # would let one holed row blank the badge on every sound row in the table.
        if (fidelity != "none" && av[i] != "" && dav != "") {
          badge = (av[i] != dav ? "app upgrade" : "app unchanged")
        }
        moved = ""
        if (i < n && av[i] != "" && av[i+1] != "" && av[i] != av[i+1]) {
          moved = "  <- app moved here (from " av[i+1] ")"
        }
        tag = chart "-" cv[i]
        line = sprintf("  %-28s  chart=%-10s  app=%-12s  %s%s", tag, cv[i], shown_av, badge, moved)
        sub(/[ \t]+$/, "", line)
        print line
      }
    }
  ' "$file"
}

# Source the shared helm-repo helper only if it exists and isn't a symlink.
# Existence + non-symlink is the full check: a checksum would live in this same
# repo, so anyone who could tamper with the helper could tamper with the hash too.
_source_helm_repo_helper() {
  local helper
  helper="$(dirname "$0")/../../shared/helm-repo.sh"
  if [[ ! -f "$helper" ]] || [[ -L "$helper" ]]; then
    error "shared helper missing or replaced by a symlink: ${helper}"
    return 1
  fi
  source "$helper"
}

clone_repo() {
  if [[ -z "$REPO_URL" ]]; then
    error "--repo-url is required when using --clone-repo"
    exit 1
  fi

  if [[ -d "${REPO_PATH}" ]] && git -C "${REPO_PATH}" rev-parse --git-dir >/dev/null 2>&1; then
    log "Repository already exists at ${REPO_PATH}, skipping clone"
    echo "Repository already exists at ${REPO_PATH}, skipping clone."
    return 0
  fi

  echo "Cloning ${REPO_URL} into ${REPO_PATH}..."
  if ! git clone "${REPO_URL}" "${REPO_PATH}"; then
    error "Failed to clone repository"
    return 1
  fi
  echo "Clone complete."
}

verify_repo() {
  if [[ ! -d "${REPO_PATH}" ]]; then
    error "Repository path does not exist: ${REPO_PATH}"
    if [[ -n "$REPO_URL" ]]; then
      echo "Hint: Use --clone-repo to clone it automatically, or:" >&2
      echo "  git clone ${REPO_URL} ${REPO_PATH}" >&2
    else
      echo "Hint: Use --clone-repo with --repo-url to clone it automatically." >&2
    fi
    exit 2
  fi

  if ! git -C "${REPO_PATH}" rev-parse --git-dir >/dev/null 2>&1; then
    error "Not a git repository: ${REPO_PATH}"
    exit 2
  fi
}

# appversion_at REF — the root appVersion scalar of CHART_YAML_PATH at REF: quotes and a trailing
# comment stripped. Empty when the file or the field is missing.
appversion_at() {
  git -C "${REPO_PATH}" show "${1}:${CHART_YAML_PATH}" 2>/dev/null \
    | sed -n -e '/^appVersion:/{' -e 's/^appVersion:[[:space:]]*//' -e 's/[[:space:]]#.*$//' \
        -e 's/[[:space:]]*$//' -e "s/^[\"']//" -e "s/[\"']\$//" -e 'p' -e 'q' -e '}'
}

# same_appversion A B — equal once a leading "v" is ignored on both sides: a chart may write
# appVersion 1.0.0 or v1.0.0, and a request may use either spelling.
same_appversion() {
  [[ -n "$1" && "${1#v}" == "${2#v}" ]]
}

verify_commit_has_appversion() {
  local commit_hash="$1"
  local appversion="$2"
  local content

  if [[ -z "$CHART_YAML_PATH" ]]; then
    error "--chart-yaml-path is required for appVersion resolution"
    exit 1
  fi

  if ! content=$(git -C "${REPO_PATH}" show "${commit_hash}:${CHART_YAML_PATH}" 2>/dev/null); then
    return 1
  fi

  # The parsed scalar, not a substring: "appVersion: v1.0.0" must not match a 1.0.0-rc1 or 11.0.0.
  [[ -n "$content" ]] || return 1
  same_appversion "$(appversion_at "$commit_hash")" "$appversion"
}

find_commit_with_appversion() {
  local appversion="$1"
  log "Searching for commits with appVersion: ${appversion}"

  local output
  # Grep the bare form: it matches commit messages that spell the version with or without "v".
  output=$(git -C "${REPO_PATH}" log --all --oneline --grep="${appversion#v}" -- "${CHART_YAML_PATH}" 2>/dev/null) || true

  if [[ -z "$output" ]]; then
    log "No commits found for appVersion ${appversion}"
    return 1
  fi

  while IFS= read -r line; do
    local commit_hash
    commit_hash=$(echo "$line" | awk '{print $1}')
    log "Checking commit: ${commit_hash} — ${line}"

    if verify_commit_has_appversion "$commit_hash" "$appversion"; then
      echo "$commit_hash"
      return 0
    fi
  done <<< "$output"

  return 1
}

# find_matching_tag COMMIT [APPVERSION]
#   Every later release tag also "contains" COMMIT, so with APPVERSION a tag counts only when its
#   own Chart.yaml still declares that appVersion; of those, the oldest wins.
find_matching_tag() {
  local commit_hash="$1" want="${2:-}"
  log "Finding ${TAG_PREFIX}* tag for commit ${commit_hash}"

  local output
  output=$(git -C "${REPO_PATH}" tag --contains "$commit_hash" --sort=creatordate 2>/dev/null) || true

  if [[ -z "$output" ]]; then
    log "No tags found for commit ${commit_hash}"
    return 1
  fi

  while IFS= read -r line; do
    line="${line## }"
    line="${line%% }"
    [[ -n "$line" ]] || continue
    if [[ -n "$want" && -n "$CHART_YAML_PATH" ]] && ! same_appversion "$(appversion_at "$line")" "$want"; then
      log "Skipping tag ${line}: its Chart.yaml does not declare appVersion ${want}"
      continue
    fi
    if [[ -n "$TAG_PREFIX" ]]; then
      # Match tags with the specified prefix
      if [[ "$line" == ${TAG_PREFIX}* ]]; then
        log "Found tag: ${line}"
        echo "$line"
        return 0
      fi
    else
      # No prefix filter — return the first tag
      log "Found tag: ${line}"
      echo "$line"
      return 0
    fi
  done <<< "$output"

  log "No matching tag found for commit ${commit_hash}"
  return 1
}

get_chart_info_at_tag() {
  local tag="$1"
  log "Reading Chart.yaml at tag ${tag}"

  if [[ -z "$CHART_YAML_PATH" ]]; then
    error "--chart-yaml-path is required to read chart metadata"
    return 1
  fi

  local content
  if ! content=$(git -C "${REPO_PATH}" show "${tag}:${CHART_YAML_PATH}" 2>/dev/null); then
    error "Could not read ${CHART_YAML_PATH} at tag ${tag}"
    return 1
  fi

  local chart_version app_version
  chart_version=$(echo "$content" | grep -m1 '^version:' | cut -d: -f2 | xargs)
  app_version=$(echo "$content" | grep -m1 '^appVersion:' | cut -d: -f2 | xargs)

  echo "${chart_version}"
  echo "${app_version}"
}

# Git-mode listing. Same three modes and the same trailer as helm mode.
#
# Two honest limits, printed rather than papered over:
#   - Without --chart-yaml-path there is NO appVersion available at all
#     (APPVERSION_FIDELITY=none). A blank app column would read as "no app change";
#     saying so instead is the difference between a gap and a wrong answer.
#   - Recovering appVersion costs one `git show` per listed tag, so the cost scales
#     with the listing. The count is named in the heading before it is paid.
list_git_versions() {
  local tag_glob="${TAG_PREFIX}*"
  local all_tags span_tags tag info cv av total listed

  if [[ -z "$CHART_YAML_PATH" ]]; then
    _APPVERSION_FIDELITY="none"
  fi

  all_tags=$(mktemp) || { error "mktemp failed"; exit 1; }
  _DISCOVER_CLEANUP_FILES+=("$all_tags")
  span_tags=$(mktemp) || { error "mktemp failed"; exit 1; }
  _DISCOVER_CLEANUP_FILES+=("$span_tags")

  # git's own --sort=-version:refname is a real version sort (and is NOT `sort -V`,
  # which is GNU-only and forbidden here).
  git -C "${REPO_PATH}" tag -l "${tag_glob}" --sort=-version:refname > "$all_tags" 2>/dev/null || true

  # Exclude EVERY SemVer prerelease and build-metadata tag, not a hand-picked few. The
  # earlier `-\(rc\|alpha\|beta\)` list was wrong in both directions: it let -dev, -preview,
  # -next and -SNAPSHOT into the stable listing (and therefore into span rows and counts),
  # and it excluded a chart whose own NAME contained one of those words.
  #
  # Anchoring on the semver core is what makes this prefix-independent: a prerelease is a
  # tag where something follows MAJOR.MINOR.PATCH, so `argo-cd-9.5.11` is stable while
  # `argo-cd-9.5.11-dev` is not — no need to know where TAG_PREFIX ends. Runs BEFORE the
  # count below, so a prerelease can never inflate LISTED_COUNT or the span.
  if [[ "$INCLUDE_PRERELEASES" != true ]]; then
    grep -vE '[0-9]+\.[0-9]+\.[0-9]+[-+]' "$all_tags" > "${all_tags}.f" 2>/dev/null || true
    mv "${all_tags}.f" "$all_tags" 2>/dev/null || true
  fi

  total=$(_count_lines "$all_tags")
  if [[ "$total" -eq 0 ]]; then
    echo "=== No ${tag_glob} tags found ==="
    echo ""
    emit_listing_trailer 0
    return 0
  fi

  # The prefix is stripped as DATA: interpolated into a sed program, a crafted --tag-prefix
  # could carry its own sed commands (GNU sed runs `e`).
  _SPAN_TO=$(head -n 1 "$all_tags")
  _SPAN_TO="${_SPAN_TO#"$TAG_PREFIX"}"

  case "$_LIST_MODE" in
    span)
      local floor="" floor_pair floor_tag
      if [[ -n "$SPAN_FROM_ARG" ]]; then
        floor="$SPAN_FROM_ARG"
        _FLOOR_SOURCE="--list-span argument"
      else
        floor_pair=$(resolve_span_floor)
        if [[ -n "$floor_pair" ]]; then
          floor="${floor_pair%%$'\t'*}"
          _FLOOR_SOURCE="${floor_pair#*$'\t'}"
        fi
      fi
      floor_tag="${TAG_PREFIX}${floor}"
      if [[ -z "$floor" ]]; then
        echo "=== SPAN UNAVAILABLE: no floor supplied — cannot locate deployed version ==="
        echo "    Pass --list-span <version>, or --env-chart NAME=PATH so it can be read from Chart.yaml."
        echo "    Listing ALL ${total} tags instead. No version is omitted."
        echo ""
        cp "$all_tags" "$span_tags"
        _SPAN_FROM="-"
      elif ! grep -qx "$floor_tag" "$all_tags"; then
        echo "=== SPAN UNAVAILABLE: deployed version ${floor} (tag ${floor_tag}) is not among the tags ==="
        echo "    Source: ${_FLOOR_SOURCE:-unknown}"
        echo "    Listing ALL ${total} tags instead. No version is omitted."
        echo ""
        cp "$all_tags" "$span_tags"
        _SPAN_FROM="-"
      else
        awk -v floor="$floor_tag" '$0 == floor { exit } { print }' "$all_tags" > "$span_tags"
        _SPAN_FROM="$floor"
        echo "=== Upgrade span: ${floor} -> ${_SPAN_TO} — $(_count_lines "$span_tags") versions, COMPLETE (none omitted) ==="
        echo "    Floor source: ${_FLOOR_SOURCE:-unknown}"
        echo ""
      fi
      ;;
    all)
      cp "$all_tags" "$span_tags"
      _SPAN_FROM="-"
      echo "=== Full tag history — ${total} versions, COMPLETE (none omitted) ==="
      echo ""
      ;;
    *)
      head -n "$LIST_COUNT" "$all_tags" > "$span_tags"
      _SPAN_FROM="-"
      if [[ "$total" -gt "$LIST_COUNT" ]]; then
        _TRUNCATED=true
        echo "=== ${LIST_COUNT} Most Recent ${tag_glob} Tags — TRUNCATED: ${LIST_COUNT} of ${total} shown ==="
        echo "    Not a version table. Use --list-span <deployedVersion> for a complete listing."
      else
        echo "=== ${total} Most Recent ${tag_glob} Tags ==="
      fi
      echo ""
      ;;
  esac

  if [[ "$_APPVERSION_FIDELITY" == "none" ]]; then
    echo "    NOTE: no --chart-yaml-path given, so appVersion cannot be recovered for any"
    echo "    tag. This listing CANNOT answer an appVersion question — it is not that the"
    echo "    versions have no appVersion, it is that this invocation cannot see it."
    echo ""
  fi

  # Redirect, never a pipe: the body must run in THIS shell or _note_appversion_gap
  # would set the fidelity inside a subshell and the trailer would keep saying `full`.
  while IFS= read -r tag; do
    [[ -n "$tag" ]] || continue
    if [[ -n "$CHART_YAML_PATH" ]]; then
      if info=$(get_chart_info_at_tag "$tag" 2>/dev/null); then
        cv=$(echo "$info" | sed -n '1p')
        av=$(echo "$info" | sed -n '2p')
        [[ -n "$av" ]] || _note_appversion_gap
        printf "  %-28s  chart=%-10s  app=%s\n" "$tag" "$cv" "${av:-unknown}"
      else
        # Unreadable metadata is a gap too — the tag is listed, its appVersion is not
        # known, and that is the same thing a blank appVersion means to a consumer.
        _note_appversion_gap
        printf "  %-28s  (could not read metadata)\n" "$tag"
      fi
    else
      printf "  %-28s  chart=%-10s  app=unknown\n" "$tag" "${tag#"$TAG_PREFIX"}"
    fi
  done < "$span_tags"

  # After the rows here, not before: the gap is only discovered by reading each tag,
  # and pre-scanning would pay the per-tag `git show` cost twice.
  if [[ "$_APPVERSION_FIDELITY" == "partial" ]]; then
    echo ""
    _print_appversion_gap_note
  fi

  listed=$(_count_lines "$span_tags")
  emit_listing_trailer "$listed"
}

show_current_versions() {
  echo "=== Current Deployed Versions ==="
  echo ""

  if [[ ${#ENV_CHARTS[@]} -eq 0 ]]; then
    echo "  (no environment chart directories specified via --env-chart)"
    echo ""
    return
  fi

  for entry in "${ENV_CHARTS[@]}"; do
    env_name="${entry%%=*}"
    local chart_dir="${entry#*=}"

    if [[ ! -f "${chart_dir}/Chart.yaml" ]]; then
      echo "  ${env_name}: (Chart.yaml not found at ${chart_dir})"
      continue
    fi

    local cv av
    cv=$(read_chart_field "${chart_dir}/Chart.yaml" "version")
    av=$(read_chart_field "${chart_dir}/Chart.yaml" "appVersion")
    printf "  %-6s  chart=%-10s  app=%s\n" "${env_name}:" "${cv}" "${av}"
  done
  echo ""
}

# ============================================================================
# DEPRECATION & SUCCESSOR DISCOVERY FUNCTIONS
# ============================================================================

# check_chart_deprecated REPO_ALIAS CHART_NAME
#   Checks if the latest version of a chart is deprecated.
#   Sets global: _DEPRECATED (true/false), _DEPRECATED_SOURCES (comma-separated URLs)
#   Returns 0 if deprecated, 1 if not.
_DEPRECATED=false
_DEPRECATED_SOURCES=""

check_chart_deprecated() {
  local repo_alias="$1" chart_name="$2"
  log "Checking if latest ${repo_alias}/${chart_name} is deprecated..."

  local meta
  meta=$(helm show chart "${repo_alias}/${chart_name}" 2>/dev/null) || return 1

  if ! grep -q '^deprecated:[[:space:]]*true' <<<"$meta"; then
    log "Chart is NOT deprecated"
    _DEPRECATED=false
    return 1
  fi

  _DEPRECATED=true
  log "Chart IS deprecated"

  # Extract sources URLs
  local in_sources=false
  _DEPRECATED_SOURCES=""
  while IFS= read -r line; do
    if [[ "$line" =~ ^sources: ]]; then
      in_sources=true
      continue
    fi
    if [[ "$in_sources" == true ]]; then
      if [[ "$line" =~ ^[[:space:]]*-[[:space:]]+(.*) ]]; then
        local url="${BASH_REMATCH[1]}"
        url="${url%\"}"
        url="${url#\"}"
        [[ -n "$_DEPRECATED_SOURCES" ]] && _DEPRECATED_SOURCES="${_DEPRECATED_SOURCES},"
        _DEPRECATED_SOURCES="${_DEPRECATED_SOURCES}${url}"
      else
        in_sources=false
      fi
    fi
  done <<< "$meta"

  log "Sources: ${_DEPRECATED_SOURCES}"
  return 0
}

# search_same_repo REPO_ALIAS CHART_NAME
#   Searches the same helm repo for non-deprecated charts related to CHART_NAME.
#   Prints JSON array of candidates to stdout.
search_same_repo() {
  local repo_alias="$1" chart_name="$2"
  log "Searching ${repo_alias}/ for successor charts related to '${chart_name}'..."

  # Returns 2 when the search itself failed: "no successor" must mean the repo answered.
  local all_charts
  all_charts=$(helm search repo "${repo_alias}/" -o json 2>/dev/null) || return 2

  if [[ -z "$all_charts" || "$all_charts" == "[]" ]]; then
    echo "[]"
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    echo "$all_charts" | python3 -c '
import sys, json

data = json.load(sys.stdin)
chart_name = sys.argv[1]
repo_alias = sys.argv[2]
prefix = f"{repo_alias}/"

candidates = []
for e in data:
    full_name = e.get("name", "")
    # This function searches THE SAME repo, so an entry from any other alias is out of
    # scope — and `helm search repo <alias>/` is a fuzzy keyword match, so foreign aliases
    # do come back. Without this, such an entry kept its full "other-alias/chart" string as
    # its name (the old removeprefix fallback), still passed the chart-name test below, and
    # was emitted as a candidate whose name was alias-qualified and unusable.
    if not full_name.startswith(prefix):
        continue
    short_name = full_name[len(prefix):]
    # Skip the deprecated chart itself
    if short_name == chart_name:
        continue
    # Match charts whose name contains the chart name (e.g., <chart-name>-operator contains <chart-name>)
    if chart_name not in short_name:
        continue
    # Skip charts that are themselves deprecated
    desc = e.get("description", "")
    if "DEPRECATED" in desc.upper() and desc.upper().startswith("DEPRECATED"):
        continue
    candidates.append({
        "name": short_name,
        "chartVersion": e.get("version", ""),
        "appVersion": e.get("app_version", ""),
        "description": desc[:120]
    })

json.dump(candidates, sys.stdout, indent=2)
' "$chart_name" "$repo_alias" 2>/dev/null || echo "[]"
  else
    # Fallback without python3: names only, but the SAME JSON shape as the python path, so the
    # caller counts and prints it without python. Same alias scoping: only entries under this
    # alias, and never the deprecated chart itself. Chart names are [a-z0-9-], safe in JSON.
    # Alias and chart reach awk through ENVIRON, as data: never spliced into a sed or awk program.
    { printf '%s' "$all_charts" | grep -oE '[{][^}]+[}]' || true; } \
      | SSR_PREFIX="${repo_alias}/" SSR_CHART="$chart_name" awk '
          {
            if (!match($0, /"name"[[:space:]]*:[[:space:]]*"[^"]+"/)) next
            nm = substr($0, RSTART, RLENGTH); sub(/^"name"[[:space:]]*:[[:space:]]*"/, "", nm); sub(/"$/, "", nm)
            p = ENVIRON["SSR_PREFIX"]; c = ENVIRON["SSR_CHART"]
            if (substr(nm, 1, length(p)) != p) next
            nm = substr(nm, length(p) + 1)
            if (nm == c || index(nm, c) == 0) next
            # As in the python path: a description starting with DEPRECATED is no successor.
            if (match($0, /"description"[[:space:]]*:[[:space:]]*"/) && toupper(substr($0, RSTART + RLENGTH, 10)) == "DEPRECATED") next
            printf "%s{\"name\": \"%s\", \"chartVersion\": \"\", \"appVersion\": \"\", \"description\": \"\"}", (n++ ? ", " : "["), nm
          }
          END { print (n ? "]" : "[]") }'
  fi
}

# _fetch_github_readme OWNER REPO [PATH]
#   Fetches a README from GitHub API. If PATH is given, fetches that specific file.
#   Prints decoded content to stdout. Returns 1 on failure.
_fetch_github_readme() {
  local owner="$1" repo="$2" path="${3:-}"

  local api_url
  if [[ -n "$path" ]]; then
    api_url="https://api.github.com/repos/${owner}/${repo}/contents/${path}"
  else
    api_url="https://api.github.com/repos/${owner}/${repo}/readme"
  fi

  log "Fetching README from ${api_url}..."

  local response
  response=$(curl -sL -H "Accept: application/vnd.github.v3+json" \
    --max-time 10 "$api_url" 2>/dev/null) || return 1

  if command -v python3 >/dev/null 2>&1; then
    echo "$response" | python3 -c '
import sys, json, base64
try:
    data = json.load(sys.stdin)
    print(base64.b64decode(data["content"]).decode("utf-8", errors="replace"))
except Exception:
    sys.exit(1)
' 2>/dev/null || return 1
  else
    echo "$response" | sed -nE 's/.*"content"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
      | tr -d '\n' | base64 -d 2>/dev/null || return 1
  fi
}

# _analyze_readme_content CONTENT OWNER REPO
#   Searches README content for deprecation/migration patterns.
#   Prints matched snippets and extracted URLs. Sets found_hints=true if found.
#   Sets _SUCCESSOR_HELM_REPO_URLS (newline-separated) and _SUCCESSOR_GITHUB_REPOS
#   as globals for structured consumption by discover_successor().
_SUCCESSOR_HELM_REPO_URLS=""
_SUCCESSOR_GITHUB_REPOS=""

_analyze_readme_content() {
  local content="$1" owner="$2" repo="$3"

  local patterns="deprecated|successor|replacement|migrate[d]? to|moved to|use .* instead|new chart|replaced by"
  local matches
  matches=$(echo "$content" | grep -inE "$patterns" 2>/dev/null) || true

  if [[ -z "$matches" ]]; then
    return 1
  fi

  found_hints=true
  echo "=== GitHub README hints (${owner}/${repo}) ==="
  echo ""
  echo "$content" | grep -inEB2 -A2 "$patterns" 2>/dev/null | head -30
  echo ""

  # Extract helm repo URLs (standard github.io pattern)
  local helm_urls
  helm_urls=$(echo "$content" | grep -oE 'https://[a-zA-Z0-9._-]+\.github\.io/[a-zA-Z0-9._-]+' 2>/dev/null | sort -u) || true
  if [[ -n "$helm_urls" ]]; then
    echo "Detected helm repo URLs in README:"
    echo "$helm_urls" | while IFS= read -r url; do
      echo "  ${url}"
    done
    echo ""
    # Store for structured consumption — exclude the current deprecated repo URL
    while IFS= read -r url; do
      [[ -z "$url" ]] && continue
      if [[ -z "$_SUCCESSOR_HELM_REPO_URLS" ]]; then
        _SUCCESSOR_HELM_REPO_URLS="$url"
      else
        _SUCCESSOR_HELM_REPO_URLS="${_SUCCESSOR_HELM_REPO_URLS}"$'\n'"${url}"
      fi
    done <<< "$helm_urls"
  fi

  # Extract GitHub org/repo references near migration context
  local repo_refs
  repo_refs=$(echo "$matches" | grep -oE 'https://github\.com/[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+' 2>/dev/null | sort -u) || true
  # Also capture markdown-style refs like "[org/repo]" near migration keywords
  local md_refs
  md_refs=$(echo "$matches" | grep -oE '\[[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+]' 2>/dev/null \
    | tr -d '[]' | sort -u) || true

  # Combine and deduplicate
  local all_refs=""
  if [[ -n "$repo_refs" ]]; then
    all_refs=$(echo "$repo_refs" | sed 's|https://github.com/||')
  fi
  if [[ -n "$md_refs" ]]; then
    all_refs=$(printf "%s\n%s" "$all_refs" "$md_refs" | sort -u | sed '/^$/d')
  fi

  if [[ -n "$all_refs" ]]; then
    echo "Referenced GitHub repositories:"
    while IFS= read -r ref; do
      [[ -z "$ref" ]] && continue
      echo "  https://github.com/${ref}"
      # Derive potential helm repo URL from GitHub org
      local org repo_name
      org=$(echo "$ref" | cut -d/ -f1)
      repo_name=$(echo "$ref" | cut -d/ -f2)
      if [[ "$repo_name" == *helm* || "$repo_name" == *chart* ]]; then
        local derived_url="https://${org}.github.io/${repo_name}"
        echo "  -> potential helm repo: ${derived_url}"
        # Store derived helm repo URL for cross-repo verification
        if [[ -z "$_SUCCESSOR_HELM_REPO_URLS" ]]; then
          _SUCCESSOR_HELM_REPO_URLS="$derived_url"
        else
          _SUCCESSOR_HELM_REPO_URLS="${_SUCCESSOR_HELM_REPO_URLS}"$'\n'"${derived_url}"
        fi
      fi
    done <<< "$all_refs"
    echo ""
    # Store for structured consumption
    while IFS= read -r ref; do
      [[ -z "$ref" ]] && continue
      if [[ -z "$_SUCCESSOR_GITHUB_REPOS" ]]; then
        _SUCCESSOR_GITHUB_REPOS="$ref"
      else
        _SUCCESSOR_GITHUB_REPOS="${_SUCCESSOR_GITHUB_REPOS}"$'\n'"${ref}"
      fi
    done <<< "$all_refs"
  fi

  # Extract chart name hints
  local chart_hints
  chart_hints=$(echo "$matches" | grep -oE '(chart|use|to|install)[[:space:]]+[`"]?[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+[`"]?' 2>/dev/null | sort -u) || true
  if [[ -n "$chart_hints" ]]; then
    echo "Potential successor chart references:"
    echo "$chart_hints" | while IFS= read -r hint; do
      echo "  ${hint}"
    done
    echo ""
  fi

  return 0
}

# search_github_readme SOURCES_CSV CHART_NAME
#   Queries GitHub README from sources URLs for deprecation/migration notices.
#   Checks both the repo root README and chart-specific README at charts/<chartName>/README.md.
#   Prints matched snippets to stdout. Returns 0 if hints found, 1 if not.
search_github_readme() {
  local sources_csv="$1" chart_name="$2"

  if ! command -v curl >/dev/null 2>&1; then
    log "curl not available, skipping GitHub README search"
    return 1
  fi

  local IFS=','
  local found_hints=false
  for source_url in $sources_csv; do
    # Only handle GitHub URLs
    if [[ "$source_url" =~ github\.com/([^/]+)/([^/]+) ]]; then
      local owner="${BASH_REMATCH[1]}"
      local repo="${BASH_REMATCH[2]}"
      repo="${repo%.git}"

      local content

      # 1) Try chart-specific README first (most likely to have migration info)
      content=$(_fetch_github_readme "$owner" "$repo" "charts/${chart_name}/README.md" 2>/dev/null) || true
      if [[ -n "$content" ]]; then
        _analyze_readme_content "$content" "$owner" "$repo" || true
      fi

      # 2) Also check repo root README
      content=$(_fetch_github_readme "$owner" "$repo" 2>/dev/null) || true
      if [[ -n "$content" ]]; then
        _analyze_readme_content "$content" "$owner" "$repo" || true
      fi
    fi
  done

  if [[ "$found_hints" == true ]]; then
    return 0
  fi
  return 1
}

# discover_successor REPO_ALIAS CHART_NAME SOURCES_CSV
#   Orchestrates successor discovery: same-repo search + GitHub README.
#   Prints a structured report to stdout.
#   Returns 0 if successor candidates found, 1 if none found.
discover_successor() {
  local repo_alias="$1" chart_name="$2" sources_csv="$3"

  echo ""
  echo "=== Deprecation Notice ==="
  echo "Chart '${chart_name}' in repo '${repo_alias}' is marked as DEPRECATED."
  echo ""

  # Reset structured globals before README analysis
  _SUCCESSOR_HELM_REPO_URLS=""
  _SUCCESSOR_GITHUB_REPOS=""

  # --- Search same helm repo for related charts ---
  echo "--- Searching same helm repo for successor charts ---"
  echo ""
  local candidates search_failed=false
  candidates=$(search_same_repo "$repo_alias" "$chart_name") || { search_failed=true; candidates="[]"; }

  # Counted from the JSON text itself, so it works without python: one "name" key per candidate.
  local candidate_count=0
  if [[ -n "$candidates" && "$candidates" != "[]" ]]; then
    candidate_count=$(printf '%s' "$candidates" | grep -o '"name"' | grep -c . || true)
  fi

  if [[ "$candidate_count" -gt 0 ]]; then
    echo "Found ${candidate_count} related chart(s) in the same repo:"
    echo ""
    if command -v python3 >/dev/null 2>&1; then
      echo "$candidates" | python3 -c '
import sys, json
data = json.load(sys.stdin)
for c in data:
    print(f"  {c[\"name\"]:<30s}  chart={c[\"chartVersion\"]:<10s}  app={c[\"appVersion\"]}")
    if c.get("description"):
        print(f"    {c[\"description\"]}")
' 2>/dev/null
    else
      printf '%s' "$candidates" | grep -oE '"name": "[^"]*"' | sed -E 's/"name": "([^"]*)"/  \1/'
    fi
    echo ""
  elif [[ "$search_failed" == true ]]; then
    echo "  (successor search FAILED: helm search repo ${repo_alias}/ did not answer, so successors are unknown)"
    echo ""
  else
    echo "  (no related charts found in the same repo)"
    echo ""
  fi

  # --- Search GitHub README for migration hints ---
  # --- Search GitHub README for migration hints ---
  # NOTE: search_github_readme calls _analyze_readme_content which sets the
  # globals _SUCCESSOR_HELM_REPO_URLS and _SUCCESSOR_GITHUB_REPOS. We must NOT
  # run it in a subshell ($(...)) or those globals will be lost. Use a temp file.
  if [[ -n "$sources_csv" ]]; then
    echo "--- Searching upstream GitHub README for migration hints ---"
    echo ""
    local readme_tmpfile
    readme_tmpfile=$(mktemp) || true
    _DISCOVER_CLEANUP_FILES+=("$readme_tmpfile")
    if search_github_readme "$sources_csv" "$chart_name" > "$readme_tmpfile" 2>/dev/null; then
      cat "$readme_tmpfile"
    else
      if [[ -s "$readme_tmpfile" ]]; then
        cat "$readme_tmpfile"
      else
        echo "  (no migration hints found in README, or GitHub API unavailable)"
        echo ""
      fi
    fi
    rm -f "$readme_tmpfile" 2>/dev/null || true
  fi

  # --- Cross-repo verification ---
  # If README analysis found helm repo URLs, verify the chart exists there.
  local verified_url="" verified_name="" verified_chart_version="" verified_app_version=""
  if [[ -n "$_SUCCESSOR_HELM_REPO_URLS" ]]; then
    echo "--- Verifying successor helm repositories ---"
    echo ""
    # Filter out the current (deprecated) repo URL to avoid self-matching
    # The table form needs no python (doctor allows jq-only installs): NAME URL per line.
    local current_repo_url=""
    current_repo_url=$(helm repo list 2>/dev/null | awk -v a="$repo_alias" '$1 == a { print $2; exit }') || true
    if [[ -z "$current_repo_url" ]]; then
      # Without it, the deprecated repo itself could pass as its own successor.
      echo "  (current repo URL for ${repo_alias} could not be resolved: successor repos are left unverified)"
      echo ""
      search_failed=true   # README-named successors went unchecked: unknown, not none
    fi

    while IFS= read -r candidate_url; do
      [[ -z "$candidate_url" ]] && continue
      [[ -z "$current_repo_url" ]] && continue   # unverified, see above
      # Skip if this is the same repo we already know is deprecated
      if [[ -n "$current_repo_url" && "$candidate_url" == "$current_repo_url" ]]; then
        log "Skipping candidate URL (same as current deprecated repo): ${candidate_url}"
        continue
      fi

      local tmp_alias="_discover_verify_$$_${RANDOM}"
      _DISCOVER_CLEANUP_REPOS+=("$tmp_alias")
      log "Verifying: helm repo add ${tmp_alias} ${candidate_url}"
      if helm repo add "$tmp_alias" "$candidate_url" --force-update >/dev/null 2>&1; then
        helm repo update "$tmp_alias" >/dev/null 2>&1 || true
        local search_result search_ok=true
        search_result=$(helm search repo "${tmp_alias}/${chart_name}" --versions -o json 2>/dev/null) \
          || { search_ok=false; search_result="[]"; }

        # Resolve the newest version through the same exact-name filter and explicit sort
        # the listing modes use. Two reasons this is not `data[0]`:
        #   - `helm search repo <alias>/<chart>` also matches a SIBLING chart whose name
        #     extends this one (<alias>/foo matches <alias>/foo-extras), and whichever helm
        #     happens to order first would be published as the verified successor.
        #   - helm's ordering is not a contract; the fixed listing path stopped relying on it.
        # It also no longer needs python3: the previous version left both variables empty
        # without it and still printed VERIFIED with blank versions.
        local _verified_line=""
        if [[ -n "$search_result" && "$search_result" != "[]" && "$search_result" != "null" ]]; then
          _verified_line=$(_helm_versions_stream "$search_result" "$tmp_alias" "$chart_name" \
            | _filter_and_sort_versions | head -n 1 || true)
        fi

        # A successor with no resolvable version is NOT verified. Claiming otherwise
        # publishes SUCCESSOR_VERIFIED=true with empty version fields.
        if [[ -n "$_verified_line" ]]; then
          verified_chart_version="${_verified_line%%$'\t'*}"
          verified_app_version="${_verified_line#*$'\t'}"

          verified_url="$candidate_url"
          # Derive repo name from URL: https://org.github.io/repo-name → org-repo-name or just last segment
          verified_name=$(echo "$candidate_url" | grep -oE 'https://[a-zA-Z0-9._-]+\.github\.io/[a-zA-Z0-9._-]+' \
            | sed 's|https://||; s|\.github\.io/|-|' 2>/dev/null) || true
          if [[ -z "$verified_name" ]]; then
            verified_name=$(basename "$candidate_url")
          fi

          echo "  VERIFIED: ${chart_name} found in ${candidate_url}"
          echo "    Latest: chart=${verified_chart_version}  app=${verified_app_version}"
          echo ""
        elif [[ "$search_ok" == false ]]; then
          search_failed=true
          echo "  FAILED: helm search repo did not answer for ${candidate_url}, so ${chart_name} there is unknown"
          echo ""
        else
          echo "  NOT FOUND: ${chart_name} not in ${candidate_url}"
          echo ""
        fi

        # Clean up temp repo
        helm repo remove "$tmp_alias" >/dev/null 2>&1 || true
      else
        search_failed=true   # never queried: unknown, not "not there"
        echo "  FAILED: could not add repo ${candidate_url}"
        echo ""
      fi

      # Stop at first verified match
      [[ -n "$verified_url" ]] && break
    done <<< "$_SUCCESSOR_HELM_REPO_URLS"
  fi

  # --- Summary ---
  echo "=== Successor Discovery Summary ==="
  echo "DEPRECATED=true"
  echo "CURRENT_CHART=${chart_name}"
  echo "CANDIDATE_COUNT=${candidate_count}"
  [[ "$search_failed" == true ]] && echo "SUCCESSOR_SEARCH=failed"
  if [[ -n "$candidates" && "$candidates" != "[]" ]]; then
    echo "CANDIDATES_JSON=${candidates}"
  fi
  if [[ -n "$verified_url" ]]; then
    echo "SUCCESSOR_HELM_REPO_URL=${verified_url}"
    echo "SUCCESSOR_HELM_REPO_NAME=${verified_name}"
    echo "SUCCESSOR_CHART_VERSION=${verified_chart_version}"
    echo "SUCCESSOR_APP_VERSION=${verified_app_version}"
    echo "SUCCESSOR_VERIFIED=true"
  elif [[ -n "$_SUCCESSOR_HELM_REPO_URLS" ]]; then
    # URLs were found in README but none verified
    echo "SUCCESSOR_HELM_REPO_URL=$(echo "$_SUCCESSOR_HELM_REPO_URLS" | head -1)"
    echo "SUCCESSOR_VERIFIED=false"
  fi
  if [[ -n "$_SUCCESSOR_GITHUB_REPOS" ]]; then
    echo "SUCCESSOR_GITHUB_REPOS=${_SUCCESSOR_GITHUB_REPOS}"
  fi
  echo ""

  if [[ -n "$verified_url" || "$candidate_count" -gt 0 ]]; then
    return 0
  fi
  [[ "$search_failed" == true ]] && return 2   # unknown, not "none"
  return 1
}

# --- Argument parsing ---

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -v|--verbose)
      VERBOSE=true
      shift
      ;;
    --repo-url)
      [[ $# -lt 2 ]] && { error "--repo-url requires an argument"; exit 1; }
      REPO_URL="$2"
      shift 2
      ;;
    --repo-path)
      [[ $# -lt 2 ]] && { error "--repo-path requires an argument"; exit 1; }
      REPO_PATH="$2"
      shift 2
      ;;
    --chart-yaml-path)
      [[ $# -lt 2 ]] && { error "--chart-yaml-path requires an argument"; exit 1; }
      CHART_YAML_PATH="$2"
      shift 2
      ;;
    --tag-prefix)
      [[ $# -lt 2 ]] && { error "--tag-prefix requires an argument"; exit 1; }
      TAG_PREFIX="$2"
      shift 2
      ;;
    --tag)
      [[ $# -lt 2 ]] && { error "--tag requires an argument"; exit 1; }
      TAG="$2"
      shift 2
      ;;
    --clone-repo)
      CLONE_REPO=true
      shift
      ;;
    --show-current)
      SHOW_CURRENT=true
      shift
      ;;
    --env-chart)
      [[ $# -lt 2 ]] && { error "--env-chart requires an argument (NAME=PATH)"; exit 1; }
      local_key="${2%%=*}"
      local_val="${2#*=}"
      if [[ "$local_key" == "$2" ]]; then
        error "--env-chart value must be NAME=PATH (e.g., test=./charts/test)"
        exit 1
      fi
      # Last-wins on duplicate NAME (mirrors former associative-array behavior)
      if [[ ${#ENV_CHARTS[@]} -gt 0 ]]; then
        _kept_env_charts=()
        for _entry in "${ENV_CHARTS[@]}"; do
          [[ "${_entry%%=*}" == "$local_key" ]] || _kept_env_charts+=("$_entry")
        done
        ENV_CHARTS=("${_kept_env_charts[@]+"${_kept_env_charts[@]}"}")
      fi
      ENV_CHARTS+=("${local_key}=${local_val}")
      shift 2
      ;;
    --list-recent)
      LIST_RECENT=true
      # Check if next arg is a number
      if [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]]; then
        LIST_COUNT="$2"
        shift
      fi
      shift
      ;;
    --list-span)
      LIST_SPAN=true
      # Optional explicit floor; otherwise resolved from --env-chart later.
      if [[ $# -ge 2 && "$2" != -* ]]; then
        SPAN_FROM_ARG="$2"
        shift
      fi
      shift
      ;;
    --list-all)
      LIST_ALL=true
      shift
      ;;
    --include-prereleases)
      INCLUDE_PRERELEASES=true
      shift
      ;;
    --helm-repo)
      [[ $# -lt 2 ]] && { error "--helm-repo requires an argument"; exit 1; }
      HELM_REPO="$2"
      shift 2
      ;;
    --helm-repo-name)
      [[ $# -lt 2 ]] && { error "--helm-repo-name requires an argument"; exit 1; }
      HELM_REPO_NAME="$2"
      shift 2
      ;;
    --chart-name)
      [[ $# -lt 2 ]] && { error "--chart-name requires an argument"; exit 1; }
      CHART_NAME="$2"
      shift 2
      ;;
    --check-deprecated)
      CHECK_DEPRECATED=true
      shift
      ;;
    --force-refresh)
      export HELM_REPO_FORCE_REFRESH=1
      shift
      ;;
    -*)
      error "Unknown option: $1"
      usage >&2
      exit 1
      ;;
    *)
      APPVERSION="$1"
      shift
      ;;
  esac
done

# --- Defaults ---

[[ -z "$REPO_PATH" ]] && REPO_PATH="./upgrade/repo"

# --- Validate arguments ---

if [[ -n "$TAG" && -n "$APPVERSION" ]]; then
  error "--tag and appVersion are mutually exclusive"
  exit 1
fi

# Any of the three listing modes satisfies the "something to do" requirement.
# LIST_RECENT stays the compatibility mode: capped, and it says so in the trailer.
ANY_LISTING=false
if [[ "$LIST_RECENT" == true || "$LIST_SPAN" == true || "$LIST_ALL" == true ]]; then
  ANY_LISTING=true
fi

if [[ "$ANY_LISTING" != true && -z "$TAG" && -z "$APPVERSION" ]]; then
  error "Either appVersion, --tag, --list-span, --list-all, or --list-recent is required"
  usage >&2
  exit 1
fi

# Listing modes are mutually exclusive: each makes a different completeness claim,
# and a combined invocation could not honour both trailers at once.
_listing_modes=0
[[ "$LIST_RECENT" == true ]] && _listing_modes=$((_listing_modes + 1))
[[ "$LIST_SPAN" == true ]] && _listing_modes=$((_listing_modes + 1))
[[ "$LIST_ALL" == true ]] && _listing_modes=$((_listing_modes + 1))
if [[ "$_listing_modes" -gt 1 ]]; then
  error "--list-span, --list-all and --list-recent are mutually exclusive"
  exit 1
fi

# `helm search repo` hides pre-releases unless --devel is passed, so the local
# prerelease filter alone could never surface them: without this the
# --include-prereleases flag would report PRERELEASES_INCLUDED=true over a listing
# helm had already stripped — a claim the output did not support.
_HELM_DEVEL_FLAG=""
[[ "$INCLUDE_PRERELEASES" == true ]] && _HELM_DEVEL_FLAG="--devel"

if [[ "$LIST_SPAN" == true ]]; then
  _LIST_MODE="span"
elif [[ "$LIST_ALL" == true ]]; then
  _LIST_MODE="all"
elif [[ "$LIST_RECENT" == true ]]; then
  _LIST_MODE="recent"
fi

if [[ -n "$HELM_REPO" && -z "$CHART_NAME" ]]; then
  error "--chart-name is required when using --helm-repo"
  exit 1
fi

# Default helm repo alias
[[ -n "$HELM_REPO" && -z "$HELM_REPO_NAME" ]] && HELM_REPO_NAME="_helm-upgrade-${CHART_NAME}"

# ============================================================================
# HELM REPO MODE — preferred, runs before git fallback
# ============================================================================

if [[ -n "$HELM_REPO" ]]; then
  # The test seam supplies the search payload directly, so neither the helm CLI nor a
  # registered repo is needed — without this the helm branch would be skipped entirely
  # on a machine with no helm, and the contract test would silently exercise git mode.
  if [[ -z "${DISCOVER_FAKE_SEARCH_JSON:-}" ]] && ! command -v helm >/dev/null 2>&1; then
    echo "Warning: helm CLI not available, falling back to git mode" >&2
  else
    log "Using helm-repo mode: ${HELM_REPO} / ${CHART_NAME}"

    # Source shared helm repo helper (idempotent — never removes repos)
    if [[ -z "${DISCOVER_FAKE_SEARCH_JSON:-}" ]] && { ! _source_helm_repo_helper || ! ensure_helm_repo "$HELM_REPO_NAME" "$HELM_REPO"; }; then
      # A refresh that failed (2) counts as failed too: a stale index would list old versions.
      echo "Warning: Failed to add or refresh helm repo ${HELM_REPO}. If this is a private repo, falling back to git mode." >&2
    else

      # Show current deployed versions if requested (same as git mode)
      if [[ "$SHOW_CURRENT" == true ]]; then
        show_current_versions
      fi

      # Listing modes (--list-span / --list-all / --list-recent)
      if [[ "$ANY_LISTING" == true ]]; then
        # A search that FAILED is not a repository with no versions: say so and stop (exit 2),
        # rather than print a complete-looking empty listing.
        hr_search=$(_helm_search_json) || {
          error "helm search repo failed for ${HELM_REPO_NAME}/${CHART_NAME}; the version listing is unavailable"
          exit 2
        }

        _all_versions=$(mktemp) || { error "mktemp failed"; exit 1; }
        _DISCOVER_CLEANUP_FILES+=("$_all_versions")
        _span_versions=$(mktemp) || { error "mktemp failed"; exit 1; }
        _DISCOVER_CLEANUP_FILES+=("$_span_versions")

        if [[ -n "$hr_search" && "$hr_search" != "[]" ]]; then
          _helm_versions_stream "$hr_search" | _filter_and_sort_versions > "$_all_versions" || true
        fi

        _total=$(_count_lines "$_all_versions")
        _deployed_av=""
        _span_floor=""

        if [[ "$_total" -eq 0 ]]; then
          echo "=== No versions found in helm repo ==="
          echo ""
          echo "  (helm search returned nothing for ${HELM_REPO_NAME}/${CHART_NAME})"
          : > "$_span_versions"
          _SPAN_FROM="-"
          _SPAN_TO="-"
        else
          _SPAN_TO=$(head -n 1 "$_all_versions" | cut -f1)

          # Resolve the span floor for --list-span: explicit arg wins, else the
          # deployed version from --env-chart (dependency-aware).
          if [[ "$_LIST_MODE" == "span" ]]; then
            if [[ -n "$SPAN_FROM_ARG" ]]; then
              _span_floor="$SPAN_FROM_ARG"
              _FLOOR_SOURCE="--list-span argument"
            else
              _floor_pair=$(resolve_span_floor)
              if [[ -n "$_floor_pair" ]]; then
                _span_floor="${_floor_pair%%$'\t'*}"
                _FLOOR_SOURCE="${_floor_pair#*$'\t'}"
              fi
            fi
          fi

          # Deployed appVersion powers the per-row app-change badge.
          if [[ ${#ENV_CHARTS[@]} -gt 0 ]]; then
            for _e in "${ENV_CHARTS[@]}"; do
              _cf="${_e#*=}/Chart.yaml"
              if [[ -f "$_cf" ]]; then
                _deployed_av=$(read_chart_field "$_cf" "appVersion")
                [[ -n "$_deployed_av" ]] && break
              fi
            done
          fi

          case "$_LIST_MODE" in
            span)
              if [[ -z "$_span_floor" ]]; then
                # Degrade LOUDLY, never quietly: list everything rather than
                # silently emitting a span that is really a full history, or an
                # empty one. A missing floor is the caller's omission to see.
                echo "=== SPAN UNAVAILABLE: no floor supplied — cannot locate deployed version ==="
                echo "    Pass --list-span <version>, or --env-chart NAME=PATH so it can be read from Chart.yaml."
                echo "    Listing ALL ${_total} stable versions instead. No version is omitted."
                echo ""
                cp "$_all_versions" "$_span_versions"
                _SPAN_FROM="-"
              elif ! grep -q "^${_span_floor}$(printf '\t')" "$_all_versions"; then
                echo "=== SPAN UNAVAILABLE: deployed version ${_span_floor} is not in the repo index ==="
                echo "    Source: ${_FLOOR_SOURCE:-unknown}"
                echo "    Listing ALL ${_total} stable versions instead. No version is omitted."
                echo ""
                cp "$_all_versions" "$_span_versions"
                _SPAN_FROM="-"
              else
                # Sorted descending, so everything ABOVE the floor's own row is the
                # span. Cutting the list needs no semver comparator — which matters,
                # because no portable one exists here (compare_versions in
                # helm-version-check is string inequality, not ordering).
                awk -F'\t' -v floor="$_span_floor" '
                  $1 == floor { exit }
                  { print }
                ' "$_all_versions" > "$_span_versions"
                _SPAN_FROM="$_span_floor"
                _span_count=$(_count_lines "$_span_versions")
                echo "=== Deployed ==="
                echo ""
                printf "  chart=%-10s  app=%-12s  (source: %s)\n" \
                  "$_span_floor" "${_deployed_av:-unknown}" "${_FLOOR_SOURCE:-unknown}"
                echo ""
                echo "=== Upgrade span: ${_span_floor} -> ${_SPAN_TO} — ${_span_count} versions, COMPLETE (none omitted) ==="
                echo ""
              fi
              ;;
            all)
              cp "$_all_versions" "$_span_versions"
              _SPAN_FROM="-"
              echo "=== Full published history — ${_total} versions, COMPLETE (none omitted) ==="
              echo ""
              ;;
            recent)
              head -n "$LIST_COUNT" "$_all_versions" > "$_span_versions"
              _SPAN_FROM="-"
              if [[ "$_total" -gt "$LIST_COUNT" ]]; then
                _TRUNCATED=true
                echo "=== ${LIST_COUNT} Most Recent Versions — TRUNCATED: ${LIST_COUNT} of ${_total} shown ==="
                echo "    Not a version table. Use --list-span <deployedVersion> for a complete listing."
              else
                echo "=== ${_total} Most Recent Versions (from helm repo) ==="
              fi
              echo ""
              ;;
          esac

          # Scan BEFORE rendering: the whole listing is already on disk here, so the
          # note can precede the table it describes, and _render_version_rows reads
          # the settled fidelity.
          _scan_appversion_gaps "$_span_versions"
          if [[ "$_APPVERSION_FIDELITY" == "partial" ]]; then
            _print_appversion_gap_note
          fi

          _render_version_rows "$_span_versions" "$_deployed_av"
        fi

        emit_listing_trailer "$(_count_lines "$_span_versions")"
        echo ""
        if [[ -z "$TAG" && -z "$APPVERSION" ]]; then
          # Before exiting a listing mode, check for deprecation if requested
          if [[ "$CHECK_DEPRECATED" == true ]]; then
            if check_chart_deprecated "$HELM_REPO_NAME" "$CHART_NAME"; then
              discover_successor "$HELM_REPO_NAME" "$CHART_NAME" "$_DEPRECATED_SOURCES" && _succ_rc=0 || _succ_rc=$?
              case "$_succ_rc" in
                0) exit 6 ;;  # deprecated, successor found
                1) exit 7 ;;  # deprecated, no successor found
                *) exit 2 ;;  # deprecated, successor search failed: unknown
              esac
            fi
          fi
          exit 0
        fi
      fi

      # Resolve by appVersion using helm search
      if [[ -n "$APPVERSION" ]]; then
        normalized=$(normalize_version "$APPVERSION")
        # Also try without v prefix
        bare_version="${normalized#v}"
        log "Searching helm repo for appVersion: ${normalized} / ${bare_version}"

        hr_all=$(_helm_search_json) || {
          error "helm search repo failed for ${HELM_REPO_NAME}/${CHART_NAME}; appVersion ${APPVERSION} could not be looked up"
          exit 2
        }

        if [[ -n "$hr_all" && "$hr_all" != "[]" ]]; then
          # Build the exact-name-filtered, sorted stream once, then answer from it.
          # Reusing the same stream the listing modes use is what keeps the two
          # answers consistent — and it inherits the alias-doubling fix.
          _av_all=$(mktemp) || { error "mktemp failed"; exit 1; }
          _DISCOVER_CLEANUP_FILES+=("$_av_all")
          _helm_versions_stream "$hr_all" | _filter_and_sort_versions > "$_av_all" || true

          # ALL chart versions carrying this appVersion, newest first. Reporting
          # only the newest (the old `break`) is the same omission class this
          # script was rewritten to close: several chart versions routinely carry
          # one appVersion, and which one you want is the caller's decision.
          _carriers=$(awk -F'\t' -v a="$normalized" -v b="$bare_version" \
            '$2 == a || $2 == b { print $1 }' "$_av_all")

          matched=""
          if [[ -n "$_carriers" ]]; then
            chart_version=$(printf '%s\n' "$_carriers" | sed -n '1p')
            app_version=$(awk -F'\t' -v cv="$chart_version" '$1 == cv { print $2; exit }' "$_av_all")
            matched="yes"
          else
            # An appVersion that no chart version pins is a FINDING, not an empty
            # result. The chart's release cadence can skip an upstream app release
            # entirely (argo-cd 10.2.2 -> v3.4.6, 10.2.3 -> v3.5.0: nothing pins
            # v3.4.7), and "no output" reads as a broken lookup rather than as the
            # real answer. Name the nearest carriers on each side so the caller can
            # act without re-querying.
            # Compare appVersions COMPONENT-WISE, not as strings: lexically
            # "3.4.10" < "3.4.7", which would name the wrong neighbour on any chart
            # that reaches a double-digit patch. The file is already sorted by chart
            # version descending, so the first below / last above are the nearest.
            # The comparator itself lives at _AV_CMP_AWK (top of file).
            # Pick the neighbours by APP version, scanning every row — not by position in
            # a chart-version-sorted file. Chart and app versions do not advance in
            # lockstep: a backport ships a LOWER appVersion in a HIGHER chart version, and
            # then "first row whose app is below the target" is not the greatest app below
            # it. Track the extrema explicitly:
            #   below = greatest appVersion strictly less than the target
            #   above = smallest appVersion strictly greater than the target
            #
            # The tie-break (several chart versions carrying one appVersion) is
            # deliberately ASYMMETRIC, because the useful answer is the closest CHART on
            # each side, not the newest one:
            #   below → the HIGHEST chart still on that app (first row seen; file is
            #           chart-descending) — the furthest the caller can go and stay put
            #   above → the LOWEST chart that reaches that app (last row seen) — the
            #           smallest upgrade that gets there. Naming the newest carrier here
            #           would tell an operator asking about v3.4.7 to jump to chart 10.3.2
            #           when 10.2.3 already delivers the same v3.5.0.
            # ONE pass emitting below / above / unparseable-count. The count needs a full
            # pass anyway, and two passes were two chances for the arms to disagree about
            # which rows they considered.
            _neighbours=$(awk -F'\t' -v t="$bare_version" "${_AV_CMP_AWK}"'
              $2 == "" { next }
              {
                if (!av_ok($2)) { unparseable++; next }
                c = vcmp($2, t)
                if (c < 0) {
                  if (below_app == "" || vcmp($2, below_app) > 0 || \
                      (vcmp($2, below_app) == 0 && chart_beats($1, below_chart, 1))) {
                    below_app = $2; below_chart = $1
                  }
                } else if (c > 0) {
                  if (above_app == "" || vcmp($2, above_app) < 0 || \
                      (vcmp($2, above_app) == 0 && chart_beats($1, above_chart, 0))) {
                    above_app = $2; above_chart = $1
                  }
                }
              }
              END {
                print below_chart "\t" below_app
                print above_chart "\t" above_app
                print unparseable + 0
              }
            ' "$_av_all")
            _near_below=$(printf '%s\n' "$_neighbours" | sed -n '1p')
            _near_above=$(printf '%s\n' "$_neighbours" | sed -n '2p')
            _av_unparseable=$(printf '%s\n' "$_neighbours" | sed -n '3p')
            _below_txt=""
            _above_txt=""
            # An empty extremum still prints its tab, so test the CHART field, not the line.
            [[ -n "$(printf '%s' "$_near_below" | cut -f1)" ]] && _below_txt="chart $(printf '%s' "$_near_below" | cut -f1) -> $(printf '%s' "$_near_below" | cut -f2)"
            [[ -n "$(printf '%s' "$_near_above" | cut -f1)" ]] && _above_txt="chart $(printf '%s' "$_near_above" | cut -f1) -> $(printf '%s' "$_near_above" | cut -f2)"
            _av_index_count=$(_count_lines "$_av_all")

            # Whether this finding is TERMINAL or advisory depends on whether git can
            # still answer. Safety Invariant #1 makes git the fallback precisely when
            # "the version isn't published there", and this is that case — so exiting
            # here would skip a fallback that might resolve the appVersion from tags.
            # Same condition verify_repo tests, plus --clone-repo (which creates it).
            _git_fallback_possible=false
            if [[ "$CLONE_REPO" == true ]]; then
              _git_fallback_possible=true
            elif [[ -d "$REPO_PATH" ]] && git -C "$REPO_PATH" rev-parse --git-dir >/dev/null 2>&1; then
              _git_fallback_possible=true
            fi

            if [[ "$_git_fallback_possible" == true ]]; then
              # Advisory: stderr only, and NO machine-readable keys. Emitting an empty
              # CHART_VERSION= here would be worse than silence — git may print a real
              # one moments later, leaving a consumer two values for one key.
              echo "Warning: no chart version in helm repo ${HELM_REPO_NAME} pins appVersion ${normalized}." >&2
              [[ -n "$_below_txt" ]] && echo "         nearest below: ${_below_txt}" >&2
              [[ -n "$_above_txt" ]] && echo "         nearest above: ${_above_txt}" >&2
              echo "         Falling back to git mode." >&2
            else
              # Terminal: this IS the answer, so print it. No CHART_VERSION= key at
              # all — an absent key is unambiguous, where an empty one invites a
              # consumer to use it unguarded.
              echo ""
              echo "=== appVersion not pinned by any chart version ==="
              echo "APP_VERSION_UNPINNED=${normalized}"
              [[ -n "$_below_txt" ]] && echo "NEAREST_BELOW=${_below_txt}"
              [[ -n "$_above_txt" ]] && echo "NEAREST_ABOVE=${_above_txt}"
              # An appVersion that cannot be ordered (alpine-3.19, latest, a git describe)
              # can still match EXACTLY but can never be a neighbour, so the neighbours
              # above are computed over fewer rows than the index holds. Say so — the API
              # reports the same limit as `unparseable`.
              if [[ "${_av_unparseable:-0}" -gt 0 ]]; then
                echo "UNPARSEABLE_APPVERSIONS=${_av_unparseable}"
              fi
              echo "NOTE=no chart version in this helm repo pins appVersion ${normalized};"
              echo "     the chart release cadence skipped it. Verified against the complete"
              echo "     ${_av_index_count}-version index (stable only)."
              echo ""
              # Deprecation still outranks this, exactly as it outranks a SUCCESSFUL
              # resolution below: a deprecated chart is the more important finding and
              # returning 3 here would discard it. Exiting before this check — which is
              # what the first version of this block did — hid it entirely.
              if [[ "$CHECK_DEPRECATED" == true ]]; then
                if check_chart_deprecated "$HELM_REPO_NAME" "$CHART_NAME"; then
                  discover_successor "$HELM_REPO_NAME" "$CHART_NAME" "$_DEPRECATED_SOURCES" && _succ_rc=0 || _succ_rc=$?
                  case "$_succ_rc" in
                    0) exit 6 ;;  # deprecated, successor found
                    1) exit 7 ;;  # deprecated, no successor found
                    *) exit 2 ;;  # deprecated, successor search failed: unknown
                  esac
                fi
              fi
              exit 3
            fi
          fi

          if [[ -n "$matched" ]]; then
            _carrier_count=$(printf '%s\n' "$_carriers" | grep -c . || true)
            tag="${CHART_NAME}-${chart_version}"

            echo ""
            echo "=== Discovered Chart (from helm repo) ==="
            echo "TAG=${tag}"
            echo "CHART_VERSION=${chart_version}"
            echo "APP_VERSION=${app_version}"
            echo "COMMIT=(helm-repo — no git commit)"
            if [[ "${_carrier_count:-1}" -gt 1 ]]; then
              # CHART_VERSION above is the newest carrier; the others are equally
              # valid answers and must not be hidden behind it.
              echo "CARRIER_COUNT=${_carrier_count}"
              echo "ALL_CARRIERS=$(printf '%s' "$_carriers" | tr '\n' ' ' | sed -e 's/[[:space:]]*$//')"
            fi

            # Show version delta if --show-current was used
            if [[ "$SHOW_CURRENT" == true && ${#ENV_CHARTS[@]} -gt 0 ]]; then
              echo ""
              echo "=== Version Delta ==="
              for entry in "${ENV_CHARTS[@]}"; do
                env_name="${entry%%=*}"
                local_dir="${entry#*=}"
                if [[ -f "${local_dir}/Chart.yaml" ]]; then
                  current_cv=$(read_chart_field "${local_dir}/Chart.yaml" "version")
                  current_av=$(read_chart_field "${local_dir}/Chart.yaml" "appVersion")
                  printf "  %-6s  chart: %s -> %s    app: %s -> %s\n" \
                    "${env_name}:" "${current_cv}" "${chart_version}" "${current_av}" "${app_version}"
                fi
              done
            fi

            # Check for deprecation before exiting
            if [[ "$CHECK_DEPRECATED" == true ]]; then
              if check_chart_deprecated "$HELM_REPO_NAME" "$CHART_NAME"; then
                discover_successor "$HELM_REPO_NAME" "$CHART_NAME" "$_DEPRECATED_SOURCES" && _succ_rc=0 || _succ_rc=$?
                case "$_succ_rc" in
                  0) exit 6 ;;  # deprecated, successor found
                  1) exit 7 ;;  # deprecated, no successor found
                  *) exit 2 ;;  # deprecated, successor search failed: unknown
                esac
              fi
            fi
            exit 0
          else
            # The no-carriers branch above already warned, with the nearest carriers
            # named — no second, vaguer warning for the same fact.
            :
          fi
        fi
      fi

      # Resolve by --tag using helm show chart
      if [[ -n "$TAG" ]]; then
        # Extract chart version from tag using tag prefix
        tag_version="${TAG}"
        [[ -n "$TAG_PREFIX" ]] && tag_version="${TAG#$TAG_PREFIX}"

        hr_meta=$(helm show chart "${HELM_REPO_NAME}/${CHART_NAME}" --version "$tag_version" 2>/dev/null) || true
        if [[ -n "$hr_meta" ]]; then
          chart_version=$(echo "$hr_meta" | grep -m1 '^version:' | cut -d: -f2 | xargs)
          app_version=$(echo "$hr_meta" | grep -m1 '^appVersion:' | cut -d: -f2 | xargs)

          echo ""
          echo "=== Discovered Chart (from helm repo) ==="
          echo "TAG=${TAG}"
          echo "CHART_VERSION=${chart_version}"
          echo "APP_VERSION=${app_version}"
          echo "COMMIT=(helm-repo — no git commit)"

          # Check for deprecation before exiting
          if [[ "$CHECK_DEPRECATED" == true ]]; then
            if check_chart_deprecated "$HELM_REPO_NAME" "$CHART_NAME"; then
              discover_successor "$HELM_REPO_NAME" "$CHART_NAME" "$_DEPRECATED_SOURCES" && _succ_rc=0 || _succ_rc=$?
              case "$_succ_rc" in
                0) exit 6 ;;  # deprecated, successor found
                1) exit 7 ;;  # deprecated, no successor found
                *) exit 2 ;;  # deprecated, successor search failed: unknown
              esac
            fi
          fi
          exit 0
        else
          echo "Warning: Tag/version '${tag_version}' not found in helm repo, falling back to git mode." >&2
        fi
      fi
    fi
  fi
  # If we get here, helm-repo mode failed — fall through to git mode
fi

# ============================================================================
# GIT MODE — fallback when helm-repo is unavailable or fails
# ============================================================================

# --- Main logic ---

# Clone if requested
if [[ "$CLONE_REPO" == true ]]; then
  clone_repo || exit 2
fi

# Verify repo exists
verify_repo

# Show current deployed versions if requested
if [[ "$SHOW_CURRENT" == true ]]; then
  show_current_versions
fi

# Listing modes (git fallback)
if [[ "$ANY_LISTING" == true ]]; then
  list_git_versions
  # If no appVersion or tag was also given, we're done
  if [[ -z "$TAG" && -z "$APPVERSION" ]]; then
    exit 0
  fi
fi

# --- Resolve tag ---

if [[ -n "$TAG" ]]; then
  # Use tag directly — verify it exists
  tag="$TAG"
  log "Using provided tag: ${tag}"

  if ! git -C "${REPO_PATH}" rev-parse "${tag}" >/dev/null 2>&1; then
    error "Tag '${tag}' does not exist in the repository"
    exit 4
  fi

  commit_hash=$(git -C "${REPO_PATH}" rev-list -n1 "${tag}" 2>/dev/null) || {
    error "Could not resolve commit for tag '${tag}'"
    exit 4
  }
  commit_hash="${commit_hash:0:8}"
else
  # Find tag by appVersion
  if [[ -z "$CHART_YAML_PATH" ]]; then
    error "--chart-yaml-path is required when resolving by appVersion"
    exit 1
  fi

  normalized=$(normalize_version "$APPVERSION")
  log "Normalized version: ${normalized}"

  commit_hash=$(find_commit_with_appversion "$normalized") || {
    error "No commit found for appVersion '${APPVERSION}' in ${REPO_PATH}"
    echo "Hint: Run with --clone-repo to ensure the repo is up to date, or verify the version exists upstream." >&2
    exit 3
  }

  tag=$(find_matching_tag "$commit_hash" "$normalized") || {
    error "No ${TAG_PREFIX}* tag found for commit ${commit_hash}"
    echo "Hint: The tag may not yet be published for this commit." >&2
    exit 4
  }
fi

# --- Read chart metadata ---

if [[ -n "$CHART_YAML_PATH" ]]; then
  chart_info=$(get_chart_info_at_tag "$tag") || exit 5
  chart_version=$(echo "$chart_info" | sed -n '1p')
  app_version=$(echo "$chart_info" | sed -n '2p')
else
  chart_version="(unknown — no --chart-yaml-path)"
  app_version="(unknown — no --chart-yaml-path)"
fi

# --- Output ---

echo ""
echo "=== Discovered Chart ==="
echo "TAG=${tag}"
echo "CHART_VERSION=${chart_version}"
echo "APP_VERSION=${app_version}"
echo "COMMIT=${commit_hash:0:8}"

# Show version delta if --show-current was used
if [[ "$SHOW_CURRENT" == true && ${#ENV_CHARTS[@]} -gt 0 ]]; then
  echo ""
  echo "=== Version Delta ==="
  for entry in "${ENV_CHARTS[@]}"; do
    env_name="${entry%%=*}"
    local_dir="${entry#*=}"

    if [[ -f "${local_dir}/Chart.yaml" ]]; then
      current_cv=$(read_chart_field "${local_dir}/Chart.yaml" "version")
      current_av=$(read_chart_field "${local_dir}/Chart.yaml" "appVersion")
      printf "  %-6s  chart: %s -> %s    app: %s -> %s\n" \
        "${env_name}:" "${current_cv}" "${chart_version}" "${current_av}" "${app_version}"
    fi
  done
fi
