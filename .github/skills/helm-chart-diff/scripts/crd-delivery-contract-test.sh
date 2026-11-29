#!/usr/bin/env bash
# crd-delivery-contract-test.sh — assert crd-delivery.sh finds and labels every CRD delivery path.
# Needs no helm and no network, so helmup CI runs it with every other *-test.sh.
# Portability: macOS /bin/bash 3.2 and BSD userland. See CLAUDE.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRD="${SCRIPT_DIR}/crd-delivery.sh"

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "  FAIL: $*"; FAILURES=$((FAILURES + 1)); }
ok() { echo "  ok: $*"; }

# crd_doc <group> [annotation-lines...] — a minimal CRD manifest on stdout.
crd_doc() {
  local group="$1"
  shift
  echo "apiVersion: apiextensions.k8s.io/v1"
  echo "kind: CustomResourceDefinition"
  echo "metadata:"
  echo "  name: widgets.${group}"
  if [ "$#" -gt 0 ]; then
    echo "  annotations:"
    for a in "$@"; do
      echo "    $a"
    done
  fi
  echo "spec:"
  echo "  group: ${group}"
}

put() { # $1 = path; stdin = content
  mkdir -p "$(dirname "$1")"
  cat > "$1"
}

# expect_row <out> <file> <change> <delivery> <applies> <group> <keep> <name>
expect_row() {
  local out="$1" want
  want=$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$2" "$3" "$4" "$5" "$6" "$7")
  # A here-string, not a pipe: grep -q exits early and pipefail reads printf's SIGPIPE as no match.
  if grep -Fxq -- "$want" <<<"$out"; then
    ok "$8"
  else
    fail "$8 — wanted row [$want], got:"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
}

expect_no_row() { # $1 = out, $2 = file, $3 = name
  if awk -F'\t' -v f="$2" '$1 == f { hit = 1 } END { exit !hit }' <<<"$1"; then
    fail "$3 — unexpected row for $2"
  else
    ok "$3"
  fi
}

NEW="$TMP/new"
OLD="$TMP/old"
mkdir -p "$NEW/templates" "$OLD/templates"

crd_doc a.example.io | put "$OLD/crds/changed.yaml"
crd_doc a.example.io "x: y" | put "$NEW/crds/changed.yaml"
crd_doc b.example.io | put "$NEW/crds/added.yaml"
crd_doc c.example.io | put "$OLD/crds/removed.yaml"
crd_doc d.example.io | put "$OLD/charts/sub/crds/sub.yaml"
crd_doc d.example.io "x: y" | put "$NEW/charts/sub/crds/sub.yaml"
crd_doc e.example.io | put "$OLD/templates/crds/legacy.yaml"
crd_doc e.example.io "x: y" | put "$NEW/templates/crds/legacy.yaml"
crd_doc f.example.io | put "$NEW/templates/foo.yaml"
crd_doc g.example.io | put "$OLD/templates/gone.yaml"
crd_doc h.example.io '"helm.sh/resource-policy": keep' | put "$OLD/templates/kept.yaml"
crd_doc i.example.io 'helm.sh/hook: pre-install' | put "$NEW/templates/hook-install.yaml"
crd_doc j.example.io 'helm.sh/hook: pre-install,pre-upgrade' | put "$NEW/templates/hook-upgrade.yaml"
crd_doc k.example.io 'helm.sh/hook: {{ .Values.x }}' | put "$NEW/templates/hook-tpl.yaml"
crd_doc l.example.io | put "$OLD/templates/same.yaml"
crd_doc l.example.io | put "$NEW/templates/same.yaml"
crd_doc m.example.io | put "$OLD/crds/same.yaml"
crd_doc m.example.io | put "$NEW/crds/same.yaml"
printf 'kind: Deployment\nmetadata:\n  name: a\n' | put "$OLD/templates/deploy.yaml"
printf 'kind: Deployment\nmetadata:\n  name: b\n' | put "$NEW/templates/deploy.yaml"
crd_doc n.example.io | put "$OLD/templates/moved.yaml"
crd_doc n.example.io | put "$NEW/crds/moved.yaml"
printf 'kind: ConfigMap\nmetadata:\n  name: crd-carrier\ndata:\n  crd.yaml: |\n    apiVersion: apiextensions.k8s.io/v1\n    kind: CustomResourceDefinition\n    spec:\n      group: o.example.io\n' \
  | put "$NEW/templates/cm-crd.yaml"
printf 'kind: Job\nmetadata:\n  name: crd-installer\n' | put "$NEW/templates/crds/job.yaml"
printf 'kind: {{ .Values.kind }}\nspec:\n  group: p.example.io\n' | put "$NEW/templates/crds/tpl-kind.yaml"
printf '{{- define "c.crd" -}}\nkind: CustomResourceDefinition\nspec:\n  group: q.example.io\n{{- end -}}\n' \
  | put "$NEW/templates/_helpers.tpl"
printf '{{- define "c.crd2" -}}\nkind: CustomResourceDefinition\nspec:\n  group: r.example.io\n{{- end -}}\n' \
  | put "$NEW/templates/_crd.yaml"
printf 'kind: CustomResourceDefinition\nmetadata:\n  name: s\n  labels:\n    group: wrong\nspec:\n  group: correct.io\n' \
  | put "$NEW/templates/labels-group.yaml"
printf '{\n  "apiVersion": "apiextensions.k8s.io/v1",\n  "kind": "CustomResourceDefinition",\n  "spec": {"group": "t.example.io"}\n}\n' \
  | put "$NEW/templates/json-crd.json"
printf '{"kind": "ConfigMap", "data": {"crd": "{\\"kind\\": \\"CustomResourceDefinition\\"}"}}\n' \
  | put "$NEW/templates/json-cm.json"
