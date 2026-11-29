#!/usr/bin/env bash
#
# image-diff-contract-test.sh — assert image-diff.sh's degradation contract holds.
#
# Why this exists: everything else enforcing "a failed render is reported honestly" is prose in
# an agent card, and nothing checks prose — the same argument listing-contract-test.sh makes for
# discover.sh's trailer. The machine-checkable half here is the four outcomes, their exit codes,
# and — the point — that the missing-dependencies diagnosis is CHECKED rather than asserted.
#
# That last one is the regression this guards. The script used to print
#   "Common cause: that chart dir has no vendored charts/ dependencies, or a stale Chart.lock."
# for EVERY render failure, with no code testing it. A bad template, an unset required value and
# a schema violation all got the same confident wrong diagnosis, and an operator reasonably read
# it as a finding.
#
# Unlike listing-contract-test.sh this needs a real helm, because the whole subject is what
# `helm template` does with two chart directories. It therefore SKIPS loudly without one and
# lives in its own `make image-diff-check` target rather than in `make parity-check`, which CI
# runs inside a Go image with no helm.
#
# It asserts THIS SCRIPT's output, never helm's wording. The executor image and CI now both pin
# helm 4.2.4, so the version skew that first motivated this rule is gone — but the rule is not:
# helm's error text is not a contract, a dev Mac runs whatever brew last installed, and the pin
# moves on its own schedule. Asserting our own output is what keeps this test about the
# degradation contract rather than about a helm release note.
#
# Portability: macOS /bin/bash 3.2 and BSD userland. See CLAUDE.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Invoked via `bash`, exactly as .claude/settings.json's allow-rules and every agent
# card do — the script carries no exec bit and must not need one.
DIFF="${SCRIPT_DIR}/image-diff.sh"

if ! command -v helm >/dev/null 2>&1; then
  echo "SKIP: helm is not installed — this contract needs a real renderer."
  echo "RESULT: SKIPPED"
  exit 0
fi

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "  FAIL: $*"; FAILURES=$((FAILURES + 1)); }
ok() { echo "  ok: $*"; }

# --- fixtures ---------------------------------------------------------------
#
# good/     renders, one image.
# nodeps/   renders, and declares NO dependencies — the control that proves the
#           missing-dependencies branch is a check and not a constant.
# unvendored/ declares a dependency and vendors no charts/ — helm refuses to render.
# broken/   vendors nothing and declares nothing, but has a template helm cannot parse —
#           this is the case the old canned message described wrongly.

mk_chart() { # $1 = dir, $2 = extra Chart.yaml lines
  mkdir -p "$TMP/$1/templates"
  {
    echo "apiVersion: v2"
    echo "name: $1"
    echo "version: 1.0.0"
    # `if`, not `[ … ] && …`: with an empty $2 the && short-circuits to status 1, which is the
    # group's status, which `set -e` turns into a silent exit before a single assertion runs.
    if [ -n "$2" ]; then
      printf '%s\n' "$2"
    fi
  } > "$TMP/$1/Chart.yaml"
}

mk_chart good ""
cat > "$TMP/good/templates/d.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: good
spec:
  template:
    spec:
      containers:
        - name: c
          image: registry.example.com/app:1.0.0
YAML

mk_chart nodeps ""
cp "$TMP/good/templates/d.yaml" "$TMP/nodeps/templates/d.yaml"

mk_chart unvendored "dependencies:
  - name: absent-subchart
    version: 1.0.0
    repository: https://example.invalid/charts"
cp "$TMP/good/templates/d.yaml" "$TMP/unvendored/templates/d.yaml"

mk_chart broken ""
# Not a dependency problem at all: a template that cannot render.
printf '%s\n' '{{ this is not valid template syntax' > "$TMP/broken/templates/d.yaml"

