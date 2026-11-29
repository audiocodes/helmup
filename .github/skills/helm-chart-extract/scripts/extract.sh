#!/usr/bin/env bash
#
# extract.sh — Extract a Helm chart from a helm repo (preferred) or git repository
#
# Generic version: works with any Helm chart. Supports helm pull (preferred)
# and git checkout (fallback). Chart-specific values are passed as CLI flags.
#
# Usage:
#   ./extract.sh --chart-version <VERSION> --chart-name <NAME> [OPTIONS]
#   ./extract.sh --chart-version X.Y.Z --chart-name <chart-name> --helm-repo https://<org>.github.io/<helm-repo>
#   ./extract.sh --tag <chart-name>-X.Y.Z --chart-version X.Y.Z --chart-name <chart-name> --chart-dir-in-repo charts/<chart-name>
#
# Exit codes:
#   0 — Success
#   1 — Invalid arguments
#   2 — Repository not found or checkout/pull failed
#   3 — Source chart directory not found in repo
#   4 — Destination already exists (use --force to overwrite)
#   5 — Integrity verification failed

set -euo pipefail

# --- Defaults ---

REPO_PATH=""
CHART_DIR_IN_REPO=""
CHART_NAME="chart"
# Whether --chart-name was SUPPLIED, which is not the same question as its value. The value
# is still needed ("chart" feeds the helm repo alias and helm pull), but two decisions below
# are about provenance, and a chart legitimately named "chart" answered both wrongly.
CHART_NAME_SET=false
# Whether --chart-dir-in-repo was SUPPLIED with a non-empty value, which is again not the same
# question as its value: "." is both the default and a legitimate way to SAY "the repo root".
# Derived below, once the empty-means-resolve rule has been applied.
CHART_DIR_SET=false
TAG=""
CHART_VERSION=""
OUTPUT_DIR=""
FORCE=false
SKIP_DEPS=false
VERBOSE=false
HELM_REPO=""
HELM_REPO_NAME=""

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
Usage: $(basename "$0") --tag <TAG> --chart-version <VERSION> [OPTIONS]

Extract a Helm chart from a git repository at a given tag.

Required:
  --chart-version VER     The chart version (e.g., 9.3.5). Used for naming
                          the destination folder: <chart-name>-<VER>/

Source (one required — helm-repo preferred, git fallback):
  --helm-repo URL         Helm repository URL (e.g., https://<org>.github.io/<helm-repo>).
                          Uses 'helm pull' to extract. Requires --chart-name.
  --tag TAG               The git tag to checkout (e.g., <chart-name>-X.Y.Z).
                          Requires --repo-path.

Options:
  --helm-repo-name ALIAS  Helm repo alias for 'helm repo add'. Default: _helm-upgrade-<chart-name>.
  --chart-name NAME       Chart name for destination dir naming and helm pull.
                          Default: chart. E.g., "<chart-name>" -> <chart-name>-X.Y.Z/
  --chart-dir-in-repo DIR Path to chart directory inside the git repo.
                          Default: . (repo root). Git mode only.
  --repo-path PATH        Path to the local git repository clone.
                          Default: ./upgrade/repo. Git mode only.
  --output-dir PATH       Destination parent directory for the extracted chart.
                          Default: ./upgrade
  --force                 Overwrite the destination if it already exists.
  --skip-deps             Skip running 'helm dependency build'.
  -v, --verbose           Enable verbose/debug output.
  -h, --help              Show this help message.

Output:
  EXTRACTED_CHART_PATH=./upgrade/<chart-name>-X.Y.Z
EOF
}

