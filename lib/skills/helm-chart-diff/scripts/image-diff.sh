#!/usr/bin/env bash
#
# image-diff.sh — diff the container image references two chart versions actually render
#
# The rest of the helm-chart-diff skill compares files (templates, values keys, Chart.yaml
# dependencies). None of that surfaces IMAGE changes: a chart can bump every sub-chart's
# appVersion — and therefore every container image — without a single values key changing.
# This script closes that gap by rendering both charts and diffing the image refs.
#
# Read-only: renders manifests in memory, contacts no cluster, creates no files.
#
# Usage:
#   ./image-diff.sh --old-chart <PATH> --new-chart <PATH> [OPTIONS]
#
# Exit codes:
#   0 — Report produced. Includes DEGRADED runs (helm missing, one or both renders failed):
#       a missing image diff must never fail the calling pipeline.
#   1 — Invalid arguments, or a chart directory that does not exist.

set -euo pipefail

# --- Defaults ---

OLD_CHART=""
NEW_CHART=""
OLD_VALUES=""
NEW_VALUES=""
# FALLBACK_VALUES is only consulted when a render at chart defaults FAILS. A chart with a
# required value that has no default — a salt, a password, an ingress host — cannot render at
# defaults at all, so before this the image diff was permanently unavailable for it: honestly
# reported, and unavailable on every single run.
FALLBACK_VALUES=""
FALLBACK_TRIED="no"
DEFAULTS_FAILED=""
RELEASE_NAME="release-image-diff"

# --- Helper functions ---

error() {
  echo "Error: $*" >&2
}

usage() {
  cat <<EOF
Usage: $(basename "$0") --old-chart <PATH> --new-chart <PATH> [OPTIONS]

Diff the container image references rendered by two Helm chart versions.

Required:
  --old-chart PATH     Chart directory for the OLD side (typically the deployed chart dir).
  --new-chart PATH     Chart directory for the NEW side (typically upgrade/<chart>-<version>).

Options:
  --release NAME       Helm release name used for rendering. Default: ${RELEASE_NAME}
  --old-values FILE    Values file for the old side. Default: chart defaults.
  --new-values FILE    Values file for the new side. Default: chart defaults.
  --fallback-values FILE
                       Values file to retry with when a render at chart defaults FAILS. Both
                       sides are then re-rendered with it, and the report says so. Charts with
                       a required no-default value (a salt, a password, an ingress host) cannot
                       render at defaults at all, so without this their image diff is
                       unavailable on every run. Mutually exclusive with --old-values/--new-values.
  -h, --help           Show this help message.

Output:
  ADDED / REMOVED / CHANGED / FLAGS sections plus a count summary. Every count is backed
  by the enumerated list above it.
EOF
}