# vendored/ is the case that makes the charts/ half of the check load-bearing: it DOES declare a
# dependency, and it DOES vendor it, and it still fails to render for an unrelated reason. A rule
# that only tested "declares dependencies" would blame the dependency here and be wrong.
mk_chart vendored "dependencies:
  - name: sub
    version: 1.0.0"
mkdir -p "$TMP/vendored/charts/sub/templates"
{
  echo "apiVersion: v2"
  echo "name: sub"
  echo "version: 1.0.0"
} > "$TMP/vendored/charts/sub/Chart.yaml"
printf '%s\n' '{{ still not valid template syntax' > "$TMP/vendored/templates/d.yaml"

# shared/ is what makes the component key load-bearing: a parent and its subchart both pull the
# SAME repository at DIFFERENT tags. Keyed on the repository alone one silently overwrites the
# other and the diff reports a single row, dropping one of the two versions entirely.
# The chart NAME is fixed across both sides on purpose: the component key includes it, so two
# dirs holding differently-named charts would read as add+remove rather than changed — correct
# behaviour, and not what this case is testing.
mk_shared() { # $1 = dir, $2 = parent tag, $3 = subchart tag
  mkdir -p "$TMP/$1/templates" "$TMP/$1/charts/sub/templates"
  {
    echo "apiVersion: v2"
    echo "name: shared"
    echo "version: 1.0.0"
    echo "dependencies:"
    echo "  - name: sub"
    echo "    version: 1.0.0"
  } > "$TMP/$1/Chart.yaml"
  {
    echo "apiVersion: v2"
    echo "name: sub"
    echo "version: 1.0.0"
  } > "$TMP/$1/charts/sub/Chart.yaml"
  cat > "$TMP/$1/templates/d.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: parent
spec:
  template:
    spec:
      containers:
        - name: c
          image: registry.example.com/shared:$2
YAML
  cat > "$TMP/$1/charts/sub/templates/d.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: sub
spec:
  template:
    spec:
      containers:
        - name: c
          image: registry.example.com/shared:$3
YAML
}

mk_shared sharedold 1.0.0 2.0.0
mk_shared sharednew 1.1.0 2.2.0

# reqval/ and reqvalnew/ are the case the fallback exists for, minimised: a REQUIRED value with
# no chart default, so the chart cannot render at defaults AT ALL. Before --fallback-values the
# image diff was permanently unavailable for every such chart — honestly reported, and
# unavailable on every single run. langfuse is the real one (langfuse.salt); vault, grafana and
# anything with a mandatory secret or ingress host are the same shape.
#
# The two differ in repository so a successful comparison yields one ADDED and one REMOVED,
# which is what proves BOTH sides rendered rather than one.
mk_reqval() { # $1 = dir, $2 = repository
  mkdir -p "$TMP/$1/templates"
  {
    echo "apiVersion: v2"
    echo "name: $1"
    echo "version: 1.0.0"
  } > "$TMP/$1/Chart.yaml"
  cat > "$TMP/$1/templates/d.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: $1
spec:
  template:
    spec:
      containers:
        - name: c
          image: $2:{{ required "tag is required" .Values.tag }}
YAML
}

mk_reqval reqval registry.example.com/app
mk_reqval reqvalnew registry.example.com/app-v2

# deftag/ renders at defaults AND takes a values override, which is the only fixture that can
# detect a ONE-SIDED retry: paired with reqval it stays at 1.0.0 if the fallback re-renders only
# the failing side, and moves to the file's 9.9.9 if the retry is symmetric.
mk_chart deftag ""
cat > "$TMP/deftag/templates/d.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: deftag
spec:
  template:
    spec:
      containers:
        - name: c
          image: registry.example.com/app:{{ .Values.tag | default "1.0.0" }}
YAML

printf 'tag: 9.9.9\n' > "$TMP/vals.yaml"
printf 'nothing: here\n' > "$TMP/vals-useless.yaml"

run() { # $1 = old, $2 = new; echoes output, sets RC
  set +e
  OUT=$(bash "$DIFF" --old-chart "$TMP/$1" --new-chart "$TMP/$2" 2>&1)
  RC=$?
  set -e
}