printf '{"kind": "CustomResourceDefinition", "metadata": {"annotations": {"helm.sh/resource-policy": "keep"}}}\n' \
  | put "$OLD/templates/json-kept.json"
printf '{"kind": "CustomResourceDefinition", "metadata": {"annotations": {"x": "\\"helm.sh/resource-policy\\": \\"keep\\""}}}\n' \
  | put "$OLD/templates/json-escaped.json"
printf '{"apiVersion": "v1", "kind": "ConfigMap", "data": {"kind": "CustomResourceDefinition"}}\n' \
  | put "$OLD/templates/json-cm-nested.json"
printf '{\n  "metadata": {"kind": "ConfigMap"},\n  "kind"\n    : "CustomResourceDefinition"\n}\n' \
  | put "$NEW/templates/json-root-late.json"
printf 'apiVersion: apiextensions.k8s.io/v1\nkind: CustomResourceDefinition # served by the operator\nmetadata:\n  name: z\nspec:\n  group: z.example.io\n' \
  | put "$NEW/templates/kind-comment.yaml"
printf 'kind: CustomResourceDefinition#not-a-comment\nspec:\n  group: za.example.io\n' \
  | put "$NEW/templates/kind-hash.yaml"
crd_doc u.example.io '# helm.sh/resource-policy: keep' | put "$OLD/templates/keep-comment.yaml"
crd_doc v.example.io 'note: |' '  helm.sh/resource-policy: keep' | put "$OLD/templates/keep-scalar.yaml"
{ crd_doc w.example.io; echo "  description: |"; echo "    helm.sh/resource-policy: keep"; } \
  | put "$OLD/templates/keep-spec.yaml"
crd_doc x.example.io '{{- if .Values.keep }}' 'helm.sh/resource-policy: keep' '{{- end }}' \
  | put "$OLD/templates/keep-guarded.yaml"
printf 'kind: CustomResourceDefinition\nmetadata:\n  name: y\n  annotations: {a: b, helm.sh/resource-policy: keep}\nspec:\n  group: y.example.io\n' \
  | put "$OLD/templates/keep-flow.yaml"
{ crd_doc aa.example.io; echo "  description: |"; echo "    helm.sh/hook: pre-install"; } \
  | put "$OLD/templates/hook-spec.yaml"
crd_doc ab.example.io 'note: |' '  helm.sh/hook: pre-install' | put "$NEW/templates/hook-scalar.yaml"
crd_doc ac.example.io 'helm.sh/hook-weight: "5"' | put "$NEW/templates/hook-weight.yaml"
printf 'kind: CustomResourceDefinition\nmetadata:\n  name: ad\n  annotations: {a: b, helm.sh/hook: pre-upgrade}\nspec:\n  group: ad.example.io\n' \
  | put "$NEW/templates/hook-flow.yaml"
flow_crd() { # $1 = group, $2 = flow-style annotations map
  printf 'kind: CustomResourceDefinition\nmetadata:\n  name: %s\n  annotations: %s\nspec:\n  group: %s\n' "$1" "$2" "$1"
}
flow_crd ae.example.io '{description: "see helm.sh/hook: pre-install docs", team: platform}' \
  | put "$OLD/templates/value-substring-hook-flow.yaml"
flow_crd af.example.io '{description: "see helm.sh/resource-policy: keep", team: platform}' \
  | put "$OLD/templates/value-substring-keep-flow.yaml"
flow_crd ag.example.io '{description: "x helm.sh/resource-policy: keep, y", team: platform}' \
  | put "$OLD/templates/value-comma-keep-flow.yaml"
flow_crd ah.example.io "{description: 'a,helm.sh/resource-policy: keep,b'}" \
  | put "$OLD/templates/value-squote-keep-flow.yaml"
flow_crd ai.example.io '{description: "a, b", helm.sh/hook: pre-upgrade}' \
  | put "$NEW/templates/hook-flow-after-quoted.yaml"
flow_crd aj.example.io '{"helm.sh/hook": "pre-install"}' | put "$NEW/templates/hook-flow-quoted-key.yaml"
flow_crd ak.example.io '{helm.sh/hook: {{ .Values.hook }}}' | put "$NEW/templates/hook-flow-tpl.yaml"
flow_crd al.example.io "{note: 'it''s, fine', \"helm.sh/resource-policy\": keep}" \
  | put "$OLD/templates/keep-flow-after-quoted.yaml"
flow_crd am.example.io '{a: {helm.sh/resource-policy: keep}}' | put "$OLD/templates/keep-flow-nested.yaml"
flow_crd an.example.io $'{a: b # , helm.sh/resource-policy: keep}\n    }' \
  | put "$OLD/templates/keep-flow-comment.yaml"
flow_crd ao.example.io $'{a: b # , helm.sh/hook: pre-install}\n    }' | put "$OLD/templates/hook-flow-comment.yaml"
printf '{"kind": "CustomResourceDefinition", "metadata": {"annotations": {"helm.sh/hook": "pre-upgrade"}}}\n' \
  | put "$NEW/templates/json-hook.json"
printf '{"kind": "CustomResourceDefinition", "metadata": {"name": "x"}, "spec": {"x": {"helm.sh/hook": "pre-install"}}}\n' \
  | put "$OLD/templates/json-hook-nested.json"
printf '{"kind": "CustomResourceDefinition", "metadata": {"name": "x"}, "spec": {"x": {"helm.sh/resource-policy": "keep"}}}\n' \
  | put "$OLD/templates/json-keep-nested.json"
printf '{"kind": "CustomResourceDefinition", "metadata": {"labels": {"helm.sh/resource-policy": "keep"}}}\n' \
  | put "$OLD/templates/json-keep-labels.json"