# Render one chart and emit one image ref per line on stdout.
# $1 = chart dir, $2 = values file ("" for chart defaults).
# Returns 1 when helm template failed (caller degrades); 0 otherwise, including zero images.
render_and_extract() {
  local rendered rc
  # helm template is captured with set +e so a render failure is reported rather than
  # aborting this subshell. Deliberately NO --debug and stderr discarded: validate.sh uses
  # `--debug 2>&1` for its grep-based scans, but that mixes debug lines into the manifest
  # stream, which would corrupt an image inventory.
  set +e
  if [ -n "$2" ]; then
    rendered=$(helm template "$RELEASE_NAME" "$1" --values "$2" 2>/dev/null)
  else
    rendered=$(helm template "$RELEASE_NAME" "$1" 2>/dev/null)
  fi
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    return 1
  fi

  # Extraction keeps helm's own `# Source:` marker so every image can be attributed to the
  # component that rendered it. The previous pipeline grepped `image:` lines alone, which threw
  # that marker away: every ref became a bare registry path, a reader could not tell the app's
  # image from a dependency's, and two components pulling the same repository at different tags
  # collapsed into one row (the key was the repository, last write winning).
  #
  # Component = the innermost chart in the Source path. helm emits
  # `# Source: parent/templates/x.yaml` and `# Source: parent/charts/sub/templates/x.yaml`, so
  # the segment before `/templates/` ends with the chart that owns the file.
  #
  # Emits `component<TAB>ref`. One awk rather than the old grep|sed|awk chain because the marker
  # is state that has to survive between lines. Still bash-3.2/BSD safe: no gawk extensions.
  printf '%s\n' "$rendered" \
    | awk -F'\n' '
        /^# Source: / {
          path = $0
          sub(/^# Source: /, "", path)
          ti = index(path, "/templates/")
          if (ti > 0) { chartpath = substr(path, 1, ti - 1) } else { chartpath = path }
          n = split(chartpath, seg, "/")
          comp = seg[n]
          next
        }
        /^[[:space:]-]*image:[[:space:]]*[^[:space:]]/ {
          line = $0
          sub(/^[[:space:]-]*image:[[:space:]]*/, "", line)
          sub(/[[:space:]]*#.*$/, "", line)
          gsub(/["'"'"']/, "", line)
          split(line, f, " ")
          ref = f[1]
          if (ref == "" || ref ~ /\{\{/) next
          if (comp == "") comp = "(unknown)"
          print comp "\t" ref
        }
      ' \
    | sort -u || true
  return 0
}

# --- Argument parsing ---

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --old-chart)
      [ $# -lt 2 ] && { error "--old-chart requires an argument"; exit 1; }
      OLD_CHART="$2"
      shift 2
      ;;
    --new-chart)
      [ $# -lt 2 ] && { error "--new-chart requires an argument"; exit 1; }
      NEW_CHART="$2"
      shift 2
      ;;
    --release)
      [ $# -lt 2 ] && { error "--release requires an argument"; exit 1; }
      RELEASE_NAME="$2"
      shift 2
      ;;
    --old-values)
      [ $# -lt 2 ] && { error "--old-values requires an argument"; exit 1; }
      OLD_VALUES="$2"
      shift 2
      ;;
    --new-values)
      [ $# -lt 2 ] && { error "--new-values requires an argument"; exit 1; }
      NEW_VALUES="$2"
      shift 2
      ;;
    --fallback-values)
      [ $# -lt 2 ] && { error "--fallback-values requires an argument"; exit 1; }
      FALLBACK_VALUES="$2"
      shift 2
      ;;
    *)
      error "Unknown argument: $1"
      usage >&2
      exit 1
      ;;
  esac
done

if [ -z "$OLD_CHART" ] || [ -z "$NEW_CHART" ]; then
  error "--old-chart and --new-chart are both required"
  usage >&2
  exit 1
fi

for d in "$OLD_CHART" "$NEW_CHART"; do
  if [ ! -d "$d" ]; then
    error "chart directory does not exist: ${d}"
    exit 1
  fi
done

for f in "$OLD_VALUES" "$NEW_VALUES" "$FALLBACK_VALUES"; do
  if [ -n "$f" ] && [ ! -f "$f" ]; then
    error "values file does not exist: ${f}"
    exit 1
  fi
done

# One rule instead of a per-side precedence table. A caller passing an explicit per-side values
# file is asking a different question ("compare these two configurations") from the one the
# fallback answers ("compare the charts, and use this file only if defaults will not render").
if [ -n "$FALLBACK_VALUES" ] && { [ -n "$OLD_VALUES" ] || [ -n "$NEW_VALUES" ]; }; then
  error "--fallback-values is mutually exclusive with --old-values/--new-values"
  exit 1
fi

# --- Header ---
#
# A function, called AFTER the renders, because which values file each side used is not known
# until then: the fallback reassigns them. The helm-availability check below stays ABOVE
# everything, so the IMAGE DIFF SKIPPED path is unchanged.
print_render_header() {
  echo "=== Rendered Image Diff ==="
  echo "Old: ${OLD_CHART} (values: ${OLD_VALUES:-chart defaults})"
  echo "New: ${NEW_CHART} (values: ${NEW_VALUES:-chart defaults})"
  if [ "$FALLBACK_TRIED" = "yes" ]; then
    echo "NOTE: chart defaults would not render (the ${DEFAULTS_FAILED} side failed), so BOTH sides"
    echo "      were re-rendered with ${FALLBACK_VALUES} — this environment's CURRENT,"
    echo "      pre-migration values. Tags below are what this environment pins TODAY: NOT upstream"
    echo "      defaults, and NOT what the migrated values file will pin. Report them as such."
  elif [ -z "$OLD_VALUES" ] && [ -z "$NEW_VALUES" ]; then
    echo "NOTE: rendered with chart defaults — tags below are UPSTREAM defaults, not the tags"
    echo "      your environment values files pin. Do not report them as deployed versions."
  fi
  echo ""
}

# --- helm availability (degrade, never fail) ---

if ! command -v helm >/dev/null 2>&1; then
  echo "IMAGE DIFF SKIPPED: helm CLI not available."
  echo "Summary: comparison unavailable (no helm CLI)."
  exit 0
fi

# --- Render both sides ---

set +e
OLD_IMAGES=$(render_and_extract "$OLD_CHART" "$OLD_VALUES")
OLD_RC=$?
NEW_IMAGES=$(render_and_extract "$NEW_CHART" "$NEW_VALUES")
NEW_RC=$?
set -e

# Defaults-first, values-fallback.
#
# BOTH sides are re-rendered, never only the failing one: old@defaults vs new@values is a diff
# of the VALUES FILE, not of the chart — every tag that file pins would surface as CHANGED, and
# every tag it leaves at a chart default would look like a chart change. A one-sided retry is
# the plausible-looking version of this that produces confidently wrong rows.
#
# OLD_VALUES/NEW_VALUES are REASSIGNED rather than shadowed, so render_failure_note and
# render_error report helm's error for the render that actually failed last, and the header
# names the file each side really used, with no further edits.
if [ -n "$FALLBACK_VALUES" ] && { [ "$OLD_RC" -ne 0 ] || [ "$NEW_RC" -ne 0 ]; }; then
  if [ "$OLD_RC" -ne 0 ] && [ "$NEW_RC" -ne 0 ]; then
    DEFAULTS_FAILED="old and new"
  elif [ "$OLD_RC" -ne 0 ]; then
    DEFAULTS_FAILED="old"
  else
    DEFAULTS_FAILED="new"
  fi
  FALLBACK_TRIED="yes"
  OLD_VALUES="$FALLBACK_VALUES"
  NEW_VALUES="$FALLBACK_VALUES"
  set +e
  OLD_IMAGES=$(render_and_extract "$OLD_CHART" "$OLD_VALUES")
  OLD_RC=$?
  NEW_IMAGES=$(render_and_extract "$NEW_CHART" "$NEW_VALUES")
  NEW_RC=$?
  set -e
fi

print_render_header

# Re-run the failing render capturing stderr, so the report carries helm's ACTUAL error.
#
# A second invocation rather than capturing both streams the first time round: bash 3.2 cannot
# put stdout and stderr into two variables without a temp file, and a temp file would break this
# script's "creates no files" contract. It costs one extra helm call on a path that has already
# failed, and nothing else.
#
# `2>&1 >/dev/null` in that order: stderr is duplicated to the current stdout (the command
# substitution) BEFORE stdout is sent to /dev/null, so only the diagnostics come back.
render_error() { # $1 = chart dir, $2 = values file ("" for chart defaults)
  local out
  set +e
  if [ -n "$2" ]; then
    out=$(helm template "$RELEASE_NAME" "$1" --values "$2" 2>&1 >/dev/null)
  else
    out=$(helm template "$RELEASE_NAME" "$1" 2>&1 >/dev/null)
  fi
  set -e
  printf '%s' "$out"
}

# Does this chart dir declare dependencies it does not vendor? That is the one cause this script
# can actually CHECK, and it is the same test internal/workspace's needsSubchartGraft applies.
unvendored_deps() { # $1 = chart dir
  [ -f "$1/Chart.yaml" ] || return 1
  [ -d "$1/charts" ] && return 1
  grep -q '^dependencies:' "$1/Chart.yaml" 2>/dev/null
}

render_failure_note() { # $1 = which side, $2 = chart dir, $3 = values file ("" for defaults)
  local err
  echo "WARNING: helm template FAILED for the ${1} chart (${2}) — no comparison possible."
  # Checked, not guessed. This line used to assert the missing-dependencies cause for EVERY
  # render failure — a bad template, a missing required value and a schema violation all got the
  # same confident diagnosis, and an operator reasonably read it as a finding.
  if unvendored_deps "$2"; then
    echo "  Cause: that chart dir declares dependencies in Chart.yaml and has no vendored charts/"
    echo "  directory, so helm cannot resolve them."
    echo "  Do NOT run 'helm dependency build' on a DEPLOYED chart dir to fix this — it mutates a"
    echo "  guarded directory. Report the failure instead."
  else
    echo "  Cause: NOT the missing-dependencies case — that dir either vendors its charts/ or"
    echo "  declares none. helm's own error is below; read it rather than assuming."
  fi
  # Without this line an operator who DID pass a values file reads "helm template FAILED" and
  # reasonably concludes their file was ignored.
  if [ "$FALLBACK_TRIED" = "yes" ]; then
    echo "  Chart defaults failed first, and this side also failed when re-rendered with ${3}."
  fi
  err=$(render_error "$2" "$3")
  if [ -n "$err" ]; then
    echo "  helm reported:"
    printf '%s\n' "$err" | sed -e '/^$/d' -e 's/^/    /'
  else
    echo "  helm produced no error output, which usually means it rendered nothing at all."
  fi
}

if [ "$OLD_RC" -ne 0 ] && [ "$NEW_RC" -ne 0 ]; then
  echo "IMAGE DIFF UNAVAILABLE: helm template failed for both charts."
  render_failure_note "old" "$OLD_CHART" "$OLD_VALUES"
  render_failure_note "new" "$NEW_CHART" "$NEW_VALUES"
  echo ""
  echo "Summary: comparison unavailable (both sides failed to render)."
  exit 0
fi

if [ "$OLD_RC" -ne 0 ] || [ "$NEW_RC" -ne 0 ]; then
  if [ "$OLD_RC" -ne 0 ]; then
    render_failure_note "old" "$OLD_CHART" "$OLD_VALUES"
    ONE_SIDE_LABEL="NEW CHART IMAGES"
    ONE_SIDE_LIST="$NEW_IMAGES"
  else
    render_failure_note "new" "$NEW_CHART" "$NEW_VALUES"
    ONE_SIDE_LABEL="OLD CHART IMAGES"
    ONE_SIDE_LIST="$OLD_IMAGES"
  fi
  echo ""
  echo "--- ${ONE_SIDE_LABEL} (one-sided listing) ---"
  if [ -n "$ONE_SIDE_LIST" ]; then
    printf '%s\n' "$ONE_SIDE_LIST" | sed -e '/^$/d' -e 's/^/  /'
  else
    echo "  (none)"
  fi
  echo ""
  echo "Summary: comparison unavailable (one side failed to render)."
  exit 0
fi

# --- Diff ---
#
# One awk pass keyed on the image path with tag/digest stripped. awk associative arrays are
# used because bash 3.2 has none (declare -A is bash 4+ and banned by smoke-check.sh).
# Tag detection looks at the LAST path segment only, so `registry:5000/img` keys correctly;
# digests (`repo@sha256:…`) are split off before tag detection.

{
  printf '%s\n' "$OLD_IMAGES" | sed -e '/^$/d' -e 's/^/OLD /'
  printf '%s\n' "$NEW_IMAGES" | sed -e '/^$/d' -e 's/^/NEW /'
} | awk '
    {
      side = $1
      comp = $2
      ref  = $3

      at = index(ref, "@")
      if (at > 0) { dig = substr(ref, at + 1); base = substr(ref, 1, at - 1) }
      else        { dig = "";                  base = ref }

      n = split(base, p, "/")
      last = p[n]
      ci = index(last, ":")
      if (ci > 0) { tag = substr(last, ci + 1); p[n] = substr(last, 1, ci - 1) }
      else        { tag = "" }

      repo = p[1]
      for (k = 2; k <= n; k++) repo = repo "/" p[k]
      name = p[n]
      # Keyed on COMPONENT + repository, not the repository alone. Two components legitimately
      # pull the same image at different tags (a chart and its subchart sharing a base image);
      # keying on the repository made the second one overwrite the first, so the diff reported a
      # single row and silently dropped one of the two versions.
      key = comp "\t" repo
      repoof[key] = repo
      compof[key] = comp

      if      (tag == "" && dig == "") ver = "(no tag)"
      else if (dig == "")              ver = tag
      else if (tag == "")              ver = "@" dig
      else                             ver = tag "@" dig

      # One component can also pull one repository at several tags (an app container and a
      # migration Job, say). Each side keeps the SET of tags, joined in input order, which
      # `sort -u` made the same order on both sides; keeping only the last tag let a change to
      # any other one vanish from the report.
      if (side == "OLD") {
        if (!(key in oldv)) { oldkeys[++on] = key; oldv[key] = ver }
        else if (!((key, ver) in oldseen)) { oldv[key] = oldv[key] ", " ver }
        oldseen[key, ver] = 1; oldname[key] = name
      } else {
        if (!(key in newv)) { newkeys[++nn] = key; newv[key] = ver }
        else if (!((key, ver) in newseen)) { newv[key] = newv[key] ", " ver }
        newseen[key, ver] = 1; newname[key] = name
      }
    }
    END {
      nadd = 0; nrem = 0; nchg = 0; nsame = 0; nflag = 0

      for (i = 1; i <= nn; i++) {
        k = newkeys[i]
        if (!(k in oldv)) { added[++nadd] = k; continue }
        if (oldv[k] != newv[k]) { changed[++nchg] = k } else { nsame++ }
      }
      for (i = 1; i <= on; i++) {
        k = oldkeys[i]
        if (!(k in newv)) { removed[++nrem] = k }
      }

      print "--- ADDED ---"
      if (nadd == 0) print "  (none)"
      for (i = 1; i <= nadd; i++) {
        k = added[i]
        print "  [" compof[k] "] " repoof[k] ":" newv[k]
      }

      print ""
      print "--- REMOVED ---"
      if (nrem == 0) print "  (none)"
      for (i = 1; i <= nrem; i++) {
        k = removed[i]
        print "  [" compof[k] "] " repoof[k] ":" oldv[k]
      }

      print ""
      print "--- CHANGED ---"
      if (nchg == 0) print "  (none)"
      for (i = 1; i <= nchg; i++) {
        k = changed[i]
        print "  [" compof[k] "] " repoof[k] ": " oldv[k] " -> " newv[k]
      }

      # FLAGS — the actionable subset. A repository/registry move means an image that used to
      # be pulled from one path now comes from another: mirrors, pull secrets and admission
      # policies keyed on the old path all break silently.
      for (i = 1; i <= nadd; i++) {
        a = added[i]
        for (j = 1; j <= nrem; j++) {
          r = removed[j]
          # Same component AND same image basename: a move within one component, not two
          # different components that happen to ship an image of the same name. Without the
          # component test, a subchart gaining `redis` while the parent dropped `redis` reads
          # as a registry move that never happened.
          if (compof[a] == compof[r] && newname[a] == oldname[r]) {
            flags[++nflag] = "BREAKING: registry/repository moved [" compof[a] "]: " repoof[r] " -> " repoof[a]
          }
        }
      }
      for (i = 1; i <= nn; i++) {
        k = newkeys[i]
        nv = split(newv[k], vs, ", ")
        for (j = 1; j <= nv; j++) {
          v = vs[j]
          if (v == "(no tag)") {
            flags[++nflag] = "BREAKING: no explicit tag [" compof[k] "]: " repoof[k]
          } else if (v == "latest" || substr(v, 1, 7) == "latest@") {
            flags[++nflag] = "BREAKING: mutable tag latest [" compof[k] "]: " repoof[k]
          }
        }
      }
      if (nadd > 0) {
        flags[++nflag] = "ADDITIVE: " nadd " new image(s) — confirm each is available to your cluster"
      }
      if (nchg > 0) {
        flags[++nflag] = "INFO: " nchg " image(s) changed tag — a major app bump can change behavior"
      }

      print ""
      print "--- FLAGS ---"
      if (nflag == 0) print "  (none)"
      for (i = 1; i <= nflag; i++) print "  " flags[i]

      print ""
      printf "Summary: %d added, %d removed, %d changed, %d unchanged\n", nadd, nrem, nchg, nsame
    }
  '

exit 0