run_fb() { # $1 = old, $2 = new, $3 = fallback values file (relative to $TMP); sets OUT/RC
  set +e
  OUT=$(bash "$DIFF" --old-chart "$TMP/$1" --new-chart "$TMP/$2" \
    --fallback-values "$TMP/$3" 2>&1)
  RC=$?
  set -e
}

# --- 1. both sides render -----------------------------------------------------
echo "--- 1. both sides render: a real comparison, exit 0 ---"
run good nodeps
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"IMAGE DIFF UNAVAILABLE"*|*"IMAGE DIFF SKIPPED"*) fail "reported a degradation on a good pair" ;;
  *Summary:*) ok "produced a summary" ;;
  *) fail "no Summary line: $OUT" ;;
esac

# --- 2. one side fails --------------------------------------------------------
echo "--- 2. one side fails: one-sided listing, still exit 0 ---"
run unvendored good
[ "$RC" -eq 0 ] || fail "exit $RC, want 0 — a missing image diff must never fail the pipeline"
case "$OUT" in
  *"one-sided listing"*) ok "kept the surviving side's listing" ;;
  *) fail "no one-sided listing: $OUT" ;;
esac
case "$OUT" in
  *"comparison unavailable (one side failed to render)"*) ok "summary names the one-sided case" ;;
  *) fail "wrong summary for the one-sided case" ;;
esac

# --- 3. both sides fail -------------------------------------------------------
echo "--- 3. both sides fail: distinct outcome, no listing, still exit 0 ---"
run unvendored broken
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"IMAGE DIFF UNAVAILABLE"*) ok "declared the both-sides outcome" ;;
  *) fail "both-sides failure did not print IMAGE DIFF UNAVAILABLE" ;;
esac
case "$OUT" in
  # SKILL.md's precondition table used to claim this case prints a one-sided listing. It does
  # not, and cannot — there is no surviving side.
  *"one-sided listing"*) fail "claimed a one-sided listing with no side that rendered" ;;
  *) ok "no listing offered when neither side rendered" ;;
esac

# --- 4. the diagnosis is CHECKED, both directions -----------------------------
echo "--- 4. the missing-dependencies diagnosis is checked, not asserted ---"
run unvendored good
case "$OUT" in
  *"declares dependencies in Chart.yaml and has no vendored charts/"*)
    ok "named the dependency cause where it is true" ;;
  *) fail "did not identify the real missing-dependencies case" ;;
esac

run broken good
case "$OUT" in
  *"NOT the missing-dependencies case"*)
    ok "refused to blame dependencies where none are declared" ;;
  *) fail "blamed dependencies for a template error — the exact regression this guards" ;;
esac

# The other half of the check, and it needs its own case: a chart that declares dependencies AND
# vendors them, failing for an unrelated reason. Without this the `[ -d charts ]` test can be
# deleted and every other assertion still passes.
run vendored good
case "$OUT" in
  *"NOT the missing-dependencies case"*)
    ok "refused to blame dependencies that are actually vendored" ;;
  *) fail "blamed a vendored dependency — the charts/ half of the check is not working" ;;
esac
case "$OUT" in
  *"helm reported:"*) ok "passed helm's own error through" ;;
  *) fail "swallowed helm's error instead of reporting it" ;;
esac

# --- 5. argument handling still fails loudly ----------------------------------
echo "--- 5. a missing chart dir is a real error, not a degradation ---"
set +e
bash "$DIFF" --old-chart "$TMP/good" --new-chart "$TMP/does-not-exist" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "missing chart dir exited $rc, want 1"
[ "$rc" -eq 1 ] && ok "exit 1 on a nonexistent chart dir"

echo ""
echo "--- 6. images are attributed to the component that rendered them ---"
run sharedold sharednew
if grep -q '\[sub\]' <<<"$OUT"; then

  ok "named the subchart that owns its image"
