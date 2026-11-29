#!/usr/bin/env bash
# redact-shims-test.sh — the pre-approved shims mask credentials in what they print.
# Offline, with a fake helm; writes only under mktemp -d. Portability: /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="${HERE}/../bin"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/fakebin" "$TMP/upgrade/helmup/c/templates"
C="$TMP/upgrade/helmup/c"
printf 'apiVersion: v2\nname: c\nversion: 1.0.0\n' > "$C/Chart.yaml"
printf 'replicas: 1\n' > "$C/values.yaml"
cd "$TMP" || exit 1
fail=0; n=0
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }
fake_helm() { printf '#!/usr/bin/env bash\n%s\n' "$1" > "$TMP/fakebin/helm"; chmod +x "$TMP/fakebin/helm"; }

# helmup-render-apis prints only well-formed apiVersions, whatever the chart routes into them.
fake_helm "printf 'apiVersion: networking.k8s.io/v1\nkind: Ingress\n---\napiVersion: v1\nkind: Leak33\n---\napiVersion: x.io/v1betaLeak34\nkind: Thing\n---\napiVersion: v1\nkind: Secret\nstringData:\n  password: Leak35\n'"
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C")
n=$((n + 1)); [ "$out" = "$(printf '<unrecognised-apiVersion>\nnetworking.k8s.io/v1\nv1')" ] || bad "render-apis printed: $out"
n=$((n + 1)); if printf '%s' "$out" | grep -q Leak; then bad "render-apis leaked chart text"; fi
# An indented root mapping counts; an apiVersion nested inside a document does not.
fake_helm "printf -- '---\n# Source: c/templates/a.yaml\n  apiVersion: apps/v1\n  kind: Deployment\n  spec:\n    scaleTargetRef:\n      apiVersion: nested.io/v9\n'"
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C")
n=$((n + 1)); [ "$out" = 'apps/v1' ] || bad "render-apis root indent: $out"
# A quoted root key counts too.
fake_helm "printf -- '\"apiVersion\": \"batch/v1\"\nkind: Job\n---\n\047apiVersion\047 : policy/v1\nkind: PodDisruptionBudget\n'"
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C")
n=$((n + 1)); [ "$out" = "$(printf 'batch/v1\npolicy/v1')" ] || bad "render-apis quoted key: $out"
# A document with no readable root apiVersion (JSON) prints the placeholder, not nothing.
fake_helm "printf -- '{\"apiVersion\": \"v1\", \"kind\": \"ConfigMap\"}\n---\napiVersion: v1\nkind: Secret\n'"
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C")
n=$((n + 1)); [ "$out" = "$(printf '<unrecognised-apiVersion>\nv1')" ] || bad "render-apis JSON document: $out"

# helm's stderr reaches the output only through the redactor, and helm's exit code is kept.
fake_helm "echo 'Error: execution error at (c/templates/t.yaml:1:3): db password: Leak36 is too short' >&2; exit 1"
err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C" 2>&1); rc=$?
n=$((n + 1)); [ "$rc" -eq 1 ] || bad "render-apis exit $rc, want helm's 1"
n=$((n + 1)); if printf '%s' "$err" | grep -q Leak36; then bad "render-apis leaked a value from helm's error"; fi
n=$((n + 1)); printf '%s' "$err" | grep -q 'c/templates/t.yaml:1:3' || bad "render-apis lost the error location: $err"

# A bare values secret in helm's error is masked however the values file is passed.
printf 'token: Bare52Value\n' > "$TMP/sv.yaml"; printf 'other: x\n' > "$TMP/o.yaml"
printf 'token: Bare53Chart\n' > "$C/values.yaml"
fake_helm "echo 'Error: execution error at (c/templates/t.yaml:1:3): Bare52Value Bare53Chart' >&2; exit 1"
for args in "-f $TMP/sv.yaml" "-f=$TMP/sv.yaml" "--values $TMP/sv.yaml" "--values=$TMP/sv.yaml" "-f $TMP/o.yaml,$TMP/sv.yaml" "-n prod -f $TMP/sv.yaml"; do
  n=$((n + 1))
  # shellcheck disable=SC2086
  case "$args" in -n*) set -- $args r "$C" ;; *) set -- r "$C" $args ;; esac
  err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" "$@" 2>&1)
  if printf '%s' "$err" | grep -qE 'Bare52Value|Bare53Chart'; then bad "render-apis $args leaked a bare secret: $err"; fi
done
printf 'replicas: 1\n' > "$C/values.yaml"
# A failing stage after helm (here sort) fails the helper instead of printing an empty answer.
fake_helm "printf 'apiVersion: v1\nkind: ConfigMap\n'"
printf '#!/usr/bin/env bash\nexit 3\n' > "$TMP/fakebin/sort"; chmod +x "$TMP/fakebin/sort"
PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C" >/dev/null 2>&1; rc=$?
rm -f "$TMP/fakebin/sort"
n=$((n + 1)); [ "$rc" -ne 0 ] || bad "render-apis exit 0 although sort failed"
# A credential over several lines of a values file is masked in helm's error too.
printf 'auth:\n  password: "Shim101First\n    Shim101Second"\n' > "$TMP/ml.yaml"
fake_helm "echo 'Error: execution error at (c/templates/t.yaml:1:3): Shim101First Shim101Second' >&2; exit 1"
err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C" -f "$TMP/ml.yaml" 2>&1)
n=$((n + 1)); if printf '%s' "$err" | grep -q Shim101; then bad "render-apis leaked a multi-line secret: $err"; fi