printf '{\n  "kind": "CustomResourceDefinition",\n  "metadata": {\n    "annotations": {\n      "helm.sh/resource-policy" : "keep"\n    }\n  }\n}\n' \
  | put "$OLD/templates/json-keep-pretty.json"

echo "--- labelling ---"
rc=0
OUT=$(bash "$CRD" "$NEW" "$OLD" 2>/dev/null) || rc=$?
if [ "$rc" -eq 0 ]; then ok "exits 0 on a normal diff"; else fail "exit $rc on a normal diff"; fi

expect_row "$OUT" crds/changed.yaml changed crds-dir no a.example.io "" \
  "root crds/ change is crds-dir and not applied by helm upgrade"
expect_row "$OUT" crds/added.yaml added crds-dir no b.example.io "" \
  "root crds/ addition is crds-dir/no"
expect_row "$OUT" crds/removed.yaml removed crds-dir no c.example.io "" \
  "root crds/ removal is crds-dir/no (helm never deletes it)"
expect_row "$OUT" charts/sub/crds/sub.yaml changed crds-dir no d.example.io "" \
  "vendored subchart crds/ is crds-dir/no"
expect_row "$OUT" templates/crds/legacy.yaml changed template yes e.example.io "" \
  "templates/crds/ keeps being detected, as a template helm upgrade applies"
expect_row "$OUT" templates/foo.yaml added template yes f.example.io "" \
  "a CRD outside any crds/ subdir under templates/ is found by kind"
expect_row "$OUT" templates/gone.yaml removed template yes g.example.io false \
  "removed template CRD without resource-policy keep reports keep_policy false"
expect_row "$OUT" templates/kept.yaml removed template yes h.example.io true \
  "removed template CRD with resource-policy keep reports keep_policy true"
expect_row "$OUT" templates/hook-install.yaml added hook no i.example.io "" \
  "literal pre-install-only hook does not apply on upgrade"
expect_row "$OUT" templates/hook-upgrade.yaml added hook yes j.example.io "" \
  "literal hook naming pre-upgrade applies on upgrade"
expect_row "$OUT" templates/hook-tpl.yaml added hook unknown k.example.io "" \
  "templated hook annotation is unknown, never guessed"
expect_row "$OUT" templates/moved.yaml removed template yes n.example.io false \
  "templates-to-crds move emits the deleting template row"
expect_row "$OUT" crds/moved.yaml added crds-dir no n.example.io "" \
  "templates-to-crds move emits the not-applied crds-dir row"
expect_no_row "$OUT" templates/same.yaml "identical template CRD produces no row"
expect_no_row "$OUT" crds/same.yaml "identical root CRD produces no row"
expect_no_row "$OUT" templates/deploy.yaml "a changed non-CRD template produces no row"
expect_no_row "$OUT" templates/cm-crd.yaml "a CRD indented inside a ConfigMap block scalar produces no row"
expect_no_row "$OUT" templates/crds/job.yaml "a literal non-CRD kind under templates/crds/ produces no row"
expect_row "$OUT" templates/crds/tpl-kind.yaml added template yes p.example.io "" \
  "a templated kind under templates/crds/ still counts by path"
expect_no_row "$OUT" templates/_helpers.tpl "a _helpers.tpl partial with a CRD define produces no row"
expect_no_row "$OUT" templates/_crd.yaml "a _-prefixed .yaml partial with a CRD define produces no row"
expect_row "$OUT" templates/labels-group.yaml added template yes correct.io "" \
  "group is read from spec.group, never metadata.labels.group"
expect_row "$OUT" templates/json-crd.json added template yes "" "" \
  "a JSON CRD outside any crds/ subdir under templates/ is found by its kind key"
expect_no_row "$OUT" templates/json-cm.json "a CRD escaped inside a JSON string produces no row"
expect_row "$OUT" templates/json-kept.json removed template yes "" true \
  "removed JSON template CRD with resource-policy keep reports keep_policy true"
expect_row "$OUT" templates/json-escaped.json removed template yes "" false \
  "resource-policy keep escaped inside a JSON string is not an annotation"
expect_no_row "$OUT" templates/json-cm-nested.json \
  "a ConfigMap whose data holds kind: CustomResourceDefinition is not a removed CRD"
expect_row "$OUT" templates/json-root-late.json added template yes "" "" \
  "only the root kind decides a JSON file, not a nested kind read first"
expect_row "$OUT" templates/kind-comment.yaml added template yes z.example.io "" \
  "a YAML CRD kind line with a trailing comment is still a CRD"
expect_no_row "$OUT" templates/kind-hash.yaml "a # glued to the kind scalar is not a comment, so not a CRD"
expect_row "$OUT" templates/keep-comment.yaml removed template yes u.example.io false \
  "a commented-out resource-policy keep is not an annotation"
expect_row "$OUT" templates/keep-scalar.yaml removed template yes v.example.io false \
  "resource-policy keep inside an annotation's block scalar is not an annotation"
expect_row "$OUT" templates/keep-spec.yaml removed template yes w.example.io false \
  "resource-policy keep inside a spec block scalar is not an annotation"
expect_row "$OUT" templates/keep-guarded.yaml removed template yes x.example.io true \
  "resource-policy keep behind a template conditional still counts"
expect_row "$OUT" templates/keep-flow.yaml removed template yes y.example.io true \
  "resource-policy keep in a flow-style annotations map counts"
expect_row "$OUT" templates/hook-spec.yaml removed template yes aa.example.io false \
  "helm.sh/hook inside a spec block scalar is not a hook, so the removal still warns"
expect_row "$OUT" templates/hook-scalar.yaml added template yes ab.example.io "" \
  "helm.sh/hook inside an annotation's block scalar is not a hook"