else
  fail "no component attribution: a reader cannot tell the app's image from a dependency's"
fi
if grep -q '\[shared\]' <<<"$OUT"; then
  ok "named the parent chart too"
else
  fail "the parent's own image was not attributed"
fi

echo "--- 7. two components sharing one repository do not collapse ---"
# Both moved, at different tags. Keyed on the repository alone only ONE row survives.
CHANGED_ROWS=$(printf '%s' "$OUT" | awk '/^--- CHANGED ---/{f=1;next} /^$/{f=0} f && /registry.example.com\/shared/{n++} END{print n+0}')
if [ "$CHANGED_ROWS" -eq 2 ]; then
  ok "kept both components' versions of the shared repository"
else
  fail "shared repository collapsed to ${CHANGED_ROWS} row(s) — one component's tag was dropped"
fi

# --- 8. the fallback makes a required-value chart comparable at all -----------
echo "--- 8. --fallback-values: a chart that cannot render at defaults is compared ---"
run_fb reqval reqvalnew vals.yaml
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"IMAGE DIFF UNAVAILABLE"*) fail "still unavailable with a usable fallback values file" ;;
  *"one-sided listing"*) fail "reported one side when both should have rendered" ;;
  *Summary:*) ok "produced a real comparison" ;;
  *) fail "no Summary line: $OUT" ;;
esac
case "$OUT" in
  *"1 added"*) ok "both sides rendered (the new repository shows up as added)" ;;
  *) fail "expected an added row proving the NEW side rendered: $OUT" ;;
esac

# --- 9. POSITIVE CONTROL: no flag, no fallback --------------------------------
# Without this the whole feature could be "always render with the values file", which passes
# case 8 and destroys the upstream-defaults contract every other caller depends on.
echo "--- 9. no --fallback-values: the same pair still degrades ---"
run reqval reqvalnew
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"IMAGE DIFF UNAVAILABLE"*) ok "unchanged behaviour with no fallback flag" ;;
  *) fail "a required-value chart rendered without a values file — the fallback is not opt-in" ;;
esac

# --- 10. the caveat flips, in BOTH directions ---------------------------------
echo "--- 10. the header states WHICH values produced the tags ---"
run_fb reqval reqvalnew vals.yaml
case "$OUT" in
  *"NOT upstream"*) ok "said the tags are not upstream defaults" ;;
  *) fail "fallback render did not disclaim the upstream-defaults reading: $OUT" ;;
esac
case "$OUT" in
  *"chart defaults would not render"*) ok "said why the fallback was used" ;;
  *) fail "did not say the defaults render failed first" ;;
esac
case "$OUT" in
  *"tags below are UPSTREAM defaults"*) fail "kept the upstream-defaults note on a values render" ;;
  *) ok "dropped the upstream-defaults note where it would be false" ;;
esac
run good nodeps
case "$OUT" in
  *"tags below are UPSTREAM defaults"*) ok "kept the upstream-defaults note where it is true" ;;
  *) fail "lost the upstream-defaults note on an ordinary defaults render" ;;
esac

# --- 11. a good pair IGNORES the fallback file --------------------------------
echo "--- 11. the fallback is only consulted when a render fails ---"
run_fb good nodeps vals.yaml
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"tags below are UPSTREAM defaults"*) ok "still an upstream-defaults comparison" ;;
  *) fail "a good pair used the fallback file: $OUT" ;;
esac
case "$OUT" in
  *vals.yaml*) fail "named the fallback file on a run that did not need it" ;;
  *) ok "did not mention the unused fallback file" ;;
esac

# --- 12. a useless fallback still degrades, and says it tried -----------------
echo "--- 12. a fallback that does not help: degrade, and disclose the retry ---"
run_fb reqval reqvalnew vals-useless.yaml
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"IMAGE DIFF UNAVAILABLE"*) ok "still declared the both-sides outcome" ;;
  *) fail "a useless fallback file must not be reported as a comparison" ;;