# Pre-approved, so flags that write files, run a program or feed unseeded values are refused.
for flag in --output-dir --output-dir=x --post-renderer --post-renderer=/bin/sh --post-renderer-args \
            --dependency-update --set-file --set=a=b --set-string --set-json --set-literal --kube-context; do
  n=$((n + 1))
  if (bash "$BIN/helmup-render-apis" r "$C" "$flag" 2>&1) | grep -q 'is not available here'; then :; else bad "render-apis accepted $flag"; fi
done
n=$((n + 1)); if (bash "$BIN/helmup-render-apis" r "$C" extra 2>&1) | grep -q 'is not available here'; then :; else bad "render-apis accepted a third positional"; fi
# A -f source the redactor cannot read is refused, and not echoed back.
for src in https://u:pw114@example.invalid/v.yaml - "$TMP/missing.yaml" "$TMP/sv.yaml,https://u:pw114@example.invalid/v.yaml"; do
  n=$((n + 1))
  err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C" -f "$src" 2>&1)
  case "$err" in *pw114*|*missing.yaml*) bad "render-apis echoed a -f source: $err" ;; *'is not available here'*) ;; *) bad "render-apis accepted -f $src: $err" ;; esac
done
n=$((n + 1)); bash "$BIN/helmup-render-apis" --help >/dev/null 2>&1 || bad "render-apis --help did not exit 0"

# helmup-image-diff: helm's render error goes through the redactor, seeded with both charts' values.
printf 'token: Bare54Value\n' > "$C/values.yaml"
fake_helm "echo 'Error: execution error at (c/templates/t.yaml:1:3): Bare54Value' >&2; exit 1"
err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-image-diff" --old-chart "$C" --new-chart "$C" 2>&1)
n=$((n + 1)); if printf '%s' "$err" | grep -q Bare54Value; then bad "image-diff leaked a bare secret from helm's error"; fi
n=$((n + 1)); printf '%s' "$err" | grep -q 'helm template FAILED' || bad "image-diff output lost its failure note: $err"
printf 'replicas: 1\n' > "$C/values.yaml"

# helmup-validate: a lint error quoting a values secret is masked, and validate's exit code is kept.
printf 'auth:\n  password: Bare55Value\n' > "$C/values-prod.yaml"
fake_helm 'case "$1" in lint) echo "[ERROR] templates/: password Bare55Value rejected"; exit 1 ;; *) exit 0 ;; esac'
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-validate" --chart-dir "$C" --values-file "$C/values-prod.yaml" --env prod 2>&1); rc=$?
n=$((n + 1)); [ "$rc" -eq 3 ] || bad "validate exit $rc, want 3 (lint failed): $out"
n=$((n + 1)); if printf '%s' "$out" | grep -q Bare55Value; then bad "validate leaked a values secret from helm lint"; fi

# Subchart defaults seed the redactor in every rendering shim: vendored, packaged, nested packaged.
mkdir -p "$C/charts/sub" "$TMP/pk/pkg/charts" "$TMP/pk/deep"
printf 'token: Sub148Value\n' > "$C/charts/sub/values.yaml"
printf 'auth:\n  password: Pkg149Value\n' > "$TMP/pk/pkg/values.yaml"
printf 'secret: Deep150Value\n' > "$TMP/pk/deep/values.yaml"
tar -czf "$TMP/pk/pkg/charts/deep-0.1.0.tgz" -C "$TMP/pk" deep
tar -czf "$C/charts/pkg-0.1.0.tgz" -C "$TMP/pk" pkg
fake_helm 'echo "Error: execution error at (c/charts/sub/templates/t.yaml:1:3): Sub148Value Pkg149Value Deep150Value" >&2; exit 1'
err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C" 2>&1)
n=$((n + 1)); if printf '%s' "$err" | grep -qE 'Sub148|Pkg149|Deep150'; then bad "render-apis leaked a subchart default: $err"; fi
err=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-image-diff" --old-chart "$C" --new-chart "$C" 2>&1)
n=$((n + 1)); if printf '%s' "$err" | grep -qE 'Sub148|Pkg149|Deep150'; then bad "image-diff leaked a subchart default: $err"; fi
fake_helm 'case "$1" in lint) echo "[ERROR] templates/: Sub148Value Pkg149Value Deep150Value"; exit 1 ;; *) exit 0 ;; esac'
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-validate" --chart-dir "$C" --values-file "$C/values-prod.yaml" --env prod 2>&1)
n=$((n + 1)); if printf '%s' "$out" | grep -qE 'Sub148|Pkg149|Deep150'; then bad "validate leaked a subchart default: $out"; fi
rm -rf "$C/charts"