expect_row "$OUT" templates/hook-weight.yaml added template yes ac.example.io "" \
  "helm.sh/hook-weight alone is not a hook annotation"
expect_row "$OUT" templates/hook-flow.yaml added hook yes ad.example.io "" \
  "helm.sh/hook in a flow-style annotations map counts"
expect_row "$OUT" templates/value-substring-hook-flow.yaml removed template yes ae.example.io false \
  "helm.sh/hook inside a quoted flow-style value is not a hook, so the removal still warns"
expect_row "$OUT" templates/value-substring-keep-flow.yaml removed template yes af.example.io false \
  "resource-policy keep inside a quoted flow-style value is not an annotation"
expect_row "$OUT" templates/value-comma-keep-flow.yaml removed template yes ag.example.io false \
  "resource-policy keep before a comma inside a quoted flow-style value is not an annotation"
expect_row "$OUT" templates/value-squote-keep-flow.yaml removed template yes ah.example.io false \
  "resource-policy keep inside a single-quoted flow-style value is not an annotation"
expect_row "$OUT" templates/hook-flow-after-quoted.yaml added hook yes ai.example.io "" \
  "a flow-style hook after a quoted value holding a comma still counts"
expect_row "$OUT" templates/hook-flow-quoted-key.yaml added hook no aj.example.io "" \
  "a quoted flow-style helm.sh/hook key counts"
expect_row "$OUT" templates/hook-flow-tpl.yaml added hook unknown ak.example.io "" \
  "a templated flow-style hook value is unknown, never guessed"
expect_row "$OUT" templates/keep-flow-after-quoted.yaml removed template yes al.example.io true \
  "a quoted flow-style resource-policy keep after an escaped quote still counts"
expect_row "$OUT" templates/keep-flow-nested.yaml removed template yes am.example.io false \
  "resource-policy keep in a map nested inside flow annotations is not an annotation"
expect_row "$OUT" templates/keep-flow-comment.yaml removed template yes an.example.io false \
  "resource-policy keep after a flow-style comment is not an annotation"
expect_row "$OUT" templates/hook-flow-comment.yaml removed template yes ao.example.io false \
  "helm.sh/hook after a flow-style comment is not a hook, so the removal still warns"
expect_row "$OUT" templates/json-hook.json added hook yes "" "" \
  "a JSON CRD's metadata.annotations helm.sh/hook counts"
expect_row "$OUT" templates/json-hook-nested.json removed template yes "" false \
  "helm.sh/hook nested under a JSON spec is not a hook, so the removal still warns"
expect_row "$OUT" templates/json-keep-nested.json removed template yes "" false \
  "resource-policy keep nested under a JSON spec does not suppress the deletion warning"
expect_row "$OUT" templates/json-keep-labels.json removed template yes "" false \
  "resource-policy keep under JSON metadata.labels is not an annotation"
expect_row "$OUT" templates/json-keep-pretty.json removed template yes "" true \
  "resource-policy keep in pretty-printed JSON annotations counts"

echo "--- degradation ---"
rc=0
OUT=$(bash "$CRD" "$NEW" "$TMP/does-not-exist" 2>/dev/null) || rc=$?
if [ "$rc" -eq 0 ]; then ok "missing deployed dir still exits 0"; else fail "missing deployed dir exited $rc"; fi
added=$(printf '%s\n' "$OUT" | awk -F '\t' '$2 == "added"' | wc -l | tr -d ' ')
total=$(printf '%s\n' "$OUT" | sed '/^$/d' | wc -l | tr -d ' ')
if [ "$total" -gt 0 ] && [ "$added" = "$total" ]; then
  ok "missing deployed dir reports every target CRD as added ($total)"
else
  fail "missing deployed dir: $added of $total rows are added"
fi
ERR=$(bash "$CRD" "$NEW" "$TMP/does-not-exist" 2>&1 >/dev/null || true)
if grep -q 'deployed chart dir not found' <<<"$ERR"; then
  ok "missing deployed dir is reported, not silent"
else
  fail "missing deployed dir was not reported on stderr"
fi

echo "--- packaged subcharts ---"
# macOS bsdtar would otherwise pack ._ AppleDouble members, which read as crds/ manifests.
export COPYFILE_DISABLE=1

pack() { # $1 = archive, $2 = chart source dir; packs it under its own name, as helm package does
  mkdir -p "$(dirname "$1")"
  (cd "$(dirname "$2")" && tar -czf "$1" "$(basename "$2")")
}

pack_abs() { # like pack, but every member name starts with $3, / by default
  local pre="${3:-/}"
  mkdir -p "$(dirname "$1")"
  if tar --version 2>/dev/null | grep -q bsdtar; then
    (cd "$(dirname "$2")" && tar -czPf "$1" -s "|^|${pre}|" "$(basename "$2")")
  else
    (cd "$(dirname "$2")" && tar -czPf "$1" --transform "s|^|${pre}|" "$(basename "$2")")
  fi
}

expect_warn() { # $1 = stderr, $2 = fixed text, $3 = name
  if grep -Fq -- "$2" <<<"$1"; then
    ok "$3"
  else
    fail "$3 — stderr lacks [$2], got:"
    printf '%s\n' "$1" | sed 's/^/      /'
  fi
}

SRC="$TMP/src"
PNEW="$TMP/pnew"
POLD="$TMP/pold"
mkdir -p "$PNEW/templates" "$POLD/templates"

