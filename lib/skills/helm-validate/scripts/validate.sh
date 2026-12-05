#!/usr/bin/env bash
#
# validate.sh — Validate a Helm chart with helm lint and helm template
#
# Generic version: works with any Helm chart. Chart-specific values
# (domain, release name) are passed as CLI flags. The calling agent
# reads these from the profile config and supplies them here.
#
# Usage:
#   ./validate.sh --chart-dir <PATH> --values-file <PATH> --env <ENV> [OPTIONS]
#
# Exit codes:
#   0 — Validation passed (may have warnings)
#   1 — Invalid arguments
#   2 — helm CLI not found
#   3 — helm lint failed
#   4 — helm template failed
#   5 — Environment-specific validation failed
#   6 — dependency build failed (--deps-build only; not run is a WARN, not a 6)

set -euo pipefail

# --- Defaults ---

CHART_DIR=""
VALUES_FILE=""
ENV=""
RELEASE_NAME=""
EXPECTED_DOMAIN=""
VERBOSE=false
RENDERED_OUTPUT=""
MANIFEST_OUT=""
BASELINE_MANIFEST=""
DEPS_BUILD=false
DEPS_WORK=""
WARNINGS=()
ERRORS=()

# Error-category flags — drive the documented exit codes (3 lint / 4 template / 5 environment)
LINT_FAILED=false
TEMPLATE_FAILED=false
ENV_FAILED=false

# Cross-check domains: domains that should NOT appear in the rendered output
declare -a CROSS_CHECK_DOMAINS=()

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
Usage: $(basename "$0") --chart-dir <PATH> --values-file <PATH> --env <ENV> [OPTIONS]

Validate a Helm chart using helm lint and helm template.

Required:
  --chart-dir PATH         Path to the chart directory.
  --values-file PATH       Path to the values file to use.
  --env ENV                Environment name (for reports).

Options:
  --release-name NAME      Helm release name for template rendering.
                           Default: release-<env>
  --expected-domain DOMAIN Expected domain to verify in rendered Ingress/Service.
  --cross-check-domain DOM Domain that should NOT appear (repeatable).
  --manifest-out PATH      Write the rendered resource inventory (sorted kind/namespace/name
                           lines) to PATH, for use as a later --baseline-manifest.
  --baseline-manifest PATH Compare this run's inventory against a previously written
                           one and report which resources appeared or disappeared.
                           An IDENTICAL inventory is called out explicitly: when the
                           chart version moved, identical output means the chart body
                           did not move with it.
  --deps-build             When the chart declares dependencies (or has Chart.lock or a
                           non-empty charts/), build them on a throwaway copy with
                           helmsman-chartcheck (the platform's egress guard) and
                           lint/template that copy. Exit 6 if the build fails; a build
                           that could not run is a WARN. The chart dir is never written.
  -v, --verbose            Enable verbose/debug output.
  -h, --help               Show this help message.

Output:
  Validation report with pass/fail status, errors, and warnings.
EOF
}

add_warning() {
  WARNINGS+=("$1")
}

