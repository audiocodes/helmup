#!/usr/bin/env bash
#
# inspect-chart.sh — Auto-detect Helm chart metadata for profile generation
#
# Inspects an upstream Helm chart repository and outputs structured JSON
# with everything needed to pre-fill a helm-upgrade profile. The calling
# agent uses this output to generate the profile interactively with the user.
#
# Supports three source types:
#   - Git repository (clone and inspect)
#   - OCI registry (helm show chart)
#   - Already-cloned local repo
#
# Usage:
#   ./inspect-chart.sh --repo-url https://github.com/<org>/<helm-repo>.git
#   ./inspect-chart.sh --repo-url https://github.com/<org>/<helm-repo>.git --chart-subpath charts/<chart-name>
#   ./inspect-chart.sh --oci oci://ghcr.io/<org>/<helm-repo> --chart-name <chart-name>
#   ./inspect-chart.sh --repo-path ./upgrade/<helm-repo>
#   ./inspect-chart.sh --repo-path ./upgrade/<helm-repo> --chart-subpath charts/<chart-name>
#
# Exit codes:
#   0 — Success
#   1 — Invalid arguments
#   2 — Clone/fetch failed
#   3 — No Chart.yaml found
#   4 — helm CLI not available (OCI mode only)

set -euo pipefail

# --- Defaults ---

REPO_URL=""
OCI_URL=""
HELM_REPO_URL=""
REPO_PATH=""
CHART_SUBPATH=""
CHART_NAME=""
CLONE_DIR=""
CLEANUP_CLONE=false
VERBOSE=false
MAX_TAGS=20

# --- Helpers ---

log() {
  [[ "$VERBOSE" == true ]] && echo "[DEBUG] $*" >&2 || true
}

error() {
  echo "Error: $*" >&2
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

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Inspect an upstream Helm chart and output metadata as JSON.
The output is used by the agent to pre-fill a helm-upgrade profile.

Source (one required):
  --repo-url URL          Git repository URL to clone and inspect.
  --oci URL               OCI registry base URL (e.g., oci://ghcr.io/<org>/<helm-repo>).
                          Requires --chart-name.
  --helm-repo URL         Helm repository URL (e.g., https://<org>.github.io/<helm-repo>).
                          Requires --chart-name. Preferred over --repo-url for public charts.
  --repo-path PATH        Path to an already-cloned git repository.

Options:
  --chart-subpath PATH    Path to chart directory inside the repo (e.g., charts/<chart-name>).
                          If omitted, auto-detected by scanning for Chart.yaml files.
  --chart-name NAME       Chart name (required for --oci, optional otherwise).
  --max-tags N            Max recent tags to list. Default: 20.
  -v, --verbose           Verbose output to stderr.
  -h, --help              Show this help.

Output:
  JSON object with chart metadata, detected tag prefix, values keys, etc.
EOF
}

# JSON-escape a string
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/}"
  s="${s//$'\t'/\\t}"
  echo -n "$s"
}