crd_doc b1.example.io | put "$SRC/old/sub/crds/bumped.yaml"
crd_doc b1.example.io "x: y" | put "$SRC/new/sub/crds/bumped.yaml"
crd_doc b2.example.io | put "$SRC/old/sub/crds/same.yaml"
crd_doc b2.example.io | put "$SRC/new/sub/crds/same.yaml"
crd_doc b3.example.io | put "$SRC/old/sub/templates/gone.yaml"
crd_doc b4.example.io '"helm.sh/resource-policy": keep' | put "$SRC/old/sub/templates/kept.yaml"
crd_doc b5.example.io | put "$SRC/new/sub/crds/only.yaml"
crd_doc b6.example.io 'helm.sh/hook: pre-upgrade' | put "$SRC/new/sub/templates/hook.yaml"
printf '{"kind": "CustomResourceDefinition", "spec": {"group": "b7.example.io"}}\n' \
  | put "$SRC/new/sub/templates/crd.json"
printf 'kind: Deployment\nmetadata:\n  name: d\n' | put "$SRC/new/sub/templates/deploy.yaml"
printf '{{- define "s.crd" -}}\nkind: CustomResourceDefinition\n{{- end -}}\n' \
  | put "$SRC/new/sub/templates/_crd.yaml"
crd_doc n1.example.io | put "$SRC/inner/inner/crds/n.yaml"
pack "$SRC/new/sub/charts/inner-1.0.0.tgz" "$SRC/inner/inner"
pack "$POLD/charts/sub-1.0.0.tgz" "$SRC/old/sub"
pack "$PNEW/charts/sub-1.1.0.tgz" "$SRC/new/sub"

crd_doc c1.example.io | put "$POLD/charts/dep/crds/a.yaml"
crd_doc c1.example.io | put "$SRC/dep/dep/crds/a.yaml"
pack "$PNEW/charts/dep-2.0.0.tgz" "$SRC/dep/dep"

crd_doc u1.example.io | put "$SRC/bad/bad/crds/x.yaml"
ln -s x.yaml "$SRC/bad/bad/crds/link.yaml"
pack "$PNEW/charts/bad-1.0.0.tgz" "$SRC/bad/bad"
crd_doc u2.example.io | put "$SRC/glob/glob/crds/[x].yaml"
crd_doc u3.example.io | put "$SRC/glob/glob/crds/x.yaml"
pack "$PNEW/charts/glob-1.0.0.tgz" "$SRC/glob/glob"
echo "not a gzip stream" | put "$PNEW/charts/junk-1.0.0.tgz"
crd_doc j1.example.io | put "$POLD/charts/junk/crds/j.yaml"
echo "not a gzip stream" | put "$PNEW/charts/vjunk-v2.0.0.tgz"
crd_doc j2.example.io | put "$POLD/charts/vjunk/crds/j.yaml"
echo "not a gzip stream" | put "$SRC/gouter/gouter/charts/ginner-1.0.0.tgz"
pack "$PNEW/charts/gouter-1.0.0.tgz" "$SRC/gouter/gouter"
crd_doc j3.example.io | put "$POLD/charts/gouter/charts/ginner/crds/g.yaml"
echo "not a gzip stream" | put "$PNEW/charts/.tgz"
echo "not a gzip stream" | put "$PNEW/charts/app-2-v1.2.3.tgz"
crd_doc j4.example.io | put "$POLD/charts/app-2/crds/j.yaml"

crd_doc d1.example.io | put "$SRC/dup1/dup/crds/d.yaml"
crd_doc d1.example.io "x: y" | put "$SRC/dup2/dup/crds/d.yaml"
pack "$PNEW/charts/dup-1.0.0.tgz" "$SRC/dup1/dup"
pack "$PNEW/charts/dup-2.0.0.tgz" "$SRC/dup2/dup"

crd_doc i1.example.io | put "$SRC/disk/inner/crds/i.yaml"
pack "$PNEW/charts/outer/charts/inner-1.0.0.tgz" "$SRC/disk/inner"
crd_doc x1.example.io | put "$SRC/stray/x/templates/crd.yaml"
pack "$PNEW/templates/charts/x-1.0.0.tgz" "$SRC/stray/x"
crd_doc t1.example.io | put "$PNEW/crds/tree.yaml"

crd_doc v1.example.io | put "$SRC/safe-old/safe/templates/s.yaml"
crd_doc v2.example.io | put "$SRC/safe-old/safe/crds/c.yaml"
pack "$POLD/charts/safe-1.0.0.tgz" "$SRC/safe-old/safe"
crd_doc v1.example.io | put "$SRC/safe-new/safe/templates/s.yaml"
ln -s s.yaml "$SRC/safe-new/safe/templates/link.yaml"
pack "$PNEW/charts/safe-1.1.0.tgz" "$SRC/safe-new/safe"
crd_doc w1.example.io | put "$POLD/charts/both/crds/gone.yaml"
crd_doc w2.example.io | put "$PNEW/charts/both/crds/kept.yaml"
crd_doc w2.example.io | put "$POLD/charts/both/crds/kept.yaml"
crd_doc w3.example.io | put "$POLD/charts/both/templates/flip.yaml"
printf 'kind: ConfigMap\nmetadata:\n  name: flip\n' | put "$PNEW/charts/both/templates/flip.yaml"
crd_doc w1.example.io | put "$SRC/both/both/crds/gone.yaml"
ln -s gone.yaml "$SRC/both/both/crds/link.yaml"
pack "$PNEW/charts/both-1.0.0.tgz" "$SRC/both/both"
crd_doc g1.example.io | put "$SRC/okglob/okglob/crds/g.yaml"
echo "dashboard" | put "$SRC/okglob/okglob/files/board[1].txt"
pack "$PNEW/charts/okglob-1.0.0.tgz" "$SRC/okglob/okglob"
crd_doc y1.example.io | put "$SRC/nest-old/nest/charts/inner/crds/n.yaml"
pack "$POLD/charts/nest-1.0.0.tgz" "$SRC/nest-old/nest"
crd_doc y1.example.io | put "$SRC/nest-inner/inner/crds/n.yaml"
pack "$SRC/nest-new/nest/charts/inner-1.0.0.tgz" "$SRC/nest-inner/inner"
pack "$PNEW/charts/nest-1.1.0.tgz" "$SRC/nest-new/nest"
crd_doc z1.example.io | put "$POLD/charts/dot/crds/d.yaml"
crd_doc z1.example.io | put "$SRC/dot/dot/crds/d.yaml"
crd_doc z2.example.io | put "$SRC/dot/dot/crds/new.yaml"
(cd "$SRC/dot" && tar -czf "$PNEW/charts/dot-1.0.0.tgz" dot/./crds/d.yaml ./dot/crds/./new.yaml)
crd_doc q1.example.io | put "$POLD/charts/twice/crds/t.yaml"
crd_doc q1.example.io | put "$SRC/twice/twice/crds/t.yaml"
# GNU tar stores a file named twice in one run as a hard link member, so the copy is appended.
(cd "$SRC/twice" && tar -cf "$TMP/twice.tar" twice/crds/t.yaml \
  && tar -rf "$TMP/twice.tar" ./twice/crds/t.yaml)
