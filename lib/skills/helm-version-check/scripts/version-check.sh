#!/usr/bin/env bash
# helm-version-check — Compare deployed Helm wrapper chart versions against latest upstream.
# Zero-config: discovers Chart.yaml files, reads dependencies, queries upstream registries.
#
# Usage:
#   version-check.sh [--dir DIR] [--chart NAME] [--format table|brief|json]
#                    [--git-url URL] [--tag-prefix PREFIX]
#
# Source order follows safety invariant #1 — HELM FIRST, git only as a fallback. The
# dependency's `repository:` (oci:// or http(s)://) is queried first; --git-url is used
# when that query yields nothing, or when the repository is not a helm/OCI URL at all
# (a git-only chart). Sequential fall-through, never a union of both lists.
#
# Exit codes: 0=up-to-date, 1=error, or an upstream that could not be queried (status
#             "unreachable": a newer version may exist), 10=minor/patch available,
#             20=major available, 30=chart deprecated upstream, or withdrawn from the
#             upstream index (retired). The highest applicable code wins.

set -euo pipefail

# ──────────────────────────────────────────────────────────────────────────────
# Defaults & arguments
# ──────────────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source shared helm repo helper (idempotent — never removes repos). Existence +
# non-symlink is the full check: a checksum would live in this same repo, so anyone
# who could tamper with the helper could tamper with the hash too.
HELM_REPO_HELPER="${SCRIPT_DIR}/../../shared/helm-repo.sh"
if [[ ! -f "$HELM_REPO_HELPER" ]] || [[ -L "$HELM_REPO_HELPER" ]]; then
  echo "ERROR: shared helper missing or replaced by a symlink: ${HELM_REPO_HELPER}" >&2
  exit 1
fi
source "$HELM_REPO_HELPER"