# --- Argument parsing ---

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)     usage; exit 0 ;;
    -v|--verbose)  VERBOSE=true; shift ;;
    --repo-url)
      [[ $# -lt 2 ]] && { error "--repo-url requires an argument"; exit 1; }
      REPO_URL="$2"; shift 2 ;;
    --oci)
      [[ $# -lt 2 ]] && { error "--oci requires an argument"; exit 1; }
      OCI_URL="$2"; shift 2 ;;
    --helm-repo)
      [[ $# -lt 2 ]] && { error "--helm-repo requires an argument"; exit 1; }
      HELM_REPO_URL="$2"; shift 2 ;;
    --repo-path)
      [[ $# -lt 2 ]] && { error "--repo-path requires an argument"; exit 1; }
      REPO_PATH="$2"; shift 2 ;;
    --chart-subpath)
      [[ $# -lt 2 ]] && { error "--chart-subpath requires an argument"; exit 1; }
      CHART_SUBPATH="$2"; shift 2 ;;
    --chart-name)
      [[ $# -lt 2 ]] && { error "--chart-name requires an argument"; exit 1; }
      CHART_NAME="$2"; shift 2 ;;
    --max-tags)
      [[ $# -lt 2 ]] && { error "--max-tags requires an argument"; exit 1; }
      MAX_TAGS="$2"; shift 2 ;;
    *)
      error "Unknown argument: $1"; usage >&2; exit 1 ;;
  esac
done

# --- Validate ---

source_count=0
[[ -n "$REPO_URL" ]] && ((source_count++)) || true
[[ -n "$OCI_URL" ]] && ((source_count++)) || true
[[ -n "$HELM_REPO_URL" ]] && ((source_count++)) || true
[[ -n "$REPO_PATH" ]] && ((source_count++)) || true

if [[ $source_count -eq 0 ]]; then
  error "One of --repo-url, --oci, --helm-repo, or --repo-path is required"
  usage >&2
  exit 1
fi
if [[ $source_count -gt 1 ]]; then
  error "Only one of --repo-url, --oci, --helm-repo, or --repo-path allowed"
  exit 1
fi

if [[ -n "$OCI_URL" && -z "$CHART_NAME" ]]; then
  error "--chart-name is required when using --oci"
  exit 1
fi

if [[ -n "$HELM_REPO_URL" && -z "$CHART_NAME" ]]; then
  error "--chart-name is required when using --helm-repo"
  exit 1
fi

# ============================================================================
# OCI MODE
# ============================================================================

if [[ -n "$OCI_URL" ]]; then
  if ! command -v helm >/dev/null 2>&1; then
    error "helm CLI is required for OCI inspection"
    exit 4
  fi

  log "Querying OCI: ${OCI_URL}/${CHART_NAME}"
  oci_output=$(helm show chart "${OCI_URL}/${CHART_NAME}" 2>/dev/null) || {
    error "Failed to query ${OCI_URL}/${CHART_NAME}"
    exit 2
  }

  oci_chart_name=$(echo "$oci_output" | grep -m1 '^name:' | cut -d: -f2 | xargs)
  oci_version=$(echo "$oci_output" | grep -m1 '^version:' | cut -d: -f2 | xargs)
  oci_app_version=$(echo "$oci_output" | grep -m1 '^appVersion:' | cut -d: -f2 | xargs)
  oci_description=$(echo "$oci_output" | grep -m1 '^description:' | sed 's/^description:[[:space:]]*//')

  # Get values top-level keys
  oci_values=$(helm show values "${OCI_URL}/${CHART_NAME}" 2>/dev/null) || oci_values=""
  values_keys=""
  image_paths=""

  if [[ -n "$oci_values" ]]; then
    values_keys=$(echo "$oci_values" | grep -E '^\w' | cut -d: -f1 | sort -u | head -30)
    # Detect image tag paths
    image_paths=$(echo "$oci_values" | grep -B5 'tag:' | grep -E '^\w|^  \w' | grep -v '#' | head -10 || true)
  fi

  # Build JSON
  cat <<JSONEOF
{
  "source": "oci",
  "chart": {
    "name": "$(json_escape "${oci_chart_name:-$CHART_NAME}")",
    "description": "$(json_escape "${oci_description:-}")"
  },
  "upstream": {
    "repoType": "oci",
    "repoUrl": "$(json_escape "$OCI_URL")",
    "chartName": "$(json_escape "$CHART_NAME")"
  },
  "currentVersion": {
    "chart": "$(json_escape "${oci_version:-unknown}")",
    "app": "$(json_escape "${oci_app_version:-unknown}")"
  },
  "valuesTopLevelKeys": [$(echo "$values_keys" | while IFS= read -r k; do [[ -n "$k" ]] && printf '"%s",' "$(json_escape "$k")"; done | sed 's/,$//')],
  "detectedImageContext": "$(json_escape "$image_paths")",
  "tags": {
    "note": "OCI registries do not support tag listing via helm CLI. Use the registry UI or API to browse available versions."
  }
}
JSONEOF
  exit 0
fi

# ============================================================================
# HELM REPO MODE
# ============================================================================

if [[ -n "$HELM_REPO_URL" ]]; then
  if ! command -v helm >/dev/null 2>&1; then
    error "helm CLI is required for helm-repo inspection"
    exit 4
  fi

  REPO_ALIAS="_helm-upgrade-${CHART_NAME}"

  log "Ensuring helm repo: ${HELM_REPO_URL} as ${REPO_ALIAS}"
  echo "Ensuring helm repository..." >&2
  # Source shared helm repo helper (idempotent — never removes repos)
  if ! _source_helm_repo_helper || ! ensure_helm_repo "$REPO_ALIAS" "$HELM_REPO_URL"; then
    error "Failed to add helm repo ${HELM_REPO_URL}. If this is a private repo, try using --repo-url with git instead."
    exit 2
  fi

  log "Querying chart: ${REPO_ALIAS}/${CHART_NAME}"
  hr_output=$(helm show chart "${REPO_ALIAS}/${CHART_NAME}" 2>/dev/null) || {
    error "Failed to query ${REPO_ALIAS}/${CHART_NAME} from helm repo"
    exit 2
  }

  hr_chart_name=$(echo "$hr_output" | grep -m1 '^name:' | cut -d: -f2 | xargs)
  hr_version=$(echo "$hr_output" | grep -m1 '^version:' | cut -d: -f2 | xargs)
  hr_app_version=$(echo "$hr_output" | grep -m1 '^appVersion:' | cut -d: -f2 | xargs)
  hr_description=$(echo "$hr_output" | grep -m1 '^description:' | sed 's/^description:[[:space:]]*//')
  hr_deprecated=false
  if grep -q '^deprecated:[[:space:]]*true' <<<"$hr_output"; then
    hr_deprecated=true
  fi

  # Get dependencies from chart metadata
  hr_deps=""
  if grep -q '^dependencies:' <<<"$hr_output"; then
    hr_deps=$(echo "$hr_output" | awk '
      /^dependencies:/ { in_deps=1; next }
      in_deps && /^[^ ]/ { in_deps=0 }
      in_deps && /- name:/ {
        if (name != "") {
          printf "%s{\"name\": \"%s\", \"version\": \"%s\", \"repository\": \"%s\"}", sep, name, ver, repo
          sep=","
        }
        name=""; ver=""; repo=""
        val=$0; sub(/.*- name:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val); gsub(/"/, "", val)
        name=val
      }
      in_deps && !/- name:/ && /version:/ {
        val=$0; sub(/.*version:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val); gsub(/"/, "", val)
        ver=val
      }
      in_deps && /repository:/ {
        val=$0; sub(/.*repository:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val); gsub(/"/, "", val)
        repo=val
      }
      END {
        if (name != "") {
          printf "%s{\"name\": \"%s\", \"version\": \"%s\", \"repository\": \"%s\"}", sep, name, ver, repo
        }
      }
    ' 2>/dev/null)
  fi

  # Get values top-level keys
  hr_values=$(helm show values "${REPO_ALIAS}/${CHART_NAME}" 2>/dev/null) || hr_values=""
  values_keys=""
  image_paths=""

  if [[ -n "$hr_values" ]]; then
    values_keys=$(echo "$hr_values" | grep -E '^\w' | cut -d: -f1 | sort -u | head -40)
    # Detect image tag paths
    image_paths=$(awk '
      /^[a-zA-Z]/ { section=$1; gsub(/:.*/, "", section) }
      /^  image:/ || /^  repository:/ { img_section=section }
      /^    tag:/ || /^  tag:/ {
        if (img_section != "") {
          print img_section ".image.tag"
          img_section=""
        }
      }
      /^global:/ { in_global=1 }
      in_global && /^  image:/ { in_global_image=1 }
      in_global_image && /tag:/ { print "global.image.tag"; in_global_image=0; in_global=0 }
      /^[a-zA-Z]/ && !/^global:/ { in_global=0; in_global_image=0 }
    ' <<< "$hr_values" 2>/dev/null | sort -u)

    if [[ -z "$image_paths" ]]; then
      if grep -q 'global:' <<< "$hr_values" && grep -A5 'global:' <<< "$hr_values" | grep -q 'image:'; then
        image_paths="global.image.tag"
      fi
    fi
  fi

  # Get version list from helm search repo.
  #
  # `helm search repo X` matches every entry whose name CONTAINS X — a keyword index, not
  # an exact lookup, and `-r` cannot anchor it (anchors never match). Two shapes bite:
  #   - a shorter alias for the same URL (searching `argo-cd/argo-cd` also matches
  #     `_helm-upgrade-argo-cd/argo-cd`, returning every version twice). This script is
  #     safe from that one only because REPO_ALIAS is always the LONG `_helm-upgrade-*`
  #     form, which nothing contains — do not "simplify" it to the short name.
  #   - a sibling chart whose name extends this one (`<alias>/foo` also matches
  #     `<alias>/foo-extras`), which no alias choice avoids.
  # Filtering on each entry's own "name" closes both. It matters more here than anywhere
  # else: these results are iterated into `tags.recent` and counted into `totalCount`, both
  # of which land in a PERSISTED profile, so a wrong number outlives the run.
  hr_versions_json=$(helm search repo "${REPO_ALIAS}/${CHART_NAME}" --versions -o json 2>/dev/null) || hr_versions_json="[]"
  _want_name="${REPO_ALIAS}/${CHART_NAME}"

  # Extract recent versions as JSON array
  versions_json=""
  if [[ -n "$hr_versions_json" && "$hr_versions_json" != "[]" ]]; then
    versions_json=$(echo "$hr_versions_json" | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
    want = sys.argv[2]
    data = [e for e in data if e.get("name") == want]
    entries = []
    for i, e in enumerate(data[:int(sys.argv[1])]) :
        entries.append(json.dumps({"chartVersion": e.get("version",""), "appVersion": e.get("app_version","")}))
    print(",".join(entries))
except:
    pass
' "$MAX_TAGS" "$_want_name" 2>/dev/null) || true
  fi

  # If python3 not available, fall back to sed parsing (BSD-safe: no grep -P, no \s)
  if [[ -z "$versions_json" && -n "$hr_versions_json" && "$hr_versions_json" != "[]" ]]; then
    versions_json=$(echo "$hr_versions_json" | tr '{' '\n' | sed -n 's/[^}]*}.*/&/p' | grep -F "\"name\":\"${_want_name}\"" | head -n "$MAX_TAGS" | while IFS= read -r entry; do
      cv=$(echo "$entry" | sed -nE 's/.*"version"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' || true)
      av=$(echo "$entry" | sed -nE 's/.*"app_version"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' || true)
      [[ -n "$cv" ]] && printf '{"chartVersion":"%s","appVersion":"%s"},' "$(json_escape "$cv")" "$(json_escape "$av")"
    done | sed 's/,$//')
  fi

  # Format values keys as JSON array
  values_json=""
  if [[ -n "$values_keys" ]]; then
    values_json=$(echo "$values_keys" | while IFS= read -r k; do
      [[ -n "$k" ]] && printf '"%s",' "$(json_escape "$k")"
    done | sed 's/,$//')
  fi

  # Format image tag paths
  image_json=""
  if [[ -n "$image_paths" ]]; then
    image_json=$(echo "$image_paths" | while IFS= read -r p; do
      [[ -n "$p" ]] && printf '"%s",' "$(json_escape "$p")"
    done | sed 's/,$//')
  fi

  cat <<JSONEOF
{
  "source": "helm-repo",
  "chart": {
    "name": "$(json_escape "${hr_chart_name:-$CHART_NAME}")",
    "description": "$(json_escape "${hr_description:-}")"
  },
  "upstream": {
    "repoType": "helm-repo",
    "helmRepoUrl": "$(json_escape "$HELM_REPO_URL")",
    "helmRepoName": "$(json_escape "$CHART_NAME")"
  },
  "currentVersion": {
    "chart": "$(json_escape "${hr_version:-unknown}")",
    "app": "$(json_escape "${hr_app_version:-unknown}")"
  },
  "deprecated": ${hr_deprecated},
  "tags": {
    "detectedPrefix": "",
    "totalCount": $(echo "$hr_versions_json" | python3 -c 'import sys,json; want=sys.argv[1]; print(len([e for e in json.load(sys.stdin) if e.get("name")==want]))' "$_want_name" 2>/dev/null || echo 0),
    "recent": [${versions_json}]
  },
  "valuesTopLevelKeys": [${values_json}],
  "detectedImageTagPaths": [${image_json}],
  "dependencies": [${hr_deps}],
  "suggestedProfile": {
    "helmRepoUrl": "$(json_escape "$HELM_REPO_URL")",
    "helmRepoName": "$(json_escape "$CHART_NAME")",
    "extractionNamePattern": "$(json_escape "$CHART_NAME")-{chartVersion}",
    "valuesFilePattern": "new-values-{env}-v{appVersion}.yaml",
    "backupPattern": "charts/$(json_escape "$CHART_NAME")-{env}-backup-{chartVersion}"
  }
}
JSONEOF
  exit 0
fi

# ============================================================================
# GIT MODE (--repo-url or --repo-path)
# ============================================================================

# Clone if needed
if [[ -n "$REPO_URL" ]]; then
  CLONE_DIR=$(mktemp -d)
  CLEANUP_CLONE=true
  REPO_PATH="$CLONE_DIR/repo"

  log "Cloning ${REPO_URL} into ${REPO_PATH}"
  echo "Cloning repository..." >&2
  if ! git clone --quiet "${REPO_URL}" "${REPO_PATH}" 2>/dev/null; then
    error "Failed to clone ${REPO_URL}"
    [[ "$CLEANUP_CLONE" == true ]] && rm -rf "$CLONE_DIR"
    exit 2
  fi
  echo "Clone complete." >&2
fi

# Cleanup trap
_chart_list_tmp=""
cleanup() {
  [[ "$CLEANUP_CLONE" == true && -n "$CLONE_DIR" ]] && rm -rf "$CLONE_DIR"
  [[ -n "$_chart_list_tmp" ]] && rm -f "$_chart_list_tmp"
}
trap cleanup EXIT INT TERM

# Verify repo
if [[ ! -d "$REPO_PATH" ]]; then
  error "Repository path does not exist: $REPO_PATH"
  exit 2
fi
if ! git -C "$REPO_PATH" rev-parse --git-dir >/dev/null 2>&1; then
  error "Not a git repository: $REPO_PATH"
  exit 2
fi

# --- Step 1: Find Chart.yaml files ---

if [[ -n "$CHART_SUBPATH" ]]; then
  # User specified the chart subpath
  if [[ ! -f "${REPO_PATH}/${CHART_SUBPATH}/Chart.yaml" ]]; then
    error "No Chart.yaml found at ${CHART_SUBPATH}/ in the repository"
    exit 3
  fi
  CHART_DIRS=("$CHART_SUBPATH")
else
  # Auto-detect: find Chart.yaml files, exclude sub-chart dependencies and test fixtures.
  # Sub-chart deps live under <chart>/charts/<dep>/Chart.yaml — these have a parent
  # directory named "charts" that itself sits under another chart directory containing
  # a Chart.yaml. We exclude those by filtering out paths where "charts" appears as
  # both a top-level AND a nested segment (i.e., */charts/*/charts/*).
  log "Scanning for Chart.yaml files..."
  _chart_list_tmp=$(mktemp)
  find "$REPO_PATH" -name Chart.yaml \
    -not -path "*/node_modules/*" \
    -not -path "*/.git/*" \
    -not -path "*/ci/*" \
    -not -path "*/test*/*" \
    2>/dev/null \
  | while IFS= read -r f; do
      # Get path relative to repo root
      rel="${f#"$REPO_PATH"/}"
      # Skip sub-chart dependencies: count how many "charts" path segments exist.
      # E.g., "charts/<chart-name>/Chart.yaml" has 1, while
      # "charts/<chart-name>/charts/redis/Chart.yaml" has 2 (and is a dep chart).
      charts_segments=0
      IFS='/' read -ra parts <<< "$rel"
      for part in "${parts[@]}"; do
        [[ "$part" == "charts" ]] && charts_segments=$((charts_segments + 1))
      done
      [[ $charts_segments -ge 2 ]] && continue
      dirname "$rel"
    done \
  | sort -u > "$_chart_list_tmp" || true
  # bash-3.2-safe replacement for `mapfile -t CHART_DIRS < file`
  CHART_DIRS=()
  while IFS= read -r _chart_line; do
    [[ -n "$_chart_line" ]] && CHART_DIRS+=("$_chart_line")
  done < "$_chart_list_tmp"
  rm -f "$_chart_list_tmp"

  if [[ ${#CHART_DIRS[@]} -eq 0 ]]; then
    error "No Chart.yaml files found in the repository"
    exit 3
  fi

  log "Found ${#CHART_DIRS[@]} chart(s): ${CHART_DIRS[*]}"
fi

# --- Step 2: Read chart metadata for each discovered chart ---

declare -a CHART_ENTRIES=()

for chart_dir in "${CHART_DIRS[@]}"; do
  chart_yaml="${REPO_PATH}/${chart_dir}/Chart.yaml"
  [[ ! -f "$chart_yaml" ]] && continue

  c_name=$(grep -m1 '^name:' "$chart_yaml" | cut -d: -f2 | xargs) || true
  c_version=$(grep -m1 '^version:' "$chart_yaml" | cut -d: -f2 | xargs) || true
  c_app_version=$(grep -m1 '^appVersion:' "$chart_yaml" | cut -d: -f2 | xargs) || true
  c_description=$(grep -m1 '^description:' "$chart_yaml" | sed 's/^description:[[:space:]]*//' | xargs) || true

  # Apply chart-name filter if provided
  [[ -n "$CHART_NAME" && "$c_name" != "$CHART_NAME" ]] && continue

  CHART_ENTRIES+=("${chart_dir}|${c_name}|${c_version}|${c_app_version}|${c_description}")
done

if [[ ${#CHART_ENTRIES[@]} -eq 0 ]]; then
  if [[ -n "$CHART_NAME" ]]; then
    error "No chart named '${CHART_NAME}' found in the repository"
  else
    error "No valid Chart.yaml files found"
  fi
  exit 3
fi

# If multiple charts and no filter, pick based on user hint or list all
if [[ ${#CHART_ENTRIES[@]} -gt 1 && -z "$CHART_NAME" && -z "$CHART_SUBPATH" ]]; then
  # Output all discovered charts so the agent can ask the user to pick
  echo "{" 
  echo "  \"source\": \"git\","
  echo "  \"multipleChartsFound\": true,"
  echo "  \"repoUrl\": \"$(json_escape "${REPO_URL:-$REPO_PATH}")\","
  echo "  \"charts\": ["
  first=true
  for entry in "${CHART_ENTRIES[@]}"; do
    IFS='|' read -r dir name ver appver desc <<< "$entry"
    [[ "$first" == "true" ]] || echo ","
    first=false
    printf '    {"subpath": "%s", "name": "%s", "version": "%s", "appVersion": "%s", "description": "%s"}' \
      "$(json_escape "$dir")" "$(json_escape "$name")" "$(json_escape "$ver")" \
      "$(json_escape "$appver")" "$(json_escape "$desc")"
  done
  echo ""
  echo "  ],"
  echo "  \"hint\": \"Multiple charts found. Re-run with --chart-subpath or --chart-name to select one.\""
  echo "}"
  exit 0
fi

# --- Single chart selected ---

IFS='|' read -r sel_dir sel_name sel_version sel_app_version sel_description <<< "${CHART_ENTRIES[0]}"
chart_yaml="${REPO_PATH}/${sel_dir}/Chart.yaml"

log "Selected chart: ${sel_name} at ${sel_dir}"

# --- Step 3: Detect tag prefix ---

log "Analyzing git tags..."
all_tags=$(git -C "$REPO_PATH" tag -l --sort=-version:refname 2>/dev/null) || all_tags=""

detected_prefix=""
matching_tags=""
tag_count=0

if [[ -n "$all_tags" ]]; then
  # Try common prefixes: <chart-name>-, <chart-name>/, <chart-name>-v
  for candidate_prefix in "${sel_name}-" "${sel_name}/" "${sel_name}-v"; do
    # `|| true`, never `|| echo 0`: grep -c already prints 0 on no match AND exits 1, so
    # the echo would fire too and count would be "0\n0" — which breaks the [[ ]] below.
    count=$(echo "$all_tags" | grep -c "^${candidate_prefix}" 2>/dev/null || true)
    [[ -n "$count" ]] || count=0
    if [[ $count -ge 2 ]]; then
      detected_prefix="$candidate_prefix"
      matching_tags=$(echo "$all_tags" | grep "^${candidate_prefix}" | head -n "$MAX_TAGS")
      tag_count=$count
      log "Detected tag prefix: '${detected_prefix}' (${count} tags)"
      break
    fi
  done

  # If no prefix-based match, try to detect from tag patterns
  if [[ -z "$detected_prefix" ]]; then
    # Look for tags containing the chart name
    name_tags=$(echo "$all_tags" | grep -i "${sel_name}" | head -n "$MAX_TAGS")
    if [[ -n "$name_tags" ]]; then
      # Try to extract common prefix from the first tag
      first_tag=$(echo "$name_tags" | head -1)
      # Remove trailing version number to find the prefix
      candidate=$(echo "$first_tag" | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+.*$//')
      if [[ -n "$candidate" ]]; then
        count=$(echo "$all_tags" | grep -c "^${candidate}" 2>/dev/null || true)
        [[ -n "$count" ]] || count=0
        if [[ $count -ge 2 ]]; then
          detected_prefix="$candidate"
          matching_tags=$(echo "$all_tags" | grep "^${candidate}" | head -n "$MAX_TAGS")
          tag_count=$count
        fi
      fi
    fi
  fi

  # Fallback: if still nothing, just list all tags
  if [[ -z "$detected_prefix" ]]; then
    matching_tags=$(echo "$all_tags" | head -n "$MAX_TAGS")
    tag_count=$(echo "$all_tags" | wc -l)
  fi
fi

# --- Step 4: Read values.yaml top-level keys ---

values_yaml="${REPO_PATH}/${sel_dir}/values.yaml"
values_keys=""
image_tag_paths=""

if [[ -f "$values_yaml" ]]; then
  # Top-level keys
  values_keys=$(grep -E '^\w' "$values_yaml" | cut -d: -f1 | sort -u | head -40)

  # Detect image tag path patterns
  # Look for `tag:` under sections that have `image:` or `repository:`
  image_tag_paths=$(awk '
    /^[a-zA-Z]/ { section=$1; gsub(/:.*/, "", section) }
    /^  image:/ || /^  repository:/ { img_section=section }
    /^    tag:/ || /^  tag:/ {
      if (img_section != "") {
        print img_section ".image.tag"
        img_section=""
      }
    }
    /^global:/ { in_global=1 }
    in_global && /^  image:/ { in_global_image=1 }
    in_global_image && /tag:/ { print "global.image.tag"; in_global_image=0; in_global=0 }
    /^[a-zA-Z]/ && !/^global:/ { in_global=0; in_global_image=0 }
  ' "$values_yaml" 2>/dev/null | sort -u)

  # Fallback: simple grep for global.image.tag pattern
  if [[ -z "$image_tag_paths" ]]; then
    if grep -q 'global:' "$values_yaml" && grep -A5 'global:' "$values_yaml" | grep -q 'image:'; then
      image_tag_paths="global.image.tag"
    elif grep -q '  tag:' "$values_yaml"; then
      image_tag_paths="(detected tag: fields — review values.yaml for exact path)"
    fi
  fi
fi

# --- Step 5: Detect dependencies ---

deps_json=""
if grep -q '^dependencies:' "$chart_yaml" 2>/dev/null; then
  deps_json=$(awk '
    /^dependencies:/ { in_deps=1; next }
    in_deps && /^[^ ]/ { in_deps=0 }
    in_deps && /- name:/ {
      if (name != "") {
        printf "%s{\"name\": \"%s\", \"version\": \"%s\", \"repository\": \"%s\"}", sep, name, ver, repo
        sep=","
      }
      name=""; ver=""; repo=""
      val=$0; sub(/.*- name:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val); gsub(/"/, "", val)
      name=val
    }
    in_deps && !/- name:/ && /version:/ {
      val=$0; sub(/.*version:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val); gsub(/"/, "", val)
      ver=val
    }
    in_deps && /repository:/ {
      val=$0; sub(/.*repository:[[:space:]]*/, "", val); gsub(/[[:space:]]*$/, "", val); gsub(/"/, "", val)
      repo=val
    }
    END {
      if (name != "") {
        printf "%s{\"name\": \"%s\", \"version\": \"%s\", \"repository\": \"%s\"}", sep, name, ver, repo
      }
    }
  ' "$chart_yaml" 2>/dev/null)
fi

# --- Build JSON output ---

# Format tag list as JSON array
tags_json=""
if [[ -n "$matching_tags" ]]; then
  tags_json=$(echo "$matching_tags" | while IFS= read -r t; do
    [[ -n "$t" ]] && printf '"%s",' "$(json_escape "$t")"
  done | sed 's/,$//')
fi

# Format values keys as JSON array
values_json=""
if [[ -n "$values_keys" ]]; then
  values_json=$(echo "$values_keys" | while IFS= read -r k; do
    [[ -n "$k" ]] && printf '"%s",' "$(json_escape "$k")"
  done | sed 's/,$//')
fi

# Format image tag paths
image_json=""
if [[ -n "$image_tag_paths" ]]; then
  image_json=$(echo "$image_tag_paths" | while IFS= read -r p; do
    [[ -n "$p" ]] && printf '"%s",' "$(json_escape "$p")"
  done | sed 's/,$//')
fi

cat <<JSONEOF
{
  "source": "git",
  "chart": {
    "name": "$(json_escape "$sel_name")",
    "description": "$(json_escape "$sel_description")"
  },
  "upstream": {
    "repoType": "git",
    "repoUrl": "$(json_escape "${REPO_URL:-$REPO_PATH}")",
    "chartSubpath": "$(json_escape "$sel_dir")",
    "chartYamlPath": "$(json_escape "${sel_dir}/Chart.yaml")"
  },
  "currentVersion": {
    "chart": "$(json_escape "${sel_version:-unknown}")",
    "app": "$(json_escape "${sel_app_version:-unknown}")"
  },
  "tags": {
    "detectedPrefix": "$(json_escape "$detected_prefix")",
    "totalCount": ${tag_count:-0},
    "recent": [${tags_json}]
  },
  "valuesTopLevelKeys": [${values_json}],
  "detectedImageTagPaths": [${image_json}],
  "dependencies": [${deps_json}],
  "suggestedProfile": {
    "localClone": "upgrade/$(json_escape "$sel_name")",
    "extractionNamePattern": "$(json_escape "$sel_name")-{chartVersion}",
    "valuesFilePattern": "new-values-{env}-v{appVersion}.yaml",
    "backupPattern": "charts/$(json_escape "$sel_name")-{env}-backup-{chartVersion}"
  }
}
JSONEOF
