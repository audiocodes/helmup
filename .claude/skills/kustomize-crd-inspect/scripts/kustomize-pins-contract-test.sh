#!/usr/bin/env bash
# kustomize-pins-contract-test.sh — offline contract test for kustomize-pins.sh (make parity-check).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PINS="${SCRIPT_DIR}/kustomize-pins.sh"

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "  FAIL: $*"
  FAILURES=$((FAILURES + 1))
}
ok() { echo "  ok: $*"; }

put() { # $1 = path; stdin = content
  mkdir -p "$(dirname "$1")"
  cat > "$1"
}

# run <args...> — sets OUT and CODE without tripping set -e.
run() {
  CODE=0
  OUT="$(bash "$PINS" "$@" 2>/dev/null)" || CODE=$?
}

expect_row() { # $1 = name; $2.. = tab-joined fields
  local name="$1" want
  shift
  want="$(printf '%s\t' "$@")"
  want="${want%?}"
  if grep -Fxq -- "$want" <<<"$OUT"; then
    ok "$name"
  else
    fail "$name — wanted row [$want], got:"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

expect_absent() { # $1 = name; $2 = fixed substring
  if grep -Fq -- "$2" <<<"$OUT"; then
    fail "$1 — unexpected [$2] in output"
  else
    ok "$1"
  fi
}

expect_code() { # $1 = name; $2 = want
  if [ "$CODE" = "$2" ]; then ok "$1"; else fail "$1 — exit $CODE, want $2"; fi
}

expect_trailer() { # $1 = name
  local rows last
  rows="$(printf '%s\n' "$OUT" | grep -c '^PIN	' || true)"
  last="$(printf '%s\n' "$OUT" | tail -n 1)"
  if [ "$last" = "PINS_COUNT=$rows" ]; then
    ok "$1 (PINS_COUNT=$rows)"
  else
    fail "$1 — last line [$last], want PINS_COUNT=$rows"
  fi
}

REPO="$TMP/repo"
OUTSIDE="$TMP/outside"

printf '%s\n' \
  'apiVersion: kustomize.config.k8s.io/v1beta1' \
  'kind: Kustomization' \
  'resources:' \
  '  - ../../base/crds' \
  '  - https://github.com/kubernetes-sigs/gateway-api/config/crd?ref=v1.1.0' \
  '  - https://github.com/prometheus-operator/prometheus-operator/releases/download/v0.75.0/stripped-down-crds.yaml' \
  '  - ./missing.yaml' \
  '  - ../../../outside' \
  '  - leak' \
  '  - github.com/example/crds/config' \
  'crds:' \
  '  - crd-local.yaml # a comment' \
  'helmCharts:' \
  '- name: cert-manager' \
  '  repo: https://charts.jetstack.io' \
  '  valuesInline:' \
  '    image:' \
  '      version: not-a-pin' \
  '  additionalValuesFiles:' \
  '  - extra.yaml' \
  '  version: v1.14.4' \
  | put "$REPO/apps/gw/kustomization.yaml"

printf '%s\n' \
  'apiVersion: apiextensions.k8s.io/v1' \
  'kind: CustomResourceDefinition' \
  'metadata:' \
  '  name: prometheuses.monitoring.coreos.com' \
  '  annotations:' \
  '    controller-gen.kubebuilder.io/version: v0.14.0' \
  '    operator.prometheus.io/version: 0.75.0' \
  'spec:' \
  '  group: monitoring.coreos.com' \
  | put "$REPO/apps/gw/crd-local.yaml"

printf '%s\n' 'resources:' '- gateway.yaml' '- ../../apps/gw' | put "$REPO/base/crds/kustomization.yaml"

printf '%s\n' \
  'apiVersion: v1' \
  'kind: ConfigMap' \
  'metadata:' \
  '  annotations:' \
  '    app.kubernetes.io/version: not-a-crd' \
  '---' \
  'apiVersion: apiextensions.k8s.io/v1' \
  'kind: CustomResourceDefinition' \
  'metadata:' \
  '    name: gateways.gateway.networking.k8s.io' \
  '    annotations:' \
  '        "gateway.networking.k8s.io/bundle-version": "v1.0.0"' \
  '        gateway.networking.k8s.io/channel: standard' \
  'spec:' \
  '    group: gateway.networking.k8s.io' \
  | put "$REPO/base/crds/gateway.yaml"

printf '%s\n' \
  'apiVersion: apiextensions.k8s.io/v1' \
  'kind: CustomResourceDefinition' \
  'metadata:' \
  '  annotations:' \
  '    app.kubernetes.io/version: never-read' \
  'spec:' \
  '  group: outside.example.com' \
  | put "$OUTSIDE/crd.yaml"
printf 'resources:\n- crd.yaml\n' | put "$OUTSIDE/kustomization.yaml"
ln -s "$OUTSIDE" "$REPO/apps/gw/leak"

echo "--- kustomize overlay: every pin kind, nested base, SKIPs ---"
run "$REPO" apps/gw --target-revision release-1.2
expect_row "target-revision pin" PIN target-revision release-1.2 Application:spec.source.targetRevision path=apps/gw
expect_row "remote ?ref= pin" PIN remote-ref v1.1.0 apps/gw/kustomization.yaml:5 \
  'https://github.com/kubernetes-sigs/gateway-api/config/crd?ref=v1.1.0'
expect_row "releases/download pin" PIN release-url v0.75.0 apps/gw/kustomization.yaml:6 \
  'https://github.com/prometheus-operator/prometheus-operator/releases/download/v0.75.0/stripped-down-crds.yaml'
expect_row "unpinned remote is still reported" PIN remote-ref unpinned apps/gw/kustomization.yaml:10 \
  'github.com/example/crds/config'
expect_row "helmCharts version at its own line" PIN helm-chart v1.14.4 apps/gw/kustomization.yaml:21 \
  'name=cert-manager repo=https://charts.jetstack.io'
expect_absent "a nested version: is not a chart pin" "not-a-pin"
expect_row "local crds: file bundle annotation" PIN bundle-annotation 0.75.0 apps/gw/crd-local.yaml:7 \
  'group=monitoring.coreos.com key=operator.prometheus.io/version'
expect_absent "controller-gen version is not in the allowlist" "controller-gen"
expect_row "nested local base is followed (quoted key)" PIN bundle-annotation v1.0.0 base/crds/gateway.yaml:12 \
  'group=gateway.networking.k8s.io key=gateway.networking.k8s.io/bundle-version'
expect_row "nested local base, second allowlisted key" PIN bundle-annotation standard base/crds/gateway.yaml:13 \
  'group=gateway.networking.k8s.io key=gateway.networking.k8s.io/channel'
expect_absent "a non-CRD document's annotation is not a pin" "not-a-crd"
expect_row "missing local entry" SKIP apps/gw/kustomization.yaml:7 ./missing.yaml missing
expect_row "../ escaping the root" SKIP apps/gw/kustomization.yaml:8 ../../../outside escapes-root
expect_row "symlink escaping the root" SKIP apps/gw/kustomization.yaml:9 leak escapes-root
expect_absent "nothing outside the root is read" "never-read"
expect_trailer "trailer equals the PIN rows"
expect_code "a SKIP makes the run partial" 3

echo "--- directory source, JSON, SHA revision ---"
DIR="$TMP/dirsrc"
printf '%s\n' \
  '{' \
  '  "apiVersion": "apiextensions.k8s.io/v1",' \
  '  "kind": "CustomResourceDefinition",' \
  '  "metadata": {"annotations": {"helm.sh/chart": "widgets-2.0.1"}},' \
  '  "spec": {"group": "widgets.example.com"}' \
  '}' \
  | put "$DIR/manifests/crd.json"
printf 'kind: Deployment\nmetadata:\n  labels:\n    app.kubernetes.io/version: "9"\n' | put "$DIR/manifests/deploy.yml"
printf 'kind: CustomResourceDefinition\nspec:\n  group: nested.example.com\n' | put "$DIR/manifests/sub/deep.yaml"
run "$DIR" manifests --target-revision 0123456789abcdef0123456789abcdef01234567
expect_row "JSON CRD bundle label" PIN bundle-annotation widgets-2.0.1 manifests/crd.json:4 \
  'group=widgets.example.com key=helm.sh/chart'
expect_absent "a 40-hex SHA is not a target-revision pin" "target-revision"
expect_absent "a Deployment label is not a pin" "PIN	bundle-annotation	9"
expect_absent "directory source is not recursive" "nested.example.com"
expect_trailer "trailer equals the PIN rows"
expect_code "a clean run exits 0" 0

echo "--- symlinks: a kustomization or manifest outside the root is never read ---"
LINKS="$TMP/links"
printf 'resources:\n- https://github.com/example/leak?ref=v9.9.9\n' | put "$OUTSIDE/kz/kustomization.yaml"
mkdir -p "$LINKS/kapp"
ln -s "$OUTSIDE/kz/kustomization.yaml" "$LINKS/kapp/kustomization.yaml"
run "$LINKS" kapp
expect_row "symlinked kustomization escaping the root" SKIP kapp/kustomization.yaml:0 kustomization.yaml escapes-root
expect_absent "an outside kustomization is not parsed" "v9.9.9"
expect_code "an escaping kustomization makes the run partial" 3

printf '%s\n' \
  'apiVersion: apiextensions.k8s.io/v1' \
  'kind: CustomResourceDefinition' \
  'metadata:' \
  '  annotations:' \
  '    gateway.networking.k8s.io/bundle-version: v1.2.0' \
  'spec:' \
  '  group: gateway.networking.k8s.io' \
  | put "$LINKS/crds/gw.yaml"
mkdir -p "$LINKS/dirin"
ln -s ../crds/gw.yaml "$LINKS/dirin/gw.yaml"
run "$LINKS" dirin
expect_row "in-root symlinked manifest is scanned" PIN bundle-annotation v1.2.0 dirin/gw.yaml:5 \
  'group=gateway.networking.k8s.io key=gateway.networking.k8s.io/bundle-version'
expect_code "an in-root symlink is a clean run" 0

mkdir -p "$LINKS/dirout"
ln -s "$OUTSIDE/crd.yaml" "$LINKS/dirout/leak.yaml"
ln -s ./nowhere.yaml "$LINKS/dirout/broken.yaml"
run "$LINKS" dirout
expect_row "symlinked manifest escaping the root" SKIP dirout/leak.yaml:0 leak.yaml escapes-root
expect_row "dangling symlinked manifest" SKIP dirout/broken.yaml:0 broken.yaml missing
expect_absent "an outside manifest is not read" "never-read"
expect_code "an escaping manifest makes the run partial" 3

mkdir -p "$LINKS/l" "$LINKS/chain"
ln -s ../l/h1 "$LINKS/chain/kustomization.yaml"
i=1
while [ "$i" -le 16 ]; do
  ln -s "h$((i + 1))" "$LINKS/l/h$i"
  i=$((i + 1))
done
ln -s "$OUTSIDE/kz/kustomization.yaml" "$LINKS/l/h17"
run "$LINKS" chain
expect_row "a symlink chain past the hop cap fails closed" SKIP chain/kustomization.yaml:0 kustomization.yaml escapes-root
expect_absent "a long chain to an outside kustomization is not parsed" "v9.9.9"
expect_code "an unresolved chain makes the run partial" 3

ln -s crds "$LINKS/crdlink"
run "$LINKS" crdlink
expect_row "an in-root symlinked directory is scanned" PIN bundle-annotation v1.2.0 crdlink/gw.yaml:5 \
  'group=gateway.networking.k8s.io key=gateway.networking.k8s.io/bundle-version'
expect_code "an in-root symlinked directory is a clean run" 0

mkdir -p "$OUTSIDE/plain" "$LINKS/viaout"
cp "$OUTSIDE/crd.yaml" "$OUTSIDE/plain/crd.yaml"
ln -s "$OUTSIDE/plain" "$LINKS/outdir"
printf 'resources:\n- ../outdir\n' | put "$LINKS/viaout/kustomization.yaml"
run "$LINKS" viaout
expect_row "an outside-pointing symlinked directory" SKIP viaout/kustomization.yaml:2 ../outdir escapes-root
expect_absent "an outside directory's manifests are not read" "never-read"
expect_code "an outside-pointing directory makes the run partial" 3

mkdir -p "$OUTSIDE/deep/dir" "$LINKS/dotdot"
printf 'resources:\n- https://github.com/example/leak?ref=v6.6.6\n' | put "$OUTSIDE/deep/kustomization.yaml"
ln -s "$OUTSIDE/deep/dir" "$LINKS/d"
ln -s ../d/../kustomization.yaml "$LINKS/dotdot/kustomization.yaml"
run "$LINKS" dotdot
expect_row "a .. after an outside-pointing dir symlink" SKIP dotdot/kustomization.yaml:0 kustomization.yaml escapes-root
expect_absent "a .. through an outside dir symlink is not parsed" "v6.6.6"
expect_code "a .. through an outside dir symlink makes the run partial" 3

echo "--- zero pins ---"
mkdir -p "$TMP/empty/app"
run "$TMP/empty" app --target-revision HEAD
if [ "$OUT" = "PINS_COUNT=0" ]; then ok "zero pins is stated, never silent"; else fail "zero pins — got [$OUT]"; fi
expect_code "zero pins exits 0" 0

echo "--- depth cap and cycles ---"
DEEP="$TMP/deep"
i=0
level="$DEEP"
while [ "$i" -le 12 ]; do
  printf 'resources:\n- ./n\n' | put "$level/kustomization.yaml"
  level="$level/n"
  i=$((i + 1))
done
run "$DEEP"
if grep -q '	depth$' <<<"$OUT"; then ok "depth beyond the cap is a SKIP"; else fail "depth — no depth SKIP in [$OUT]"; fi
expect_code "depth SKIP makes the run partial" 3
run "$REPO" base/crds
expect_trailer "a base<->overlay cycle terminates"

echo "--- did not run ---"
run "$TMP/no-such-root"
expect_code "missing root" 2
run "$REPO" apps/nope
expect_code "missing app path" 2
run "$REPO" ../outside
expect_code "app path escaping the root" 2
run
expect_code "no arguments" 2
run "$REPO" apps/gw --bogus
expect_code "unknown flag" 2

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "kustomize-pins contract: $FAILURES failure(s)"
  exit 1
fi
echo "kustomize-pins contract: all assertions passed"