SCAN_DIR=""
FILTER_CHART=""
FORMAT="table"
GIT_URL=""
TAG_PREFIX=""
HELM_TIMEOUT=15   # seconds per helm query

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)    [[ $# -lt 2 ]] && { echo "ERROR: --dir requires an argument" >&2; exit 1; }
              SCAN_DIR="$2"; shift 2 ;;
    --chart)  [[ $# -lt 2 ]] && { echo "ERROR: --chart requires an argument" >&2; exit 1; }
              FILTER_CHART="$2"; shift 2 ;;
    --format) [[ $# -lt 2 ]] && { echo "ERROR: --format requires an argument" >&2; exit 1; }
              FORMAT="$2"; shift 2 ;;
    --git-url) [[ $# -lt 2 ]] && { echo "ERROR: --git-url requires an argument" >&2; exit 1; }
              GIT_URL="$2"; shift 2 ;;
    --tag-prefix) [[ $# -lt 2 ]] && { echo "ERROR: --tag-prefix requires an argument" >&2; exit 1; }
              TAG_PREFIX="$2"; shift 2 ;;
    --force-refresh) export HELM_REPO_FORCE_REFRESH=1; shift ;;
    -h|--help)
      echo "Usage: version-check.sh [--dir DIR] [--chart NAME] [--format table|brief|json]"
      echo "                        [--git-url URL] [--tag-prefix PREFIX] [--force-refresh]"
      echo ""
      echo "Scans a directory for Helm wrapper Chart.yaml files and compares"
      echo "dependency versions against the latest available upstream."
      echo ""
      echo "Options:"
      echo "  --dir DIR          Directory to scan (default: repo root)"
      echo "  --chart NAME       Filter to a specific dependency name"
      echo "  --format FORMAT    Output: table (default), brief, json"
      echo "  --git-url URL      Git remote to read chart versions from when the helm/OCI"
      echo "                     query finds nothing, or when the dependency's repository"
      echo "                     is not a helm repo at all. Helm is always tried first."
      echo "                     Pass the profile's upstream.repoUrl for a git chart."
      echo "  --tag-prefix PFX   Stripped from git tags before parsing the version"
      echo "                     (monorepos: 'my-chart-'). Pass upstream.tagPrefix."
      echo "  --force-refresh    Force helm repo index refresh (bypass the 10-min TTL cache)"
      exit 0
      ;;
    *) echo "ERROR: Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ "$FORMAT" =~ ^(table|brief|json)$ ]] || { echo "ERROR: Invalid format '$FORMAT'." >&2; exit 1; }

# ──────────────────────────────────────────────────────────────────────────────
# Locate repo root
# ──────────────────────────────────────────────────────────────────────────────
find_repo_root() {
  git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null && return 0
  local dir="$SCRIPT_DIR"
  while [[ "$dir" != "/" ]]; do
    [[ -d "$dir/.git" ]] && { echo "$dir"; return 0; }
    dir="$(dirname "$dir")"
  done
  # Fallback: navigate up from scripts/ -> helm-version-check/ -> skills/ -> .claude/ -> repo root
  echo "$(cd "$SCRIPT_DIR/../../../../" && pwd)"
}

if [[ "${HELMUP_STANDALONE:-}" == 1 ]]; then
  REPO_ROOT="$(pwd)"  # the user's project; this script lives in the plugin's install dir
else
  REPO_ROOT="$(find_repo_root)"
fi
[[ -z "$SCAN_DIR" ]] && SCAN_DIR="$REPO_ROOT"
[[ ! -d "$SCAN_DIR" ]] && { echo "ERROR: Directory not found: $SCAN_DIR" >&2; exit 1; }
# Resolve to absolute path
SCAN_DIR="$(cd "$SCAN_DIR" && pwd)"

# ──────────────────────────────────────────────────────────────────────────────
# Step 1: Discover wrapper Chart.yaml files with dependencies
# ──────────────────────────────────────────────────────────────────────────────
# Each result: <chart_dir>|<dep_name>|<dep_version>|<dep_repository>
declare -a DISCOVERED=()

discover_charts() {
  local scan="$1"
  # Find Chart.yaml files, exclude known noise directories.
  # NOTE: no blanket "*/charts/*" exclusion — wrapper charts often LIVE in a dir named
  # charts/ (e.g. <repo>/charts/argo-cd-test-9.5.11). Vendored dependency charts are
  # filtered structurally below instead.
  local chart_files
  chart_files=$(find "$scan" -name Chart.yaml \
    -not -path "*/node_modules/*" \
    -not -path "*/.opencode/*" \
    -not -path "*/.claude/skills/*" \
    -not -path "*/.github/skills/*" \
    -not -path "*/upgrade/*" \
    -not -path "*/charts-old/*" \
    -not -path "*/backup/*" \
    2>/dev/null || true)

  [[ -z "$chart_files" ]] && return

  while IFS= read -r chart_file; do
    [[ -z "$chart_file" ]] && continue
    local chart_dir
    chart_dir="$(dirname "$chart_file")"

    # Skip vendored dependency charts: a Chart.yaml is vendored when it sits under a
    # charts/ dir whose OWN parent contains a Chart.yaml (i.e. <wrapper>/charts/<dep>/).
    local p="$chart_dir" parent vendored=false
    while [[ "$p" != "/" && "$p" != "." && "$p" != "$scan" ]]; do
      parent="$(dirname "$p")"
      if [[ "$(basename "$parent")" == "charts" && -f "$(dirname "$parent")/Chart.yaml" ]]; then
        vendored=true
        break
      fi
      p="$parent"
    done
    [[ "$vendored" == true ]] && continue

    # Parse dependencies block — extract name, version, repository for each dep.
    # scalar() drops a trailing " # comment" (YAML: whitespace then #) unless the value is quoted,
    # then the quotes: `repository: https://charts.example.com # upstream` is just the URL.
    awk '
      function scalar(v,   q, e) {
        sub(/^[[:space:]]+/, "", v)
        q = substr(v, 1, 1)
        if (q == "\"" || q == "\047") { e = index(substr(v, 2), q); if (e) return substr(v, 2, e - 1) }
        sub(/[[:space:]]+#.*$/, "", v); gsub(/[[:space:]]*$/, "", v)
        gsub(/"/, "", v); gsub(/\047/, "", v)
        return v
      }
      /^dependencies:/ { in_deps=1; next }
      in_deps && /^[^ ]/ { in_deps=0 }
      in_deps && /- name:/ {
        if (name != "" && ver != "" && repo != "") {
          print name "|" ver "|" repo
        }
        name=""; ver=""; repo=""
        val=$0; sub(/.*- name:/, "", val)
        name=scalar(val)
      }
      in_deps && !/- name:/ && /version:/ {
        val=$0; sub(/.*version:/, "", val)
        ver=scalar(val)
      }
      in_deps && /repository:/ {
        val=$0; sub(/.*repository:/, "", val)
        repo=scalar(val)
      }
      END {
        if (name != "" && ver != "" && repo != "") {
          print name "|" ver "|" repo
        }
      }
    ' "$chart_file" | while IFS='|' read -r dep_name dep_ver dep_repo; do
      [[ -z "$dep_name" ]] && continue
      # Apply chart name filter
      [[ -n "$FILTER_CHART" ]] && [[ "$dep_name" != "$FILTER_CHART" ]] && continue
      # Make chart_dir relative to the scan dir (fall back to REPO_ROOT) for clean display
      local rel_dir="${chart_dir#"$SCAN_DIR"/}"
      [[ "$rel_dir" == "$chart_dir" ]] && rel_dir="${chart_dir#"$REPO_ROOT"/}"
      [[ "$rel_dir" == "$chart_dir" ]] && rel_dir="."
      echo "${rel_dir}|${dep_name}|${dep_ver}|${dep_repo}"
    done
  done <<< "$chart_files"
}

# Run discovery and collect results
while IFS= read -r line; do
  [[ -n "$line" ]] && DISCOVERED+=("$line")
done < <(discover_charts "$SCAN_DIR")

if [[ ${#DISCOVERED[@]} -eq 0 ]]; then
  if [[ -n "$FILTER_CHART" ]]; then
    echo "ERROR: No Chart.yaml files found with dependency '$FILTER_CHART' in: $SCAN_DIR" >&2
  else
    echo "ERROR: No wrapper Chart.yaml files with dependencies found in: $SCAN_DIR" >&2
  fi
  exit 1
fi

# ──────────────────────────────────────────────────────────────────────────────
# Step 2 & 3: Query upstream for current appVersion and latest version
# ──────────────────────────────────────────────────────────────────────────────

# run_with_timeout SECONDS CMD...
# `timeout` is GNU coreutils — absent on stock macOS; fall back to running CMD directly.
run_with_timeout() {
  local t="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$t" "$@"
  else
    "$@"
  fi
}

# Query a chart from OCI registry. Returns "version appVersion" or empty.
query_oci() {
  local repo="$1" chart_name="$2" version_flag="${3:-}"
  local url="${repo}/${chart_name}"
  local cmd=(helm show chart "$url")
  [[ -n "$version_flag" ]] && cmd+=(--version "$version_flag")

  local output
  output=$(run_with_timeout "$HELM_TIMEOUT" "${cmd[@]}" 2>/dev/null) || { echo ""; return; }

  local cv av
  # [[:space:]] not \s — BSD sed treats \s as a literal "s"
  cv=$(echo "$output" | grep -E '^version:' | head -1 | sed 's/version:[[:space:]]*//' | sed 's/[[:space:]]*$//' | tr -d '"' | tr -d '\r')
  av=$(echo "$output" | grep -E '^appVersion:' | head -1 | sed 's/appVersion:[[:space:]]*//' | sed 's/[[:space:]]*$//' | tr -d '"' | tr -d '\r')
  echo "${cv} ${av}"
}

# Query a chart from a traditional Helm repo. Returns "version appVersion" or empty.
query_helm_repo() {
  local repo_url="$1" chart_name="$2" version_flag="${3:-}"
  local repo_alias="__vc_${chart_name}"
  ensure_helm_repo "$repo_alias" "$repo_url" "$HELM_TIMEOUT" || { echo ""; return; }

  local search_args=("$repo_alias/$chart_name" -o json)
  [[ -n "$version_flag" ]] && search_args+=(--version "$version_flag")

  local output
  output=$(run_with_timeout "$HELM_TIMEOUT" helm search repo "${search_args[@]}" 2>/dev/null) || { echo ""; return; }

  # Take the first entry whose "name" is EXACTLY this alias/chart, and read both fields
  # from that same object. Two bugs this closes:
  #   - `helm search repo X` matches every name CONTAINING X, so a sibling chart
  #     (__vc_foo/foo also matches __vc_foo/foo-extras) could sort first and be reported
  #     as this chart. `-r` cannot anchor it; its index is keyword-based.
  #   - the version and appVersion used to come from two INDEPENDENT greps over the raw
  #     JSON text, so an entry missing app_version silently paired entry 0's version with
  #     entry 1's appVersion.
  local entry cv av
  entry=$(printf '%s' "$output" \
    | tr '{' '\n' \
    | sed -n 's/[^}]*}.*/&/p' \
    | grep -F "\"name\":\"${repo_alias}/${chart_name}\"" \
    | head -1)
  [[ -n "$entry" ]] || { echo ""; return; }
  cv=$(printf '%s' "$entry" | sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p')
  av=$(printf '%s' "$entry" | sed -nE 's/.*"app_version"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p')
  echo "${cv} ${av}"
}

# Query chart versions from a git remote's tags. Returns "version" (newest) or empty.
#
# Fidelity is deliberately reduced and matches the platform resolver's git provider:
# chart versions only, no appVersion. Recovering appVersion would mean fetching
# Chart.yaml at every tag — one round trip per version — for data the delta class does
# not need. So a request for a SPECIFIC version's appVersion returns empty on purpose.
query_git() {
  local git_url="$1" version_flag="${2:-}"
  [[ -n "$version_flag" ]] && { echo ""; return; }
  command -v git >/dev/null 2>&1 || { echo ""; return; }

  local refs
  # --refs drops the ^{} dereferenced duplicates of annotated tags.
  refs=$(run_with_timeout "$HELM_TIMEOUT" git ls-remote --tags --refs "$git_url" 2>/dev/null) || { echo ""; return; }
  [[ -z "$refs" ]] && { echo ""; return; }

  # Prefix stripping uses parameter expansion, not grep/sed: a prefix like "my.chart-"
  # contains regex metacharacters and would silently over-match as a pattern.
  local candidates="" tag ver
  while IFS= read -r tag; do
    [[ -z "$tag" ]] && continue
    ver="${tag#refs/tags/}"
    if [[ -n "$TAG_PREFIX" ]]; then
      case "$ver" in
        "${TAG_PREFIX}"*) ver="${ver#"$TAG_PREFIX"}" ;;
        *) continue ;;
      esac
    else
      ver="${ver#v}"
    fi
    candidates="${candidates}${ver}
"
  done <<< "$(echo "$refs" | awk '{print $2}')"

  # Stable releases only — a prerelease or build-metadata tag is not an upgrade target.
  # Numeric sort per component, descending. `sort -V` is GNU-only, and the reverse flag
  # MUST be a per-key modifier (nr): BSD sort silently ignores a trailing -r when any
  # -k carries its own modifiers, which sorts ascending and reports the OLDEST version
  # as latest.
  local latest
  latest=$(echo "$candidates" \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -t. -k1,1nr -k2,2nr -k3,3nr \
    | head -1)
  [[ -z "$latest" ]] && { echo ""; return; }
  echo "$latest"
}

# Dispatch a version query. Returns "chartVersion|appVersion|source".
#
# HELM FIRST (safety invariant #1): the dependency's own `repository:` is queried first,
# and git tags are consulted only when that yields nothing — or when the repository is
# not a helm/OCI URL at all, which is the git-only chart case helm cannot serve. This is
# the same precedence extract.sh and discover.sh use, and the same one the platform
# resolver applies to a git upstream carrying a helm repo URL.
query_chart() {
  local repository="$1" chart_name="$2" version_flag="${3:-}"
  local result="" src=""

  if [[ "$repository" == oci://* ]]; then
    result=$(query_oci "$repository" "$chart_name" "$version_flag")
    src="$repository"
  elif [[ "$repository" == https://* ]] || [[ "$repository" == http://* ]]; then
    result=$(query_helm_repo "$repository" "$chart_name" "$version_flag")
    src="$repository"
  fi

  local cv av
  cv=$(echo "$result" | awk '{print $1}')
  av=$(echo "$result" | awk '{print $2}')
  if [[ -n "$cv" ]]; then
    echo "${cv}|${av}|${src}"
    return
  fi

  if [[ -n "$GIT_URL" ]]; then
    cv=$(query_git "$GIT_URL" "$version_flag")
    if [[ -n "$cv" ]]; then
      echo "${cv}||git:${GIT_URL}"
      return
    fi
  fi

  echo "||${src:-$repository}"
}

# Check if the latest version of a chart is deprecated.
# Returns 0 if deprecated, 1 if not.
check_deprecated() {
  local repository="$1" chart_name="$2"
  local meta=""

  if [[ "$repository" == oci://* ]]; then
    meta=$(run_with_timeout "$HELM_TIMEOUT" helm show chart "${repository}/${chart_name}" 2>/dev/null) || return 1
  elif [[ "$repository" == https://* ]] || [[ "$repository" == http://* ]]; then
    local repo_alias="__vc_${chart_name}"
    ensure_helm_repo "$repo_alias" "$repository" "$HELM_TIMEOUT" || return 1
    meta=$(run_with_timeout "$HELM_TIMEOUT" helm show chart "${repo_alias}/${chart_name}" 2>/dev/null) || return 1
  else
    return 1
  fi

  if grep -qE '^deprecated:[[:space:]]*true' <<<"$meta"; then
    return 0
  fi
  return 1
}

# Classify an empty helm answer: echo "retired" when the index answered but omits this chart.
classify_absence() {
  local repository="$1" chart_name="$2"
  # A git arm was attempted and stayed silent, so no arm is conclusive (the joinArms rule).
  [[ -n "$GIT_URL" ]] && return 0
  if [[ "$repository" != https://* ]] && [[ "$repository" != http://* ]]; then
    return 0
  fi

  local repo_alias="__vc_${chart_name}"
  # A fresh add, not ensure_helm_repo: this needs the live index, and add also re-binds the alias.
  run_with_timeout "$HELM_TIMEOUT" helm repo add "$repo_alias" "$repository" --force-update >/dev/null 2>&1 || return 0

  local listing names
  # --devel: helm hides a chart whose index versions are all pre-release, faking a withdrawal.
  listing=$(run_with_timeout "$HELM_TIMEOUT" helm search repo "${repo_alias}/" --devel -o json \
    2>/dev/null) || return 0
  # Names only: a brace in a description breaks object splitting; "name": cannot occur in a value.
  names=$(printf '%s' "$listing" \
    | grep -oE '"name"[[:space:]]*:[[:space:]]*"[^"]*"' \
    | sed -E 's/^"name"[[:space:]]*:[[:space:]]*"//' \
    | sed 's/"$//' \
    | grep -F "${repo_alias}/" || true)
  # No sibling entry means an empty or absent index, not a served one that dropped this chart.
  [[ -n "$names" ]] || return 0
  # -x: an exact whole-name match, so a substring sibling is not mistaken for this chart.
  if grep -qxF "${repo_alias}/${chart_name}" <<<"$names"; then
    return 0
  fi
  echo "retired"
}

# Coerce one semver component to an integer: drop any pre-release/build suffix, keep
# digits, default to 0. 10# forces base 10 so a zero-padded component is not read as octal.
_vnum() {
  local v="${1:-0}"
  v="${v%%[-+]*}"
  v="${v//[!0-9]/}"
  [[ -n "$v" ]] || v=0
  printf '%s' "$((10#$v))"
}

# SemVer prerelease precedence for two prerelease strings (no leading "-"): prints lt, eq or gt.
# Dot-separated identifiers, compared left to right: numeric ones numerically and below
# alphanumeric ones, alphanumeric ones in ASCII order; a shorter list that is a prefix is lower.
_prerelease_cmp() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, x, "."); nb = split(b, y, ".")
    for (i = 1; i <= na && i <= nb; i++) {
      xn = (x[i] ~ /^[0-9]+$/); yn = (y[i] ~ /^[0-9]+$/)
      if (xn && yn) { if (x[i] + 0 < y[i] + 0) { print "lt"; exit } if (x[i] + 0 > y[i] + 0) { print "gt"; exit } }
      else if (xn) { print "lt"; exit }
      else if (yn) { print "gt"; exit }
      else if (x[i] < y[i]) { print "lt"; exit }
      else if (x[i] > y[i]) { print "gt"; exit }
    }
    print (na < nb ? "lt" : (na > nb ? "gt" : "eq"))
  }'
}

# Compare two semver strings NUMERICALLY, reporting magnitude AND direction.
# Returns: same | patch | minor | major  (current is BEHIND latest)
#          ahead                          (current is NEWER than latest)
#
# The components used to be compared as STRINGS for inequality only, which had two
# consequences: 3.4.10 vs 3.4.7 reported "patch" in BOTH directions, so the function could
# not distinguish an upgrade from a downgrade — and every label and exit code downstream
# derives from it. `/helm-watch` compensated for that in prose, which was evidence of the
# bug rather than a fix.
compare_versions() {
  local current="$1" latest="$2"
  [[ "$current" == "$latest" ]] && { echo "same"; return; }
  # Prerelease, without build metadata (which SemVer ignores): 1.2.3-rc.1+b5 -> rc.1
  local c_pre="" l_pre=""
  [[ "${current%%+*}" == *-* ]] && c_pre="${current%%+*}" && c_pre="${c_pre#*-}"
  [[ "${latest%%+*}" == *-* ]] && l_pre="${latest%%+*}" && l_pre="${l_pre#*-}"
  local c_maj c_min c_micro l_maj l_min l_micro
  IFS='.' read -r c_maj c_min c_micro <<< "$current"
  IFS='.' read -r l_maj l_min l_micro <<< "$latest"
  c_maj=$(_vnum "$c_maj"); c_min=$(_vnum "$c_min"); c_micro=$(_vnum "$c_micro")
  l_maj=$(_vnum "$l_maj"); l_min=$(_vnum "$l_min"); l_micro=$(_vnum "$l_micro")
  if   [[ "$c_maj" -lt "$l_maj" ]]; then echo "major"
  elif [[ "$c_maj" -gt "$l_maj" ]]; then echo "ahead"
  elif [[ "$c_min" -lt "$l_min" ]]; then echo "minor"
  elif [[ "$c_min" -gt "$l_min" ]]; then echo "ahead"
  elif [[ "$c_micro" -lt "$l_micro" ]]; then echo "patch"
  elif [[ "$c_micro" -gt "$l_micro" ]]; then echo "ahead"
  # Same X.Y.Z: a prerelease sorts BELOW its release (1.2.3-rc.1 < 1.2.3), so it is a patch behind.
  elif [[ -z "$c_pre" && -z "$l_pre" ]]; then echo "same"
  elif [[ -n "$c_pre" && -z "$l_pre" ]]; then echo "patch"
  elif [[ -z "$c_pre" && -n "$l_pre" ]]; then echo "ahead"
  else
    case "$(_prerelease_cmp "$c_pre" "$l_pre")" in
      lt) echo "patch" ;;
      gt) echo "ahead" ;;
      *)  echo "same" ;;
    esac
  fi
}

# ──────────────────────────────────────────────────────────────────────────────
# Process each discovered dependency
# ──────────────────────────────────────────────────────────────────────────────
declare -a RESULTS=()   # Each: dir|dep|cur_cv|cur_av|lat_cv|lat_av|status
MAX_EXIT=0

for entry in "${DISCOVERED[@]}"; do
  IFS='|' read -r rel_dir dep_name cur_ver repository <<< "$entry"

  # Query current appVersion
  cur_result=$(query_chart "$repository" "$dep_name" "$cur_ver")
  IFS='|' read -r _ cur_av _ <<< "$cur_result"
  [[ -z "$cur_av" ]] && cur_av="n/a"

  # Query latest. source_used is the source that actually answered — helm or git — so a
  # report never implies the helm repo served a version the git fallback found.
  lat_result=$(query_chart "$repository" "$dep_name" "")
  IFS='|' read -r lat_cv lat_av source_used <<< "$lat_result"
  [[ -z "$source_used" ]] && source_used="$repository"

  if [[ -n "$lat_cv" ]]; then
    status=$(compare_versions "$cur_ver" "$lat_cv")
    case "$status" in
      patch|minor) [[ $MAX_EXIT -lt 10 ]] && MAX_EXIT=10 ;;
      major)       [[ $MAX_EXIT -lt 20 ]] && MAX_EXIT=20 ;;
    esac
  else
    lat_cv="n/a"
    lat_av="n/a"
    status="unreachable"
    # An index that answered and does not list the chart is a withdrawal, not a transient failure.
    absence_class=$(classify_absence "$repository" "$dep_name") || absence_class=""
    if [[ "$absence_class" == "retired" ]]; then
      status="retired"
    else
      # No answer is not "up to date": exit 0 would tell the caller there is nothing newer.
      [[ $MAX_EXIT -lt 1 ]] && MAX_EXIT=1
    fi
  fi

  # Check if the latest version is deprecated
  # (no `local` here — this loop is at top level; `local` outside a function aborts under set -e)
  is_deprecated=false
  # A withdrawn chart cannot answer `helm show chart`, so retirement forces the flag.
  if [[ "$status" == "retired" ]] || check_deprecated "$repository" "$dep_name"; then
    is_deprecated=true
    [[ $MAX_EXIT -lt 30 ]] && MAX_EXIT=30
  fi

  [[ -z "$lat_av" ]] && lat_av="n/a"

  RESULTS+=("${rel_dir}|${dep_name}|${cur_ver}|${cur_av}|${lat_cv}|${lat_av}|${status}|${source_used}|${is_deprecated}")
done

# ──────────────────────────────────────────────────────────────────────────────
# Output: TABLE
# ──────────────────────────────────────────────────────────────────────────────
output_table() {
  echo "=== Helm Version Report ==="
  echo ""

  local prev_dir=""
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r rel_dir dep cur_cv cur_av lat_cv lat_av status repo is_deprecated <<< "$r"

    # Print chart dir header when it changes
    if [[ "$rel_dir" != "$prev_dir" ]]; then
      [[ -n "$prev_dir" ]] && echo ""
      echo "${rel_dir}/Chart.yaml"
      prev_dir="$rel_dir"
    fi

    echo "  ${dep} (${repo})"

    # Status indicator
    local indicator=""
    case "$status" in
      same)        indicator="= up to date" ;;
      patch)       indicator="^ patch available" ;;
      minor)       indicator="^ minor upgrade" ;;
      major)       indicator="^ major upgrade" ;;
      # Deployed is NEWER than the newest upstream version we can see. Not an upgrade, and
      # not "up to date" either — it usually means upstream yanked or re-tagged a release,
      # which is worth surfacing rather than flattening into "=".
      ahead)       indicator="v deployed is ahead of upstream" ;;
      unreachable) indicator="! upstream unreachable" ;;
      # The index answered and does not list this chart: withdrawn upstream, not a network fault.
      retired)     indicator="x withdrawn from upstream index" ;;
    esac

    printf "    Current: %-10s (app: %s)\n" "$cur_cv" "$cur_av"
    printf "    Latest:  %-10s (app: %s)  %s\n" "$lat_cv" "$lat_av" "$indicator"

    if [[ "$status" == "retired" ]]; then
      echo "    ⚠️  RETIRED — upstream index no longer lists this chart"
    elif [[ "$is_deprecated" == "true" ]]; then
      echo "    ⚠️  DEPRECATED — chart is marked deprecated upstream"
    fi
  done
  echo ""
}

# ──────────────────────────────────────────────────────────────────────────────
# Output: BRIEF
# ──────────────────────────────────────────────────────────────────────────────
output_brief() {
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r rel_dir dep cur_cv cur_av lat_cv lat_av status repo is_deprecated <<< "$r"
    local tag
    case "$status" in
      same)        tag="UP-TO-DATE" ;;
      patch)       tag="PATCH" ;;
      minor)       tag="MINOR" ;;
      major)       tag="MAJOR" ;;
      ahead)       tag="AHEAD-OF-UPSTREAM" ;;
      unreachable) tag="UNREACHABLE" ;;
      retired)     tag="RETIRED" ;;
    esac
    [[ "$is_deprecated" == "true" ]] && tag="${tag}|DEPRECATED"
    echo "${rel_dir}/:${dep} ${cur_cv}(${cur_av}) -> ${lat_cv}(${lat_av}) [${tag}]"
  done
}

# ──────────────────────────────────────────────────────────────────────────────
# Output: JSON
# ──────────────────────────────────────────────────────────────────────────────
output_json() {
  local first=true
  echo "["
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r rel_dir dep cur_cv cur_av lat_cv lat_av status repo is_deprecated <<< "$r"
    [[ "$first" == "true" ]] || echo ","
    first=false
    cat <<ENTRY
  {
    "chartDir": "${rel_dir}/",
    "dependency": "${dep}",
    "repository": "${repo}",
    "current": { "chartVersion": "${cur_cv}", "appVersion": "${cur_av}" },
    "latest": { "chartVersion": "${lat_cv}", "appVersion": "${lat_av}" },
    "status": "${status}",
    "deprecated": ${is_deprecated}
  }
ENTRY
  done
  echo "]"
}

# ──────────────────────────────────────────────────────────────────────────────
# Dispatch
# ──────────────────────────────────────────────────────────────────────────────
case "$FORMAT" in
  table) output_table ;;
  brief) output_brief ;;
  json)  output_json ;;
esac

exit "$MAX_EXIT"