# yaml_scalar_value reads the value out of ONE top-level `key: value` line.
#
# Not a YAML parser, and it does not need to be: the two keys it serves — name and version —
# are single-line scalars that helm restricts to a short character set. What it does need to be
# is a LEXER, and `cut -d: -f2 | xargs` was not one. It truncated at the SECOND colon and, worse,
# carried a trailing comment into the value, so a perfectly legal
#
#     name: "foo"   # the upstream chart
#
# compared as `foo # the upstream chart`: the name test failed and the chart was rejected as a
# mismatch, or the nested candidate was silently chosen instead. The version reads had the same
# defect — `version: 1.0.0 # bumped` produced a "version mismatch" naming a version nobody wrote.
#
# chartloc.Locate decodes real YAML on the platform side; this is as close as the shell gets, and
# it agrees on everything a chart name or version can legally be:
#   - double- and single-quoted scalars (xargs stripped those by ACCIDENT, not by rule)
#   - a value containing a colon, which cut truncated
#   - the plain-scalar comment rule: ` #` opens a comment, a `#` with no leading space does not
yaml_scalar_value() {
  local v
  # Drop the key and its colon only — NOT every colon on the line.
  v=${1#*:}
  v=${v#"${v%%[![:space:]]*}"}
  case "$v" in
    '"'*)
      v=${v#\"}
      v=${v%%\"*}
      ;;
    "'"*)
      v=${v#\'}
      v=${v%%\'*}
      ;;
    *)
      case "$v" in
        *" #"*) v=${v%%" #"*} ;;
      esac
      # A quoted form ends at its closing quote and needs no rtrim; a plain one does.
      v=${v%"${v##*[![:space:]]}"}
      ;;
  esac
  printf '%s' "$v"
}

# yaml_top_scalar is yaml_scalar_value over a FILE. Empty when the key is absent — a MISS at
# this candidate, never a crash.
#
# The `|| true` is belt and braces, and saying so is the point: what actually keeps a missing
# key from aborting the script is that this function ENDS on the `if`, which succeeds either
# way, so the failing grep is never the function's return status. The predecessor did end on
# its grep pipeline and needed the guard for real. Keep it anyway — a later edit that makes the
# grep the last statement would otherwise turn "this chart has no name" into a hard exit from
# an unrelated place, which is exactly how that bug presented the first time.
yaml_top_scalar() {
  local line
  line=$(grep -m1 "^${2}:" "$1" 2>/dev/null || true)
  if [[ -n "$line" ]]; then
    yaml_scalar_value "$line"
  fi
}

verify_integrity() {
  local dest_path="$1"
  local tag="$2"
  local expected_version="$3"

  log "Verifying integrity of extracted chart at ${dest_path}"

  # Check Chart.yaml exists
  if [[ ! -f "${dest_path}/Chart.yaml" ]]; then
    error "Chart.yaml not found in extracted chart at ${dest_path}"
    return 1
  fi

  # Read version from extracted Chart.yaml
  local extracted_version
  extracted_version=$(yaml_top_scalar "${dest_path}/Chart.yaml" version)

  if [[ "$extracted_version" != "$expected_version" ]]; then
    error "Version mismatch: extracted Chart.yaml says '${extracted_version}', expected '${expected_version}'"
    return 1
  fi

  local extracted_name
  extracted_name=$(yaml_top_scalar "${dest_path}/Chart.yaml" name)
  if [[ "$CHART_NAME_SET" == "true" && "$extracted_name" != "$CHART_NAME" ]]; then
    error "Name mismatch: extracted Chart.yaml says '${extracted_name}', expected '${CHART_NAME}'"
    return 1
  fi

  # Read version from git tag and compare (if chart yaml path is known)
  local chart_yaml_in_repo="${CHART_DIR_IN_REPO}/Chart.yaml"
  [[ "$CHART_DIR_IN_REPO" == "." ]] && chart_yaml_in_repo="Chart.yaml"

  # The tag must carry the chart: a tag without Chart.yaml at this path means the copied tree is
  # not what the tag released, so that is an integrity failure, never a skipped check.
  local tag_content tag_version
  if ! tag_content=$(git -C "${REPO_PATH}" show "${tag}:${chart_yaml_in_repo}" 2>/dev/null); then
    error "Integrity check failed: tag '${tag}' has no ${chart_yaml_in_repo}"
    return 1
  fi
  tag_version=$(yaml_scalar_value "$(printf '%s\n' "$tag_content" | grep -m1 '^version:' || true)")
  if [[ "$extracted_version" != "$tag_version" ]]; then
    error "Integrity check failed: extracted version '${extracted_version}' != tag version '${tag_version}'"
    return 1
  fi

  # Check essential files exist
  local required_files=("Chart.yaml" "values.yaml" "templates")
  for f in "${required_files[@]}"; do
    if [[ ! -e "${dest_path}/${f}" ]]; then
      error "Missing expected file/directory in extracted chart: ${f}"
      return 1
    fi
  done

  log "Integrity check passed"
  return 0
}

build_dependencies() {
  local dest_path="$1"

  if [[ "$SKIP_DEPS" == true ]]; then
    log "Skipping dependency build (--skip-deps)"
    return 0
  fi

  if ! command -v helm >/dev/null 2>&1; then
    echo "Warning: helm CLI not found. Skipping dependency build." >&2
    echo "  Install helm: https://helm.sh/docs/intro/install/" >&2
    echo "  Then run: helm dependency build ${dest_path}" >&2
    return 0
  fi

  echo "Running helm dependency build..."
  if helm dependency build "${dest_path}" 2>&1; then
    echo "Dependency build complete."
  else
    echo "Warning: helm dependency build failed. You may need to run it manually." >&2
    echo "  helm dependency build ${dest_path}" >&2
  fi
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
    --repo-path)
      [[ $# -lt 2 ]] && { error "--repo-path requires an argument"; exit 1; }
      REPO_PATH="$2"
      shift 2
      ;;
    --tag)
      [[ $# -lt 2 ]] && { error "--tag requires an argument"; exit 1; }
      TAG="$2"
      shift 2
      ;;
    --chart-version)
      [[ $# -lt 2 ]] && { error "--chart-version requires an argument"; exit 1; }
      CHART_VERSION="$2"
      shift 2
      ;;
    --chart-name)
      [[ $# -lt 2 ]] && { error "--chart-name requires an argument"; exit 1; }
      CHART_NAME="$2"
      CHART_NAME_SET=true
      shift 2
      ;;
    --chart-dir-in-repo)
      [[ $# -lt 2 ]] && { error "--chart-dir-in-repo requires an argument"; exit 1; }
      CHART_DIR_IN_REPO="$2"
      shift 2
      ;;
    --output-dir)
      [[ $# -lt 2 ]] && { error "--output-dir requires an argument"; exit 1; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --force)
      FORCE=true
      shift
      ;;
    --skip-deps)
      SKIP_DEPS=true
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
    -*)
      error "Unknown option: $1"
      usage >&2
      exit 1
      ;;
    *)
      error "Unexpected argument: $1"
      usage >&2
      exit 1
      ;;
  esac
done

# --- Defaults ---

[[ -z "$REPO_PATH" ]] && REPO_PATH="./upgrade/repo"
[[ -z "$OUTPUT_DIR" ]] && OUTPUT_DIR="./upgrade"
if [[ -z "$CHART_DIR_IN_REPO" ]]; then
  CHART_DIR_IN_REPO="."
else
  CHART_DIR_SET=true
fi

# Default helm repo alias
[[ -n "$HELM_REPO" && -z "$HELM_REPO_NAME" ]] && HELM_REPO_NAME="_helm-upgrade-${CHART_NAME}"

# --- Validate arguments ---

if [[ -z "$CHART_VERSION" ]]; then
  error "--chart-version is required"
  usage >&2
  exit 1
fi

if [[ -z "$HELM_REPO" && -z "$TAG" ]]; then
  error "Either --helm-repo or --tag is required"
  usage >&2
  exit 1
fi

if [[ -n "$HELM_REPO" && "$CHART_NAME_SET" != "true" ]]; then
  error "--chart-name is required when using --helm-repo"
  exit 1
fi

# --- Verify output dir ---

if [[ ! -d "${OUTPUT_DIR}" ]]; then
  error "Output directory does not exist: ${OUTPUT_DIR}"
  exit 1
fi

# --- Sanitize path components ---
# CHART_NAME/CHART_VERSION feed DEST_PATH below, which --force passes to `rm -rf`.
# Reject '/' and '..' so neither can escape OUTPUT_DIR. Two separate two-segment
# case checks — never a single '*A*B*C*' pattern (bash 3.2 glob matcher can fail those).

for _v in "$CHART_NAME" "$CHART_VERSION"; do
  case "$_v" in
    */*) error "invalid path character '/' in chart name/version: ${_v}"; exit 1 ;;
  esac
  case "$_v" in
    *..*) error "invalid '..' in chart name/version: ${_v}"; exit 1 ;;
  esac
done

# --- Check destination ---

DEST_PATH="${OUTPUT_DIR}/${CHART_NAME}-${CHART_VERSION}"

if [[ -d "${DEST_PATH}" ]]; then
  if [[ "$FORCE" == true ]]; then
    echo "Destination exists. Removing (--force): ${DEST_PATH}"
    rm -rf "${DEST_PATH}"
  else
    # An existing tree that IS the requested chart at the requested version is the answer,
    # not an error. This used to exit 4 unconditionally, so a pipeline that reached the
    # extract step twice paid a full pull plus a dependency build to be told "already
    # exists" — and one observed run invoked this script three times.
    #
    # The reuse is VERIFIED, never assumed: the existing directory must carry a root
    # Chart.yaml declaring exactly ${CHART_VERSION}. A half-written tree from an
    # interrupted pull has no Chart.yaml, and a directory holding some other version has
    # the wrong one; both still fail with exit 4 and the original hint, because reusing
    # either would hand the caller a tree that is not what it asked for.
    #
    # It is held to the same checks a fresh extraction passes (version, and Chart.yaml,
    # values.yaml and templates/ present), plus the chart's name when --chart-name was given:
    # a tree with the right version string but another chart, or with files missing, is not
    # the answer either.
    _existing_ver=""; _existing_name=""; _missing=""
    if [[ -f "${DEST_PATH}/Chart.yaml" ]]; then
      _existing_ver=$(yaml_top_scalar "${DEST_PATH}/Chart.yaml" version)
      _existing_name=$(yaml_top_scalar "${DEST_PATH}/Chart.yaml" name)
    fi
    for f in Chart.yaml values.yaml templates; do
      [[ -e "${DEST_PATH}/${f}" ]] || _missing="${_missing} ${f}"
    done
    _name_ok=true
    [[ "$CHART_NAME_SET" == "true" && "$_existing_name" != "$CHART_NAME" ]] && _name_ok=false
    if [[ -n "$_existing_ver" && "$_existing_ver" == "$CHART_VERSION" && -z "$_missing" && "$_name_ok" == true ]]; then
      echo "Reusing existing extraction: ${DEST_PATH} (Chart.yaml declares ${_existing_name} ${CHART_VERSION}; no pull needed)"
      echo "Hint: pass --force to re-extract from scratch."
      exit 0
    fi
    error "Destination already exists: ${DEST_PATH}"
    if [[ -z "$_existing_ver" ]]; then
      echo "It has no readable root Chart.yaml, so it cannot be reused (an interrupted extraction looks like this)." >&2
    elif [[ "$_existing_ver" != "$CHART_VERSION" ]]; then
      echo "It declares version ${_existing_ver}, not ${CHART_VERSION}, so it cannot be reused." >&2
    elif [[ "$_name_ok" != true ]]; then
      echo "It holds chart '${_existing_name}', not '${CHART_NAME}', so it cannot be reused." >&2
    else
      echo "It is missing:${_missing}, so it cannot be reused (an interrupted extraction looks like this)." >&2
    fi
    echo "Hint: Use --force to overwrite, or remove it manually." >&2
    exit 4
  fi
fi

# ============================================================================
# HELM REPO MODE — preferred, uses helm pull
# ============================================================================

# Temp directory for helm pull — cleaned on exit/signal
PULL_TMP=""
# The `return 0` is load-bearing, not tidiness. An EXIT trap whose last command fails REPLACES
# the script's exit status with the trap's, and the `[[ ]] && rm` one-liner returns 1 whenever
# PULL_TMP is empty — which is the entire git path. So every git-mode run exited 1: a
# successful extraction, the `exit 3` for a chart found at neither candidate path, the `exit 5`
# for a failed integrity check, the `exit 2` for a bad tag. One value for success and for every
# distinct failure, which no caller can tell apart, and the exit codes this script documents
# were unreachable on that path.
_cleanup_pull() {
  if [[ -n "$PULL_TMP" && -d "$PULL_TMP" ]]; then
    rm -rf "$PULL_TMP"
  fi
  return 0
}
trap _cleanup_pull EXIT INT TERM

if [[ -n "$HELM_REPO" ]]; then
  if ! command -v helm >/dev/null 2>&1; then
    echo "Warning: helm CLI not available, falling back to git mode" >&2
  else
    log "Using helm-repo mode: ${HELM_REPO} / ${CHART_NAME} v${CHART_VERSION}"

    # Source shared helm repo helper (idempotent — never removes repos)
    # A failed refresh (2) still leaves a cached index, and a pinned version needs nothing newer:
    # pull from it, and let helm pull fail if the version is not in it.
    _repo_rc=1
    if _source_helm_repo_helper; then
      ensure_helm_repo "$HELM_REPO_NAME" "$HELM_REPO" && _repo_rc=0 || _repo_rc=$?
    fi
    if [[ "$_repo_rc" -eq 2 ]]; then
      echo "Warning: could not refresh helm repo ${HELM_REPO}; pulling from its cached index." >&2
    fi
    if [[ "$_repo_rc" -eq 1 ]]; then
      echo "Warning: Failed to add helm repo ${HELM_REPO}. If this is a private repo, falling back to git mode." >&2
    else

      echo "Pulling chart ${CHART_NAME} v${CHART_VERSION} from helm repo..."
      PULL_TMP=$(mktemp -d)
      if helm pull "${HELM_REPO_NAME}/${CHART_NAME}" --version "${CHART_VERSION}" --untar --untardir "${PULL_TMP}" 2>&1; then
        # helm pull extracts to <tmpdir>/<chart-name>/, rename to our naming convention
        PULLED_DIR=$(find "${PULL_TMP}" -maxdepth 1 -mindepth 1 -type d | head -1)
        if [[ -n "$PULLED_DIR" && -f "${PULLED_DIR}/Chart.yaml" ]]; then
          mv "${PULLED_DIR}" "${DEST_PATH}"
          rm -rf "${PULL_TMP}"; PULL_TMP=""

          # Verify integrity (lightweight — no git comparison)
          if [[ ! -f "${DEST_PATH}/Chart.yaml" ]]; then
            error "Chart.yaml not found in extracted chart at ${DEST_PATH}"
            exit 5
          fi
          extracted_version=$(yaml_top_scalar "${DEST_PATH}/Chart.yaml" version)
          if [[ "$extracted_version" != "$CHART_VERSION" ]]; then
            error "Version mismatch: extracted Chart.yaml says '${extracted_version}', expected '${CHART_VERSION}'"
            exit 5
          fi
          extracted_name=$(yaml_top_scalar "${DEST_PATH}/Chart.yaml" name)
          if [[ "$extracted_name" != "$CHART_NAME" ]]; then
            error "Name mismatch: extracted Chart.yaml says '${extracted_name}', expected '${CHART_NAME}'"
            exit 5
          fi

          # Check essential files exist
          for f in Chart.yaml values.yaml templates; do
            if [[ ! -e "${DEST_PATH}/${f}" ]]; then
              error "Missing expected file/directory in extracted chart: ${f}"
              exit 5
            fi
          done

          echo "Integrity check passed."

          # Build dependencies
          build_dependencies "${DEST_PATH}"

          echo ""
          echo "=== Extraction Complete (from helm repo) ==="
          echo "EXTRACTED_CHART_PATH=${DEST_PATH}"
          echo ""
          echo "Contents:"
          ls -la "${DEST_PATH}/"
          exit 0
        else
          echo "Warning: helm pull succeeded but chart directory not found in ${PULL_TMP}. Falling back to git mode." >&2
          rm -rf "${PULL_TMP}"; PULL_TMP=""
        fi
      else
        echo "Warning: helm pull failed for ${CHART_NAME} v${CHART_VERSION}. Falling back to git mode." >&2
        rm -rf "${PULL_TMP}"; PULL_TMP=""
      fi
    fi
  fi
  # If we get here, helm-repo mode failed — fall through to git mode
fi

# ============================================================================
# GIT MODE — fallback when helm-repo is unavailable or fails
# ============================================================================

# --- Verify git requirements ---

if [[ -z "$TAG" ]]; then
  error "--tag is required for git extraction mode"
  usage >&2
  exit 1
fi

if [[ ! -d "${REPO_PATH}" ]]; then
  error "Repository path does not exist: ${REPO_PATH}"
  exit 2
fi

if ! git -C "${REPO_PATH}" rev-parse --git-dir >/dev/null 2>&1; then
  error "Not a git repository: ${REPO_PATH}"
  exit 2
fi

# --- Checkout tag ---

echo "Checking out tag ${TAG} in ${REPO_PATH}..."
if ! git -C "${REPO_PATH}" checkout "${TAG}" 2>/dev/null; then
  error "Failed to checkout tag ${TAG}"
  exit 2
fi

# --- Locate the chart when no subpath was given ---
#
# An omitted --chart-dir-in-repo means "resolve it": the repo root first, then
# charts/<chart-name> — the market's two likely layouts, and the SAME rule the platform
# applies server-side in internal/chartloc. Both candidates must NAME the requested chart;
# a root Chart.yaml naming something else is the monorepo-umbrella case and is not a match.
#
# A miss at both is refused, and that refusal is the point. The root used to be kept when it
# named a different chart and charts/<name>/ was absent, on the reasoning that it might be a
# wrapper the caller intended — but nothing downstream can tell the two apart:
# verify_integrity reads version: and never name:, and its git-show cross-check re-derives
# the path from CHART_DIR_IN_REPO, so in that case it compares the umbrella against itself
# and always passes. A monorepo whose umbrella is versioned in lockstep with its charts then
# extracts the WRONG CHART silently. chartloc.Locate refuses this exact input; the two
# runtimes implement one rule, so this one refuses it too. The remedy is in the message:
# --chart-dir-in-repo says which directory the caller meant, and a declared subpath is never
# second-guessed.
#
# The probe runs BEFORE the copy on purpose. The old failure mode for "no flag, no root
# chart" was copying the ENTIRE repo into the destination and then dying in verify_integrity
# (exit 5) — a whole-repo copy followed by a misleading version error.

# chart_name_at echoes the name: a candidate directory's Chart.yaml declares, or nothing when
# there is no Chart.yaml there. BOTH candidates go through it, and that symmetry is the whole
# point: charts/<chart-name> is a DIRECTORY name, and nothing makes a directory name equal the
# name the chart inside it declares. Checking the name at the root while merely stat-ing the
# nested path is the umbrella defect wearing a different sleeve — an umbrella repo whose
# charts/<name>/ holds some other chart would still be copied. chartloc.Locate requires
# metadata.name at both candidates; so does this.
chart_name_at() {
  local f
  if [[ "$1" == "." ]]; then
    f="${REPO_PATH}/Chart.yaml"
  else
    f="${REPO_PATH}/$1/Chart.yaml"
  fi
  if [[ ! -f "$f" ]]; then
    return 0
  fi
  yaml_top_scalar "$f" name
}

# chart_desc renders one candidate for the refusal message. "there is no chart here" and
# "there is a chart here and it is a different one" send the caller to different places, and
# the second is the case this refusal exists for.
chart_desc() {
  if [[ -z "$1" ]]; then
    echo "no Chart.yaml"
  else
    echo "names '$1'"
  fi
}

# Gated on whether the flag was SUPPLIED, never on its value. "." is the default AND a
# legitimate way to declare the repo root, and testing the value conflated the two: a caller
# who explicitly said `--chart-dir-in-repo .` had the probe silently redirect them to
# charts/<chart-name> whenever that directory also held a matching chart. A declared subpath is
# never second-guessed — that rule has no exception for the one path that happens to spell the
# default.
if [[ "$CHART_DIR_SET" != "true" && "$CHART_NAME_SET" == "true" ]]; then
  root_name=$(chart_name_at ".")
  nested_name=$(chart_name_at "charts/${CHART_NAME}")
  if [[ "$root_name" == "$CHART_NAME" ]]; then
    : # The root IS the chart. CHART_DIR_IN_REPO stays ".".
  elif [[ "$nested_name" == "$CHART_NAME" ]]; then
    echo "No chart at the repo root (found '${root_name:-nothing}'); using charts/${CHART_NAME}"
    CHART_DIR_IN_REPO="charts/${CHART_NAME}"
  else
    error "Chart '${CHART_NAME}' found at neither Chart.yaml (repo root: $(chart_desc "$root_name")) nor charts/${CHART_NAME}/Chart.yaml ($(chart_desc "$nested_name")) — pass --chart-dir-in-repo"
    exit 3
  fi
fi

# --- Copy chart ---

CHART_SRC="${REPO_PATH}/${CHART_DIR_IN_REPO}"
if [[ ! -d "${CHART_SRC}" ]]; then
  error "Chart directory not found in repo: ${CHART_SRC}"
  exit 3
fi

echo "Copying chart to ${DEST_PATH}..."
cp -r "${CHART_SRC}" "${DEST_PATH}"

# --- Verify integrity ---

if ! verify_integrity "${DEST_PATH}" "${TAG}" "${CHART_VERSION}"; then
  error "Integrity verification failed. The extracted chart may be corrupted."
  echo "Hint: Try removing ${DEST_PATH} and re-running." >&2
  exit 5
fi

# --- Build dependencies ---

build_dependencies "${DEST_PATH}"

# --- Output ---

echo ""
echo "=== Extraction Complete ==="
echo "EXTRACTED_CHART_PATH=${DEST_PATH}"
echo ""
echo "Contents:"
ls -la "${DEST_PATH}/"