esac
case "$OUT" in
  *"also failed when re-rendered with"*) ok "disclosed that the values file was tried" ;;
  *) fail "an operator who passed a file must not read 'FAILED' as 'your file was ignored'" ;;
esac

# --- 13. argument handling ----------------------------------------------------
echo "--- 13. bad --fallback-values arguments are errors, not degradations ---"
set +e
OUT=$(bash "$DIFF" --old-chart "$TMP/good" --new-chart "$TMP/nodeps" \
  --fallback-values "$TMP/does-not-exist.yaml" 2>&1)
RC=$?
set -e
[ "$RC" -eq 1 ] && ok "exit 1 on a nonexistent fallback file" || fail "exit $RC, want 1"
set +e
OUT=$(bash "$DIFF" --old-chart "$TMP/good" --new-chart "$TMP/nodeps" \
  --fallback-values "$TMP/vals.yaml" --old-values "$TMP/vals.yaml" 2>&1)
RC=$?
set -e
[ "$RC" -eq 1 ] && ok "exit 1 when combined with --old-values" || fail "exit $RC, want 1"
case "$OUT" in
  *"mutually exclusive"*) ok "named the conflict" ;;
  *) fail "the exclusivity error did not say what was wrong: $OUT" ;;
esac

# --- 14. the retry is SYMMETRIC ----------------------------------------------
# The design decision this whole feature turns on. Re-rendering only the failing side compares
# old@defaults against new@values, which is a diff of the VALUES FILE rather than of the chart:
# every tag the file pins surfaces as CHANGED. deftag renders 1.0.0 at defaults and 9.9.9 with
# the file, so a one-sided retry leaves 1.0.0 in the output and this case catches it.
echo "--- 14. both sides are re-rendered, never only the failing one ---"
run_fb reqval deftag vals.yaml
[ "$RC" -eq 0 ] || fail "exit $RC, want 0"
case "$OUT" in
  *"one-sided listing"*) fail "did not re-render the failing side" ;;
  *) ok "produced a two-sided comparison" ;;
esac
case "$OUT" in
  *9.9.9*) ok "the side that DID render at defaults was re-rendered with the file" ;;
  *) fail "the good side kept its defaults render — the retry is one-sided: $OUT" ;;
esac
case "$OUT" in
  *1.0.0*) fail "a defaults-rendered tag survived into a values-rendered comparison" ;;
  *) ok "no defaults-rendered tag left in the output" ;;
esac

echo "--- 15. one component, one repository, two tags: a change to either is reported ---"
# app 1.0.0 + migrate 0.9.0 -> both 1.0.0. Keeping only the last tag per repository read this as
# "unchanged", because the sorted last tag (1.0.0) is the same on both sides.
for side in twotag-old twotag-new; do
  mk_chart "$side" ""
  # Same chart name on both sides: the component is the chart, and it must match to compare.
  printf '%s\n' "apiVersion: v2" "name: twotag" "version: 1.0.0" > "$TMP/$side/Chart.yaml"
  if [ "$side" = twotag-old ]; then mtag=0.9.0; else mtag=1.0.0; fi
  printf '%s\n' "apiVersion: v1" "kind: Pod" "metadata:" "  name: p" "spec:" "  containers:" \
    "    - name: app" "      image: registry.example.com/app:1.0.0" \
    "    - name: migrate" "      image: registry.example.com/app:${mtag}" > "$TMP/$side/templates/p.yaml"
done
run twotag-old twotag-new
case "$OUT" in
  *"registry.example.com/app: 0.9.0, 1.0.0 -> 1.0.0"*) ok "the dropped 0.9.0 shows as CHANGED" ;;
  *) fail "a tag change behind a second container was lost: $OUT" ;;
esac

if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: PASS"
else
  echo "RESULT: FAIL — ${FAILURES} assertion(s)"
  exit 1
fi