# helmup-values-diff: --paths always redacts through the shim.
out=$(printf 'db:\n  password: pp38\n  client-key-data: kd39\n  host: db.local\n' | bash "$BIN/helmup-values-diff" --paths /dev/stdin)
n=$((n + 1)); if printf '%s' "$out" | grep -qE 'pp38|kd39'; then bad "values-diff --paths printed unredacted values"; fi
n=$((n + 1)); printf '%s' "$out" | grep -q 'db.local' || bad "values-diff --paths hid a plain value: $out"
# A flow sequence of credential flags is redacted through the shim; plain flags stay readable.
out=$(printf 'a: [--api-key=fs110]\nb: [--signing-key, fs111]\nc: [--verbose, --port=80]\n' | bash "$BIN/helmup-values-diff" --paths /dev/stdin)
n=$((n + 1)); if printf '%s' "$out" | grep -qE 'fs110|fs111'; then bad "values-diff --paths printed a flow flag value: $out"; fi
n=$((n + 1)); printf '%s' "$out" | grep -q -- '--port=80' || bad "values-diff --paths hid plain flags: $out"
# --lines reads a named file, so the shim refuses it and prints nothing of the file.
printf 'lines42key: 1\n' > "$TMP/lines.yaml"
out=$(bash "$BIN/helmup-values-diff" --lines "$TMP/lines.yaml" 2>/dev/null); rc=$?
n=$((n + 1)); [ "$rc" -eq 1 ] && [ -z "$out" ] || bad "values-diff --lines ran through the shim (rc $rc): $out"
# render-apis masks a seeded secret even inside an apiVersion it prints.
printf 'token: seededgroup\n' > "$TMP/ag.yaml"
fake_helm "printf 'apiVersion: seededgroup.io/v1\nkind: Thing\n'"
out=$(PATH="$TMP/fakebin:$PATH" bash "$BIN/helmup-render-apis" r "$C" -f "$TMP/ag.yaml")
n=$((n + 1)); if printf '%s' "$out" | grep -q seededgroup; then bad "render-apis printed a seeded secret in an apiVersion: $out"; fi

# staged-diff masks a changed credential on both sides, keeps plain changes and diff's exit codes.
mkdir -p "$TMP/app" "$TMP/upgrade/helmup/stage/app"
SA="app/values.yaml"; SB="upgrade/helmup/stage/app/values.yaml"
printf 'db:\n  host: db.local\n  password: OldPw44\nreplicas: 1\n' > "$SA"
printf 'db:\n  host: db.local\n  password: NewPw45\nreplicas: 2\n' > "$SB"
out=$(bash "$BIN/helmup-staged-diff" "$SA" "$SB"); rc=$?
n=$((n + 1)); [ "$rc" -eq 1 ] || bad "staged-diff exit $rc on differing files, want 1"
n=$((n + 1)); if printf '%s' "$out" | grep -qE 'OldPw44|NewPw45'; then bad "staged-diff printed a changed password: $out"; fi
n=$((n + 1)); [ "$(printf '%s\n' "$out" | grep -c '^[-+]  password: ')" = 2 ] || bad "staged-diff hid that the password changed: $out"
n=$((n + 1)); printf '%s\n' "$out" | grep -qx '+replicas: 2' || bad "staged-diff hid a plain change: $out"
cp "$SA" "$TMP/upgrade/helmup/stage/same.yaml"; cp "$SA" "$TMP/app/same.yaml"
bash "$BIN/helmup-staged-diff" app/same.yaml upgrade/helmup/stage/same.yaml >/dev/null; rc=$?
n=$((n + 1)); [ "$rc" -eq 0 ] || bad "staged-diff exit $rc on equal files, want 0"
# Pre-approved, so it diffs only a project values file against its copy under the stage.
OUT_DIR=$(mktemp -d); printf 'key: OutsideLeak46\n' > "$OUT_DIR/values.yaml"
printf 'KeyBody47\n' > "$TMP/app/notes.txt"
cp "$TMP/app/notes.txt" "$TMP/upgrade/helmup/stage/app/notes.txt"
ln -s "$TMP/app/values.yaml" "$TMP/upgrade/helmup/stage/app/link.yaml"; cp "$SA" "$TMP/app/link.yaml"
for args in "$SA|upgrade/helmup/stage/app" "$OUT_DIR/values.yaml|$SB" "$SA|$SA" \
            "app/notes.txt|upgrade/helmup/stage/app/notes.txt" "app/same.yaml|$SB" \
            "app/link.yaml|upgrade/helmup/stage/app/link.yaml"; do
  out=$(bash "$BIN/helmup-staged-diff" "${args%%|*}" "${args#*|}" 2>&1); rc=$?
  n=$((n + 1)); [ "$rc" -eq 2 ] || bad "staged-diff exit $rc on ${args}, want 2"
  n=$((n + 1)); if printf '%s' "$out" | grep -qE 'OutsideLeak46|KeyBody47'; then bad "staged-diff printed a refused file: $out"; fi
done
rm -rf "$OUT_DIR"

if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