add_error() {
  ERRORS+=("$1")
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
    --chart-dir)
      [[ $# -lt 2 ]] && { error "--chart-dir requires an argument"; exit 1; }
      CHART_DIR="$2"
      shift 2
      ;;
    --values-file)
      [[ $# -lt 2 ]] && { error "--values-file requires an argument"; exit 1; }
      VALUES_FILE="$2"
      shift 2
      ;;
    --env)
      [[ $# -lt 2 ]] && { error "--env requires an argument"; exit 1; }
      ENV="$2"
      shift 2
      ;;
    --release-name)
      [[ $# -lt 2 ]] && { error "--release-name requires an argument"; exit 1; }
      RELEASE_NAME="$2"
      shift 2
      ;;
    --expected-domain)
      [[ $# -lt 2 ]] && { error "--expected-domain requires an argument"; exit 1; }
      EXPECTED_DOMAIN="$2"
      shift 2
      ;;
    --cross-check-domain)
      [[ $# -lt 2 ]] && { error "--cross-check-domain requires an argument"; exit 1; }
      CROSS_CHECK_DOMAINS+=("$2")
      shift 2
      ;;
    --manifest-out)
      [[ $# -lt 2 ]] && { error "--manifest-out requires an argument"; exit 1; }
      MANIFEST_OUT="$2"
      shift 2
      ;;
    --baseline-manifest)
      [[ $# -lt 2 ]] && { error "--baseline-manifest requires an argument"; exit 1; }
      BASELINE_MANIFEST="$2"
      shift 2
      ;;
    --deps-build)
      DEPS_BUILD=true
      shift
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

# --- Validate arguments ---

if [[ -z "$CHART_DIR" ]]; then
  error "--chart-dir is required"
  usage >&2
  exit 1
fi

if [[ -z "$VALUES_FILE" ]]; then
  error "--values-file is required"
  usage >&2
  exit 1
fi

if [[ -z "$ENV" ]]; then
  error "--env is required"
  usage >&2
  exit 1
fi

if [[ ! -d "$CHART_DIR" ]]; then
  error "Chart directory not found: ${CHART_DIR}"
  exit 1
fi

if [[ ! -f "$VALUES_FILE" ]]; then
  error "Values file not found: ${VALUES_FILE}"
  exit 1
fi

# Default release name
[[ -z "$RELEASE_NAME" ]] && RELEASE_NAME="release-${ENV}"

# --- Step 1: Verify helm CLI ---

echo "=== Helm Validation ==="
echo "Chart:  ${CHART_DIR}"
echo "Values: ${VALUES_FILE}"
echo "Env:    ${ENV}"
if [[ "$DEPS_BUILD" == true ]]; then
  echo "Deps:   helmsman-chartcheck build on a throwaway copy"
fi
echo ""

if ! command -v helm >/dev/null 2>&1; then
  error "helm CLI is required for validation"
  echo "" >&2
  echo "Install it (see Helm's installation guide), then run this again." >&2
  exit 2
fi

HELM_VERSION=$(helm version --short 2>/dev/null || echo "unknown")
echo "Helm version: ${HELM_VERSION}"
echo ""

# --- Step 1b: guarded dependency build on a throwaway copy (--deps-build) ---

CHARTCHECK_BIN=""

# Resolution order matches check-comments.sh: env, then PATH. Never helm dependency build.
resolve_chartcheck() {
  if [[ -n "${HELMSMAN_CHARTCHECK:-}" ]]; then
    if [[ -f "${HELMSMAN_CHARTCHECK}" && -x "${HELMSMAN_CHARTCHECK}" ]]; then
      CHARTCHECK_BIN="${HELMSMAN_CHARTCHECK}"
      return 0
    fi
  fi
  if command -v helmsman-chartcheck >/dev/null 2>&1; then
    CHARTCHECK_BIN=$(command -v helmsman-chartcheck)
    return 0
  fi
  return 0
}

RENDER_DIR="$CHART_DIR"

if [[ "$DEPS_BUILD" == true ]]; then
  echo "--- Running dependency build via helmsman-chartcheck (throwaway copy) ---"
  _declares_deps=false
  if [[ -f "${CHART_DIR}/Chart.lock" || -f "${CHART_DIR}/requirements.lock" \
     || -f "${CHART_DIR}/requirements.yaml" ]]; then
    _declares_deps=true
  elif [[ -d "${CHART_DIR}/charts" && -n "$(ls -A "${CHART_DIR}/charts" 2>/dev/null)" ]]; then
    _declares_deps=true
  elif [[ -f "${CHART_DIR}/Chart.yaml" ]] && grep -q '^dependencies:' "${CHART_DIR}/Chart.yaml"; then
    _declares_deps=true
  fi

  # A file:// path that climbs out of the chart (file://../x) does not exist beside a copy.
  _relative_file_dep=false
  for _f in "${CHART_DIR}/Chart.yaml" "${CHART_DIR}/requirements.yaml" \
            "${CHART_DIR}/Chart.lock" "${CHART_DIR}/requirements.lock"; do
    if [[ -f "$_f" ]] \
       && grep -Eq 'repository:[[:space:]]*["'"'"']?file://([^[:space:]"'"'"']*/)?\.\.([/"'"'"'[:space:]]|$)' "$_f"; then
      _relative_file_dep=true
    fi
  done

  # A symlink in the chart could let the build write out of the copy; the CLI refuses it too.
  _scan_root="${CHART_DIR%/}"; [[ "$_scan_root" == /* ]] || _scan_root="./${_scan_root}"
  _special_entry=$(find -H "$_scan_root" -mindepth 1 ! -type f ! -type d 2>/dev/null | sed -n '1p' || true)
  _special_entry="${_special_entry#"${_scan_root}/"}"

  if [[ "$_declares_deps" == true && "$_relative_file_dep" == false && -z "$_special_entry" ]]; then
    DEPS_WORK=$(mktemp -d -t validate-deps.XXXXXX)
    trap 'rm -rf "$DEPS_WORK"' EXIT
    resolve_chartcheck
  fi

  if [[ "$_declares_deps" == false ]]; then
    echo "No dependencies declared (no dependencies:, Chart.lock or non-empty charts/): build skipped."
  elif [[ "$_relative_file_dep" == true ]]; then
    echo "Dependency build NOT RUN: a file://../ dependency outside the chart cannot resolve from a copy."
    add_warning "dependency build not run: a file://../ dependency outside the chart cannot resolve from a throwaway copy, so lint and template ran on the chart dir as it is"
  elif [[ -n "$_special_entry" ]]; then
    echo "Dependency build NOT RUN: ${_special_entry} is a symlink or other non-regular file."
    add_warning "dependency build not run: ${_special_entry} is a symlink or other non-regular file, which the build could write through out of the throwaway copy, so lint and template ran on the chart dir as it is"
  elif [[ -z "$CHARTCHECK_BIN" && "${HELMUP_STANDALONE:-}" == 1 ]]; then
    # Standalone plugin (bin/ shims) with no chartcheck installed: plain helm builds the copy.
    _chart_base=$(basename "$(cd "$CHART_DIR" && pwd -P)")
    RENDER_DIR="${DEPS_WORK}/${_chart_base}"
    # Copy the CONTENTS into a real directory. `cp -R dir dst` copies a symlinked chart root as
    # the link itself, and the dependency build would then write the user's own charts/ and
    # Chart.lock (the inner-entry check above never sees the root).
    mkdir "${RENDER_DIR}"
    cp -R "${CHART_DIR}/." "${RENDER_DIR}/"
    set +e
    DEPS_OUTPUT=$(helm dependency build "${RENDER_DIR}" 2>&1)
    DEPS_EXIT=$?
    if [[ $DEPS_EXIT -ne 0 ]] && grep -qi 'out of sync' <<<"$DEPS_OUTPUT"; then
      echo "Chart.lock is out of sync with Chart.yaml (expected after a version bump): running helm dependency update on the copy."
      DEPS_OUTPUT=$(helm dependency update "${RENDER_DIR}" 2>&1)
      DEPS_EXIT=$?
    fi
    set -e
    printf '%s\n' "$DEPS_OUTPUT" | sed -n '1,40p'
    echo ""
    if [[ $DEPS_EXIT -ne 0 ]]; then
      echo "==========================================="
      echo "         VALIDATION SUMMARY"
      echo "==========================================="
      echo ""
      echo "ERRORS (1):"
      echo "  [ERROR] helm dependency build failed on a copy of ${CHART_DIR}"
      echo ""
      echo "RESULT: FAIL"
      echo "Dependency build failed for ${ENV}; helm lint and helm template were not run."
      exit 6
    fi
    echo "Dependency build passed (helm, standalone); lint and template run on the built copy."
    echo ""
  elif [[ -z "$CHARTCHECK_BIN" ]]; then
    echo "Dependency build NOT RUN: helmsman-chartcheck unavailable (set HELMSMAN_CHARTCHECK, or put it on PATH with make install-tools in the Go checkout)."
    add_warning "dependency build not run: helmsman-chartcheck unavailable, so lint and template ran on the chart dir as it is"
  else
    _chart_base=$(basename "$(cd "$CHART_DIR" && pwd -P)")
    RENDER_DIR="${DEPS_WORK}/${_chart_base}"
    set +e
    DEPS_OUTPUT=$("$CHARTCHECK_BIN" build --chart-dir "${CHART_DIR}" --out "${RENDER_DIR}" 2>"${DEPS_WORK}/chartcheck.stderr")
    DEPS_EXIT=$?
    set -e
    DEPS_STDERR=$(cat "${DEPS_WORK}/chartcheck.stderr" 2>/dev/null || true)
    # The CLI's last stderr line is "verdict=<v> reason=<r>"; plain sed, since jq may be absent.
    DEPS_REASON=$(printf '%s\n' "$DEPS_STDERR" | sed -n '$p' | sed -n 's/^verdict=[^ ]* reason=//p')
    [[ -z "$DEPS_REASON" ]] && DEPS_REASON="internal-error"
    # sed, not head: head closes the pipe early and SIGPIPEs printf under pipefail.
    printf '%s\n' "$DEPS_OUTPUT" | sed -n '1,40p'
    DEPS_LINES=$(printf '%s\n' "$DEPS_OUTPUT" | wc -l | tr -d ' ')
    if [[ "$DEPS_LINES" -gt 40 ]]; then
      echo "... ($((DEPS_LINES - 40)) more dependency build lines not shown)"
    fi
    echo ""

    if [[ $DEPS_EXIT -eq 4 ]]; then
      echo "==========================================="
      echo "         VALIDATION SUMMARY"
      echo "==========================================="
      echo ""
      echo "ERRORS (1):"
      echo "  [ERROR] dependency build failed (${DEPS_REASON}) on a copy of ${CHART_DIR}"
      echo ""
      echo "RESULT: FAIL"
      echo "Dependency build failed for ${ENV}; helm lint and helm template were not run."
      exit 6
    elif [[ $DEPS_EXIT -ne 0 ]]; then
      RENDER_DIR="$CHART_DIR"
      DEPS_NOTE=$(printf '%s\n' "$DEPS_OUTPUT" | sed -n '1p')
      echo "Dependency build NOT RUN (${DEPS_REASON}); lint and template run on the chart dir as it is."
      echo ""
      add_warning "dependency build not run (${DEPS_REASON}): ${DEPS_NOTE:-helmsman-chartcheck exited ${DEPS_EXIT}}, so lint and template ran on the chart dir as it is"
    else
      echo "Dependency build passed; lint and template run on the built copy."
      echo ""
    fi
  fi
fi

# --- Step 2: helm lint ---

echo "--- Running helm lint ---"
# Capture output AND the real exit code — a trailing `|| true` would make $? always 0
set +e
LINT_OUTPUT=$(helm lint "${RENDER_DIR}" --values "${VALUES_FILE}" 2>&1)
LINT_EXIT=$?
set -e

# Capped, and the cap is STATED — an elided listing and a genuinely short one are
# otherwise indistinguishable. The grep-based classification below reads the full capture,
# so nothing this script decides depends on what was printed.
#
# `sed -n '1,80p'`, NOT `head -80`: head exits the moment it has its 80 lines, which closes
# the pipe and SIGPIPEs printf for any longer output. Under `set -euo pipefail` that 141
# becomes the pipeline's status and `set -e` aborts the script here — so a chart lint-verbose
# enough to need the cap would kill validation before anything was classified, and the cap
# would break exactly the runs it was added for. sed reads its input to EOF.
printf '%s\n' "$LINT_OUTPUT" | sed -n '1,80p'
LINT_LINES=$(printf '%s\n' "$LINT_OUTPUT" | wc -l | tr -d ' ')
if [[ "$LINT_LINES" -gt 80 ]]; then
  echo "... ($((LINT_LINES - 80)) more helm lint lines not shown; every error and warning is classified below)"
fi
echo ""

if grep -qi "error" <<<"$LINT_OUTPUT"; then
  add_error "helm lint reported errors"
  LINT_FAILED=true
fi

if grep -qi "warning" <<<"$LINT_OUTPUT"; then
  # Extract warning lines
  # A wrapper chart (dependencies, no templates/ of its own) always draws the templates/ warning.
  _wrapper_chart=false
  if [[ ! -d "${RENDER_DIR}/templates" ]] && grep -q '^dependencies:' "${RENDER_DIR}/Chart.yaml" 2>/dev/null; then
    _wrapper_chart=true
  fi
  while IFS= read -r line; do
    if [[ "$_wrapper_chart" == true && "$line" == *'templates/: directory does not exist'* ]]; then
      echo "(info) wrapper chart has no templates/ of its own — expected, not a warning"
      continue
    fi
    add_warning "lint: ${line}"
  done < <(echo "$LINT_OUTPUT" | grep -i "warning")
fi

if [[ $LINT_EXIT -ne 0 ]]; then
  add_error "helm lint exited with code ${LINT_EXIT}"
  LINT_FAILED=true
fi

# --- Step 3: helm template ---

echo "--- Running helm template (release: ${RELEASE_NAME}) ---"

# Capture output AND the real exit code — a trailing `|| true` would make $? always 0
set +e
RENDERED_OUTPUT=$(helm template "${RELEASE_NAME}" "${RENDER_DIR}" \
  --values "${VALUES_FILE}" \
  --debug 2>&1)
TEMPLATE_EXIT=$?
set -e

# Check for errors in output
if grep -qi "^Error:" <<<"$RENDERED_OUTPUT"; then
  echo ""
  echo "helm template FAILED:"
  echo "$RENDERED_OUTPUT" | grep -i "error" | head -20
  add_error "helm template reported errors"
  TEMPLATE_FAILED=true
fi

if [[ $TEMPLATE_EXIT -ne 0 ]]; then
  add_error "helm template exited with code ${TEMPLATE_EXIT}"
  TEMPLATE_FAILED=true
  echo ""
  echo "First 50 lines of output:"
  echo "$RENDERED_OUTPUT" | head -50
fi

# Check for warnings — require a "warning:" log prefix; a bare substring match also caught
# chart CONTENT (e.g. redis's `--no-auth-warning` flag, CRD descriptions mentioning
# "warning condition") and produced constant noise
# helm 4 --debug logs `level=DEBUG msg=...` lines; one carries the whole values schema.
while IFS= read -r line; do
  add_warning "template: ${line}"
done < <(echo "$RENDERED_OUTPUT" | grep -v '^level=DEBUG' | grep -iE '(^|[[:space:]])warning:' 2>/dev/null || true)

# Check for unknown fields / coercion warnings
while IFS= read -r line; do
  add_warning "unknown field: ${line}"
done < <(echo "$RENDERED_OUTPUT" | grep -v '^level=DEBUG' | grep -iE "coerce|did not find expected" 2>/dev/null || true)

# grep -c already prints 0 on no match — `|| echo "0"` would yield "0\n0" under pipefail
MANIFEST_COUNT=$(echo "$RENDERED_OUTPUT" | grep -c '^kind:' || true)
echo ""
echo "Rendered ${MANIFEST_COUNT} Kubernetes resources."
echo ""

# --- Step 3b: Rendered resource inventory (kind/name) ---
#
# The count alone was printed and discarded, which made it useless for the failure that
# needs it most: a chart whose Chart.yaml version moved while its templates did not. That
# renders and lints perfectly — the old templates are valid — so the only evidence is that
# the rendered inventory is byte-identical to the previous version's. Capturing identities
# rather than a number also distinguishes "one resource replaced by another" from "no change".
#
# Extraction starts at the first `# Source:` marker so helm --debug's values dump cannot
# contribute a top-level `kind:` line. metadata.name is taken as the FIRST two-space `name:`
# inside a top-level `metadata:` block, metadata.namespace likewise. Identity is
# kind/namespace/name, so moving a resource between namespaces is a change; a manifest that
# leaves the namespace to the release is written as (release-namespace).
MANIFEST_INVENTORY=$(echo "$RENDERED_OUTPUT" | awk '
  /^# Source:/ { started = 1 }
  !started { next }
  function ident() { return kind "/" (ns == "" ? "(release-namespace)" : ns) "/" (name == "" ? "<unnamed>" : name) }
  /^---/ {
    if (kind != "") { print ident() }
    kind = ""; name = ""; ns = ""; inmeta = 0; next
  }
  /^kind:/ { k = $0; sub(/^kind:[ \t]*/, "", k); gsub(/["'"'"']/, "", k); kind = k; next }
  /^metadata:/ { inmeta = 1; next }
  /^[^ \t]/ { inmeta = 0 }
  # Quotes are stripped: templates differ on whether they quote metadata.name, and a
  # quoting change is not a resource identity change.
  inmeta && /^  name:/ { if (name == "") { n = $0; sub(/^  name:[ \t]*/, "", n); gsub(/["'"'"']/, "", n); name = n } }
  inmeta && /^  namespace:/ { if (ns == "") { n = $0; sub(/^  namespace:[ \t]*/, "", n); gsub(/["'"'"']/, "", n); ns = n } }
  END { if (kind != "") { print ident() } }
' | sed 's/[[:space:]]*$//' | sort -u || true)

INVENTORY_LINES=$(printf '%s\n' "$MANIFEST_INVENTORY" | grep -c . || true)
echo "Resource inventory: ${INVENTORY_LINES} unique kind/namespace/name identities."

if [[ -n "$MANIFEST_OUT" && "$TEMPLATE_FAILED" == true ]]; then
  # A failed render's inventory is partial; written, it would become a misleading baseline.
  echo "Inventory NOT written to: ${MANIFEST_OUT} (helm template failed; any existing file is left as it was)"
elif [[ -n "$MANIFEST_OUT" ]]; then
  # A temp file beside the target, then a rename: a redirect would follow a symlink planted at
  # that path and write wherever it points; rename replaces the link itself.
  _manifest_tmp=$(mktemp "$(dirname "$MANIFEST_OUT")/.manifest.XXXXXX")
  printf '%s\n' "$MANIFEST_INVENTORY" > "$_manifest_tmp"
  mv -f "$_manifest_tmp" "$MANIFEST_OUT"
  echo "Inventory written to: ${MANIFEST_OUT}"
fi

if [[ -n "$BASELINE_MANIFEST" ]]; then
  if [[ ! -f "$BASELINE_MANIFEST" ]]; then
    add_warning "baseline manifest not found: ${BASELINE_MANIFEST} — inventory comparison skipped"
    echo "Baseline manifest not found: ${BASELINE_MANIFEST} (comparison skipped)"
  else
    CURRENT_INV_FILE=$(mktemp -t validate-inv.XXXXXX)
    BASELINE_INV_FILE=$(mktemp -t validate-base.XXXXXX)
    printf '%s\n' "$MANIFEST_INVENTORY" | grep . | sort -u > "$CURRENT_INV_FILE" || true
    # Only kind/namespace/name records take part: a baseline-only line is printed, the rest dropped.
    grep . "$BASELINE_MANIFEST" | sed 's/[[:space:]]*$//' \
      | grep -E '^[A-Za-z0-9.]+/[^/[:space:]]+/[^/[:space:]]+$' | sort -u > "$BASELINE_INV_FILE" || true
    _baseline_junk=$(grep . "$BASELINE_MANIFEST" | sed 's/[[:space:]]*$//' \
      | grep -cvE '^[A-Za-z0-9.]+/[^/[:space:]]+/[^/[:space:]]+$' || true)
    if [[ "${_baseline_junk:-0}" -gt 0 ]]; then
      add_warning "baseline manifest: ${_baseline_junk} line(s) are not kind/namespace/name inventory records and were ignored"
    fi

    # comm needs both sides sorted; -13 = only in current (appeared), -23 = only in baseline (gone)
    APPEARED=$(comm -13 "$BASELINE_INV_FILE" "$CURRENT_INV_FILE" || true)
    DISAPPEARED=$(comm -23 "$BASELINE_INV_FILE" "$CURRENT_INV_FILE" || true)
    rm -f "$CURRENT_INV_FILE" "$BASELINE_INV_FILE"

    echo ""
    echo "--- Rendered inventory vs baseline (${BASELINE_MANIFEST}) ---"
    if [[ -z "$APPEARED" && -z "$DISAPPEARED" ]]; then
      echo "IDENTICAL — the rendered resource set did not change."
      add_warning "rendered inventory is IDENTICAL to the baseline: if this upgrade changes the chart version, the chart body did not change with it (new values against old templates renders and lints cleanly, and fails later per-resource)"
    else
      # APPEARED warns as well as DISAPPEARED. It used to only print, and that asymmetry is
      # how argo-cd 10.2.2's global.networkPolicy.create false->true reached a cluster
      # unremarked: nine new NetworkPolicy objects scrolled past as "+" lines, affected
      # RESULT: not at all, and a NetworkPolicy appearing in a namespace that has never had
      # one denies traffic by default. A resource set that GREW is a behaviour change on the
      # same footing as one that shrank — this is the only mechanical blast-radius evidence
      # anywhere in the pipeline, and printing it as a bare list, unflagged, wastes it.
      # Printed ONCE as a list, then summarised as ONE warning per direction. It used to
      # emit a ~200-character sentence per resource, and every one of those was printed a
      # second time by the WARNINGS block at the end of this script — so a chart that
      # gained nine NetworkPolicies paid for eighteen copies of the same explanation. The
      # rule that counts must be derivable from an enumerated list is still satisfied: the
      # enumeration is these "+"/"-" lines, in the same output, directly above the count.
      _appeared_n=0
      _appeared_list=""
      while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        echo "  + ${line}"
        _appeared_n=$((_appeared_n + 1))
        _appeared_list="${_appeared_list:+${_appeared_list}, }${line}"
      done < <(printf '%s\n' "$APPEARED")
      _gone_n=0
      _gone_list=""
      while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        echo "  - ${line}"
        _gone_n=$((_gone_n + 1))
        _gone_list="${_gone_list:+${_gone_list}, }${line}"
      done < <(printf '%s\n' "$DISAPPEARED")
      if [[ "$_appeared_n" -gt 0 ]]; then
        add_warning "${_appeared_n} resource(s) now rendered that were not before: ${_appeared_list} — a new resource kind can change cluster behaviour on its own (a first NetworkPolicy denies traffic by default); confirm these additions are intended"
      fi
      if [[ "$_gone_n" -gt 0 ]]; then
        add_warning "${_gone_n} resource(s) no longer rendered: ${_gone_list} — confirm these removals are intended by the upgrade"
      fi
    fi
  fi
fi
echo ""

# --- Step 4: Secrets audit ---
# Heuristic only — findings stay WARN-severity, never a hard FAIL. Keys are anchored at the
# start of the line (after indent / "- ") so reference-shaped keys like existingSecret:,
# secretName:, or secretKeyRef: no longer false-positive as "plaintext secrets".

echo "--- Secrets Audit ---"
PLAINTEXT_FLAGGED=false

# Sensitive key names (matched as the WHOLE key, not as substrings)
SENSITIVE_KEYS=(
  "password"
  "secret"
  "token"
  "apiKey"
  "api_key"
  "private_key"
  "client_secret"
  "connectionString"
)

for pattern in "${SENSITIVE_KEYS[@]}"; do
  # Key anchored at line start with a non-empty value; exclude reference-shaped keys,
  # templated values, and empty placeholders
  MATCHES=$(echo "$RENDERED_OUTPUT" \
    | grep -inE "^[[:space:]-]*${pattern}:[[:space:]]*[^[:space:]]" \
    | grep -viE '(secretName|existingSecret|secretKeyRef|secretRef|valueFrom|[A-Za-z]+(Name|Ref)):' \
    | grep -v '{{' \
    | grep -vE ":[[:space:]]*(\"\"|''|\{\}|null|~)[[:space:]]*$" \
    | head -5 || true)

  if [[ -n "$MATCHES" ]]; then
    PLAINTEXT_FLAGGED=true
    add_warning "Possible plaintext secret (key: '${pattern}:'): check rendered output"
    log "Matched lines: ${MATCHES}"
  fi
done

if [[ "$PLAINTEXT_FLAGGED" == false ]]; then
  echo "No plaintext secrets detected."
else
  echo "WARNING: Possible plaintext secrets found. Review the rendered output carefully."
fi
echo ""

# --- Step 5: Environment-specific verification ---

echo "--- Environment Verification ---"

# Domain matching uses hostname boundaries: the domain must not be preceded or followed by
# [A-Za-z0-9_-] (a "." IS a valid boundary, so sub.domain matches still work). This prevents
# the confirmed false positive where cross-check domain "argocd" substring-matched the
# test env's own domain "test-argocd" and hard-FAILed every test run. Regex metacharacters
# in the domain (dots) are escaped first.
domain_count() { # $1 = domain; counts boundary-anchored occurrences in RENDERED_OUTPUT
  local escaped
  escaped=$(printf '%s' "$1" | sed 's/[^A-Za-z0-9_-]/\\&/g')
  echo "$RENDERED_OUTPUT" | grep -Ec "(^|[^A-Za-z0-9_-])${escaped}([^A-Za-z0-9_-]|$)" || true
}

if [[ -n "$EXPECTED_DOMAIN" ]]; then
  # Check that the domain appears in rendered output (Ingress, Service, etc.)
  DOMAIN_COUNT=$(domain_count "$EXPECTED_DOMAIN")
  if [[ "$DOMAIN_COUNT" -gt 0 ]]; then
    echo "Domain '${EXPECTED_DOMAIN}' found ${DOMAIN_COUNT} time(s) in rendered output."
  else
    add_warning "Expected domain '${EXPECTED_DOMAIN}' not found in rendered output"
    echo "WARNING: Domain '${EXPECTED_DOMAIN}' not found in rendered manifests."
  fi
else
  echo "(no --expected-domain specified, skipping domain check)"
fi

# Cross-check: other environments' domains should NOT appear
# ${#CROSS_CHECK_DOMAINS[@]} guard first: bash 3.2 (macOS default) throws
# "unbound variable" on "${ARRAY[@]}" for a declared-but-empty array under set -u.
if [[ ${#CROSS_CHECK_DOMAINS[@]} -gt 0 ]]; then
  for other_domain in "${CROSS_CHECK_DOMAINS[@]}"; do
    OTHER_COUNT=$(domain_count "$other_domain")
    if [[ "$OTHER_COUNT" -gt 0 ]]; then
      add_error "Wrong environment domain '${other_domain}' found in rendered output (expected '${EXPECTED_DOMAIN}')"
      ENV_FAILED=true
      echo "ERROR: Found '${other_domain}' in rendered output — this belongs to another environment!"
    fi
  done
fi

echo ""

# --- Step 6: Image tag verification ---

echo "--- Image Tag Verification ---"
# Flag only genuinely problematic refs: tag "latest" or no tag at all. Handles quoted values,
# inline comments, digest pins (name@sha256:… is explicit), and registries with ports
# (registry:5000/img has a ":" before the "/" but still no tag). The previous regex
# (`image: [^ ]+[^:]+$`) matched nearly every image line, including properly tagged ones.
LATEST_IMAGES=$(echo "$RENDERED_OUTPUT" \
  | grep -E '^[[:space:]-]*image:[[:space:]]*[^[:space:]]' \
  | sed -e 's/^[[:space:]-]*image:[[:space:]]*//' -e 's/[[:space:]]*#.*$//' -e "s/[\"']//g" \
  | awk 'NF && $0 !~ /\{\{/ {
      ref = $1
      if (ref ~ /@/) { if (ref ~ /:latest@/) print ref; next }   # digest pin = explicit
      n = split(ref, parts, "/"); last = parts[n]
      i = index(last, ":")
      if (i == 0) { print ref " (no tag)"; next }
      tag = substr(last, i + 1)
      if (tag == "latest" || tag == "") print ref
    }' \
  | sort -u || true)

if [[ -n "$LATEST_IMAGES" ]]; then
  echo "WARNING: Found images using 'latest' or no explicit tag:"
  echo "$LATEST_IMAGES" | sed 's/^/  /'
  add_warning "Some container images use 'latest' or no explicit tag"
else
  echo "All container images use explicit tags."
fi
echo ""

# --- Summary ---

echo "==========================================="
echo "         VALIDATION SUMMARY"
echo "==========================================="
echo ""

if [[ ${#ERRORS[@]} -gt 0 ]]; then
  echo "ERRORS (${#ERRORS[@]}):"
  for e in "${ERRORS[@]}"; do
    echo "  [ERROR] ${e}"
  done
  echo ""
fi

if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  echo "WARNINGS (${#WARNINGS[@]}):"
  for w in "${WARNINGS[@]}"; do
    echo "  [WARN]  ${w}"
  done
  echo ""
fi

if [[ ${#ERRORS[@]} -eq 0 && ${#WARNINGS[@]} -eq 0 ]]; then
  echo "RESULT: PASS"
  echo "helm template passed for ${ENV}. Rendered manifests look valid."
  exit 0
elif [[ ${#ERRORS[@]} -eq 0 ]]; then
  echo "RESULT: PASS (with warnings)"
  echo "helm template passed for ${ENV} but has ${#WARNINGS[@]} warning(s) to review."
  exit 0
else
  echo "RESULT: FAIL"
  echo "Validation failed with ${#ERRORS[@]} error(s) and ${#WARNINGS[@]} warning(s)."
  # Documented exit codes, precedence: template (4) > lint (3) > environment (5) > generic (4)
  if [[ "$TEMPLATE_FAILED" == true ]]; then
    exit 4
  elif [[ "$LINT_FAILED" == true ]]; then
    exit 3
  elif [[ "$ENV_FAILED" == true ]]; then
    exit 5
  else
    exit 4
  fi
fi