gzip -c "$TMP/twice.tar" >"$PNEW/charts/twice-1.0.0.tgz"
case "$(tar -tzvf "$PNEW/charts/twice-1.0.0.tgz" | cut -c1 | tr -d '\n')" in
  --) ;;
  *) fail "fixture: twice-1.0.0.tgz is not two regular file entries" ;;
esac
crd_doc q2.example.io | put "$POLD/charts/absx/crds/a.yaml"
crd_doc q2.example.io "x: y" | put "$SRC/absx/absx/crds/a.yaml"
pack_abs "$PNEW/charts/absx-1.0.0.tgz" "$SRC/absx/absx"
case "$(tar -tzf "$PNEW/charts/absx-1.0.0.tgz" | sed -n 1p)" in
  /*) ;;
  *) fail "fixture: tar wrote no absolute member name into absx-1.0.0.tgz" ;;
esac
crd_doc q3.example.io | put "$POLD/charts/upx/crds/u.yaml"
crd_doc q3.example.io "x: y" | put "$SRC/upx/upx/crds/u.yaml"
pack_abs "$PNEW/charts/upx-1.0.0.tgz" "$SRC/upx/upx" ../
case "$(tar -tzf "$PNEW/charts/upx-1.0.0.tgz" | sed 's|/.*||' | sort -u | tr -d '\n')" in
  ..) ;;
  *) fail "fixture: upx-1.0.0.tgz has a member outside ../" ;;
esac
printf 'kind: ConfigMap\nmetadata:\n  name: s\n' | put "$PNEW/charts/shade/templates/s.yaml"
crd_doc s1.example.io | put "$SRC/shade/shade/templates/s.yaml"
pack "$PNEW/charts/shade-1.0.0.tgz" "$SRC/shade/shade"

rc=0
OUT=$(bash "$CRD" "$PNEW" "$POLD" 2>"$TMP/pkg.err") || rc=$?
ERR=$(cat "$TMP/pkg.err")
if [ "$rc" -eq 0 ]; then ok "exits 0 with packaged subcharts"; else fail "exit $rc with packaged subcharts"; fi

expect_row "$OUT" charts/sub/crds/only.yaml added crds-dir no b5.example.io "" \
  "a CRD only inside charts/sub-1.1.0.tgz is reported at its as-if-unpacked path"
expect_row "$OUT" charts/sub/crds/bumped.yaml changed crds-dir no b1.example.io "" \
  "a CRD changed across a subchart archive bump is one changed row, not removed plus added"
expect_no_row "$OUT" charts/sub/crds/same.yaml "a CRD identical across a subchart archive bump produces no row"
expect_row "$OUT" charts/sub/templates/gone.yaml removed template yes b3.example.io false \
  "a template CRD dropped from an archive reports keep_policy false"
expect_row "$OUT" charts/sub/templates/kept.yaml removed template yes b4.example.io true \
  "resource-policy keep is read from inside an archive"
expect_row "$OUT" charts/sub/templates/hook.yaml added hook yes b6.example.io "" \
  "helm.sh/hook is read from inside an archive"
expect_row "$OUT" charts/sub/templates/crd.json added template yes "" "" \
  "a JSON CRD inside an archive is found by its kind key"
expect_no_row "$OUT" charts/sub/templates/deploy.yaml "a non-CRD template inside an archive produces no row"
expect_no_row "$OUT" charts/sub/templates/_crd.yaml "a _-prefixed partial inside an archive produces no row"
expect_no_row "$OUT" charts/dep/crds/a.yaml \
  "a CRD identical in an unpacked subchart and in its archive produces no row"
expect_row "$OUT" charts/outer/charts/inner/crds/i.yaml added crds-dir no i1.example.io "" \
  "an archive inside an unpacked subchart's charts/ is read too"
expect_no_row "$OUT" templates/charts/x/templates/crd.yaml "an archive outside a charts/ dir is not a subchart"
expect_row "$OUT" crds/tree.yaml added crds-dir no t1.example.io "" \
  "the unpacked tree is still compared next to unsafe archives"
expect_no_row "$OUT" charts/bad/crds/x.yaml "an archive with a link entry is not read"
expect_warn "$ERR" "charts/bad-1.0.0.tgz" "an archive with a link entry is named in a warning"
expect_no_row "$OUT" charts/glob/crds/x.yaml "an archive with a member name tar reads as a pattern is not read"
expect_warn "$ERR" "charts/glob-1.0.0.tgz" "an archive with a pattern member name is named in a warning"
expect_warn "$ERR" "charts/junk-1.0.0.tgz" "an unreadable archive is named in a warning"
expect_no_row "$OUT" charts/junk/crds/j.yaml \
  "an archive tar cannot list hides the other tree's rows under the path its name implies"
expect_warn "$ERR" "CRDs under charts/junk/, the path its name implies, are not compared on either side" \
  "an archive tar cannot list names the subchart path no longer compared"
expect_no_row "$OUT" charts/vjunk/crds/j.yaml \
  "an unlistable archive with a v-prefixed version hides the rows under its chart name"
expect_no_row "$OUT" charts/gouter/charts/ginner/crds/g.yaml \
  "an unlistable archive inside an archive hides the other tree's rows under its name"
expect_warn "$ERR" "the CRD comparison under charts/ is incomplete" \
  "an unlistable archive whose name implies no path says the comparison is incomplete"
expect_no_row "$OUT" charts/app-2/crds/j.yaml \
  "an unlistable app-2-v1.2.3.tgz hides the rows under charts/app-2/, not charts/app/"
expect_warn "$ERR" "CRDs under charts/app-2/, the path its name implies" \
  "an unlistable app-2-v1.2.3.tgz names charts/app-2/"
expect_warn "$ERR" "sub/charts/inner-1.0.0.tgz" "an archive inside an archive is named in a warning"
expect_warn "$ERR" "charts/dup/crds/d.yaml" "a CRD two archives both carry is named in a warning"
expect_no_row "$OUT" charts/safe/templates/s.yaml \
  "a template CRD in a safe deployed archive is no removal when the extracted archive is refused"
expect_no_row "$OUT" charts/safe/crds/c.yaml \
  "a crds/ CRD in a safe deployed archive is no removal when the extracted archive is refused"
expect_warn "$ERR" "extracted charts/safe-1.1.0.tgz" "a refused archive's warning names its tree"
expect_warn "$ERR" "CRDs under charts/safe/ are not compared on either side" \
  "a refused archive's warning names the subchart path no longer compared"
expect_no_row "$OUT" charts/both/crds/gone.yaml \
  "a CRD only a refused archive could hold is no removal, though an unpacked dir sits beside it"
expect_row "$OUT" charts/both/templates/flip.yaml removed template yes w3.example.io false \
  "a refused archive beside its unpacked subchart dir does not hide the dir's removals"
expect_warn "$ERR" "except paths an unpacked copy in the same tree holds" \
  "a refused archive's warning says its unpacked dir is still compared"
expect_row "$OUT" charts/okglob/crds/g.yaml added crds-dir no g1.example.io "" \
  "a pattern character in a name never read does not refuse the archive"
expect_no_row "$OUT" charts/nest/charts/inner/crds/n.yaml \
  "a CRD unpacked in one archive is no removal when the other packs it in a nested archive"
expect_no_row "$OUT" charts/dot/crds/d.yaml \
  "an archive member with an internal ./ pairs with the same unpacked CRD"
expect_row "$OUT" charts/dot/crds/new.yaml added crds-dir no z2.example.io "" \
  "an archive member with an internal ./ is classified at its normalized path"
expect_no_row "$OUT" charts/twice/crds/t.yaml "an archive holding one manifest path twice is not read"
expect_warn "$ERR" "charts/twice-1.0.0.tgz has a manifest path that occurs twice" \
  "an archive holding one manifest path twice is named in a warning"
expect_no_row "$OUT" charts/absx/crds/a.yaml \
  "a refused archive with absolute members hides the other tree's rows for its subchart"
expect_warn "$ERR" "CRDs under charts/absx/ are not compared on either side" \
  "a refused archive with absolute members names its subchart path"
expect_no_row "$OUT" charts/upx/crds/u.yaml \
  "a refused archive with only ../ members hides the rows under the path its name implies"
expect_warn "$ERR" "CRDs under charts/upx/ are not compared on either side" \
  "a refused archive with only ../ members names the path its name implies"
expect_no_row "$OUT" charts/shade/templates/s.yaml \
  "an archive CRD is not read where an unpacked non-CRD file holds the same path"
expect_warn "$ERR" "extracted charts/shade/templates/s.yaml also comes from charts/shade-1.0.0.tgz" \
  "an archive CRD an unpacked non-CRD file hides is named in a warning"

echo "--- unreadable sources ---"
UNR="$TMP/unr"
crd_doc r1.example.io | put "$UNR/new/crds/a.yaml"
crd_doc r1.example.io "x: y" | put "$UNR/old/crds/a.yaml"
crd_doc r2.example.io | put "$UNR/new/crds/b.yaml"
crd_doc r2.example.io | put "$UNR/old/crds/b.yaml"
crd_doc r3.example.io | put "$UNR/new/templates/t.yaml"
crd_doc r3.example.io | put "$UNR/old/templates/t.yaml"
crd_doc r4.example.io | put "$UNR/new/crds/c.yaml"
crd_doc r5.example.io | put "$UNR/old/crds/d.yaml"
crd_doc r6.example.io | put "$UNR/new/charts/hid/crds/h.yaml"
crd_doc r6.example.io | put "$UNR/old/charts/hid/crds/h.yaml"
crd_doc r7.example.io | put "$UNR/shut-new/crds/s.yaml"
crd_doc r7.example.io | put "$UNR/shut-old/crds/s.yaml"
chmod 000 "$UNR/new/crds/a.yaml" "$UNR/old/crds/a.yaml" "$UNR/new/crds/b.yaml" \
  "$UNR/new/templates/t.yaml" "$UNR/new/crds/c.yaml" "$UNR/old/crds/d.yaml"
chmod 000 "$UNR/new/charts/hid" "$UNR/shut-old"
if cat "$UNR/new/crds/a.yaml" >/dev/null 2>&1; then
  echo "  skip: this user reads mode 000 files, so no source can be made unreadable"
else
  OUT=$(bash "$CRD" "$UNR/new" "$UNR/old" 2>"$TMP/unr.err") || true
  ERR=$(cat "$TMP/unr.err")
  expect_warn "$ERR" "crds/a.yaml cannot be read in one tree or both" \
    "a CRD neither tree can read is named in a warning, not dropped as unchanged"
  expect_no_row "$OUT" crds/b.yaml "a CRD one tree cannot read is not reported as changed"
  expect_warn "$ERR" "crds/b.yaml cannot be read in one tree or both" \
    "a CRD one tree cannot read is named in a warning"
  expect_no_row "$OUT" templates/t.yaml "a template one tree cannot read is no addition or removal"
  expect_warn "$ERR" "templates/t.yaml cannot be read in one tree or both" \
    "a template one tree cannot read is named in a warning"
  expect_no_row "$OUT" crds/c.yaml "a CRD only the extracted tree holds, unreadable, is no addition"
  expect_warn "$ERR" "crds/c.yaml cannot be read in the extracted tree" \
    "a CRD only the extracted tree holds, unreadable, is named in a warning"
  expect_no_row "$OUT" crds/d.yaml "a CRD only the deployed tree holds, unreadable, is no removal"
  expect_warn "$ERR" "crds/d.yaml cannot be read in the deployed tree" \
    "a CRD only the deployed tree holds, unreadable, is named in a warning"
  expect_no_row "$OUT" charts/hid/crds/h.yaml "a CRD under a dir one tree cannot list is no removal"
  expect_warn "$ERR" "CRDs under charts/hid/ are not compared on either side" \
    "a dir one tree cannot list is named in a warning"
  OUT=$(bash "$CRD" "$UNR/shut-new" "$UNR/shut-old" 2>"$TMP/shut.err") || true
  expect_no_row "$OUT" crds/s.yaml "a deployed chart dir this user cannot list reports no addition"
  expect_warn "$(cat "$TMP/shut.err")" "cannot list chart dir '$UNR/shut-old': no CRD is compared" \
    "a deployed chart dir this user cannot list is named in a warning"
fi
chmod u+rwx "$UNR/new/charts/hid" "$UNR/shut-old"
chmod u+rw "$UNR/new/crds/a.yaml" "$UNR/old/crds/a.yaml" "$UNR/new/crds/b.yaml" \
  "$UNR/new/templates/t.yaml" "$UNR/new/crds/c.yaml" "$UNR/old/crds/d.yaml"

echo "--- symlinked charts/ ---"
LNK="$TMP/lnk"
crd_doc l1.example.io | put "$LNK/src/sub/crds/a.yaml"
crd_doc l1.example.io | put "$LNK/old/charts/sub/crds/a.yaml"
crd_doc l2.example.io | put "$LNK/src/sub/crds/b.yaml"
pack "$LNK/store/sub-1.0.0.tgz" "$LNK/src/sub"
mkdir -p "$LNK/new"
ln -s ../store "$LNK/new/charts"
OUT=$(bash "$CRD" "$LNK/new" "$LNK/old" 2>/dev/null) || true
expect_no_row "$OUT" charts/sub/crds/a.yaml \
  "an archive under a symlinked charts/ is read, so its unchanged CRD is no removal"
expect_row "$OUT" charts/sub/crds/b.yaml added crds-dir no l2.example.io "" \
  "a CRD only an archive under a symlinked charts/ holds is an addition"

echo "--- no files written ---"
STUB="$TMP/stub"
MARK="$TMP/mark"
mkdir -p "$STUB" "$TMP/cwd" "$TMP/tmpdir"
printf '#!/bin/sh\necho "mktemp $*" >> "%s"\nexit 1\n' "$TMP/mktemp.log" > "$STUB/mktemp"
chmod +x "$STUB/mktemp"
find "$PNEW" "$POLD" "$TMP/cwd" "$TMP/tmpdir" -exec touch -h -t 202001010000 {} +
touch -t 202001010001 "$MARK"
rc=0
OUT=$(cd "$TMP/cwd" && PATH="$STUB:$PATH" TMPDIR="$TMP/tmpdir" bash "$CRD" "$PNEW" "$POLD" 2>/dev/null) || rc=$?
if [ "$rc" -eq 0 ] && grep -q 'charts/sub/crds/only.yaml' <<<"$OUT"; then
  ok "reads archives with mktemp failing"
else
  fail "exit $rc or no archive row with mktemp failing"
fi
if [ -e "$TMP/mktemp.log" ]; then fail "called $(cat "$TMP/mktemp.log")"; else ok "never calls mktemp"; fi
CHANGED=$(find "$PNEW" "$POLD" "$TMP/cwd" "$TMP/tmpdir" -newer "$MARK")
if [ -z "$CHANGED" ]; then
  ok "creates, changes or deletes nothing in either tree, the working dir or TMPDIR"
else
  fail "touched: $CHANGED"
fi
# bash 3.2 backs a here-string or heredoc with a temp file that no snapshot sees.
HITS=$(grep -nE '<{2}|mktemp' "$CRD" || true)
HITS="${HITS}$(grep -nE 'tar -x' "$CRD" | grep -vE 'tar -x[a-zA-Z]*O' || true)"
if [ -z "$HITS" ]; then
  ok "uses no here-doc, here-string, mktemp or unpacking tar"
else
  fail "writes scratch files: $HITS"
fi

echo ""
if [ "$FAILURES" -eq 0 ]; then
  echo "RESULT: PASS"
  exit 0
fi
echo "RESULT: FAIL ($FAILURES)"
exit 1
