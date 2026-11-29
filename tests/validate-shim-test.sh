#!/usr/bin/env bash
# validate-shim-test.sh — the pre-approved helmup-validate writes its --manifest-out only under
# ./upgrade/helmup (symlinks resolved) and refuses any other destination before validate.sh runs.
# Offline; needs no helm (--help ends the allowed runs). Writes only under mktemp -d.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
V="${HERE}/../bin/helmup-validate"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/p/upgrade/helmup/sub" "$TMP/p/elsewhere"
ln -s ../../elsewhere "$TMP/p/upgrade/helmup/escape"
fail=0; n=0
expect() { # $1 allowed|refused, then the arguments
  local want="$1"; shift
  n=$((n + 1))
  if (cd "$TMP/p" && bash "$V" "$@" --help 2>&1) | grep -q 'must be under'; then got=refused; else got=allowed; fi
  [ "$got" = "$want" ] || { fail=$((fail + 1)); echo "FAIL: $* -> $got, want $want"; }
}
expect allowed --manifest-out upgrade/helmup/prod-old.manifest
expect allowed --manifest-out upgrade/helmup/sub/x.manifest
expect allowed --manifest-out=upgrade/helmup/y.manifest
expect allowed --chart-dir .
expect refused --manifest-out "$TMP/outside.manifest"
expect refused --manifest-out=/etc/x.manifest
expect refused --manifest-out upgrade/../elsewhere/x.manifest
expect refused --manifest-out upgrade/helmup/escape/x.manifest
expect refused --manifest-out missing-dir/x.manifest
# --baseline-manifest is a read whose differing lines are printed: held to the scratch area too.
expect allowed --baseline-manifest upgrade/helmup/prod-old.manifest
expect refused --baseline-manifest /etc/hosts
expect refused --baseline-manifest=../../etc/hosts
expect refused --baseline-manifest upgrade/helmup/escape/x.manifest
# The scratch root itself must be inside the project.
mkdir -p "$TMP/q/proj" "$TMP/q/outside/helmup"; ln -s ../outside "$TMP/q/proj/upgrade"
n=$((n + 1))
if (cd "$TMP/q/proj" && bash "$V" --manifest-out upgrade/helmup/x.manifest --help 2>&1) | grep -q 'must be under'; then :; else
  fail=$((fail + 1)); echo "FAIL: a symlinked scratch root was trusted"; fi
# helmup-render-apis prints only well-formed apiVersions, whatever the chart routes into them.
mkdir -p "$TMP/fakebin"
cat > "$TMP/fakebin/helm" <<'FAKE'
#!/usr/bin/env bash
printf 'apiVersion: networking.k8s.io/v1\nkind: Ingress\n---\napiVersion: v1\nkind: Leak33\n---\napiVersion: x.io/v1betaLeak34\nkind: Thing\n---\napiVersion: v1\nkind: Secret\nstringData:\n  password: Leak35\n'
FAKE
chmod +x "$TMP/fakebin/helm"
# render-apis only renders a chart under ./upgrade/helmup, so these runs use one there.
mkdir -p "$TMP/p/upgrade/helmup/rc"
out=$(cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-render-apis" r upgrade/helmup/rc)
n=$((n + 1)); [ "$out" = "$(printf '<unrecognised-apiVersion>\nnetworking.k8s.io/v1\nv1')" ] || { fail=$((fail + 1)); echo "FAIL: render-apis printed: $out"; }
n=$((n + 1)); if printf '%s' "$out" | grep -q Leak; then fail=$((fail + 1)); echo "FAIL: render-apis leaked chart text"; fi
# helm's stderr reaches the output only through the redactor, and helm's exit code is kept.
cat > "$TMP/fakebin/helm" <<'FAKE'
#!/usr/bin/env bash
echo 'Error: execution error at (c/templates/t.yaml:1:3): db password: Leak36 is too short' >&2
exit 1
FAKE
err=$(cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-render-apis" r upgrade/helmup/rc 2>&1); rc=$?
n=$((n + 1)); [ "$rc" -eq 1 ] || { fail=$((fail + 1)); echo "FAIL: render-apis exit $rc, want helm's 1"; }
n=$((n + 1)); if printf '%s' "$err" | grep -q Leak36; then fail=$((fail + 1)); echo "FAIL: render-apis leaked a value from helm's error"; fi
# helmup-values-diff, pre-approved: --paths reads only piped input, and always redacts.
VDS="${HERE}/../bin/helmup-values-diff"
n=$((n + 1)); if bash "$VDS" --paths /etc/hosts 2>&1 | grep -q 'reads only piped input'; then :; else fail=$((fail + 1)); echo "FAIL: values-diff --paths read a named file"; fi
printf 'a: b\n' > "$TMP/plain.yaml"
n=$((n + 1)); if bash "$VDS" --paths /dev/stdin < "$TMP/plain.yaml" 2>&1 | grep -q 'is not a pipe'; then :; else fail=$((fail + 1)); echo "FAIL: values-diff read a file redirected into /dev/stdin"; fi
n=$((n + 1)); if (exec 3< "$TMP/plain.yaml"; bash "$VDS" --paths /dev/fd/3 2>&1) | grep -q 'is not a pipe'; then :; else fail=$((fail + 1)); echo "FAIL: values-diff read a file opened on /dev/fd/3"; fi
n=$((n + 1)); if bash "$VDS" --paths <(cat "$TMP/plain.yaml") 2>&1 | grep -q 'is not a pipe'; then fail=$((fail + 1)); echo "FAIL: values-diff refused a process substitution"; fi
n=$((n + 1)); out=$(printf 'db:\n  password: pp38\n  client-key-data: kd39\n' | bash "$VDS" --paths /dev/stdin)
if printf '%s' "$out" | grep -qE 'pp38|kd39'; then fail=$((fail + 1)); echo "FAIL: values-diff --paths printed unredacted values"; fi
# helmup-lock-refresh runs helm dependency update only on a chart under ./upgrade/helmup/stage.
LR="${HERE}/../bin/helmup-lock-refresh"
mkdir -p "$TMP/p/chart" "$TMP/p/upgrade/helmup/stage"
n=$((n + 1)); if (cd "$TMP/p" && bash "$LR" --expect x chart 2>&1) | grep -q 'not a staged chart'; then :; else fail=$((fail + 1)); echo "FAIL: lock-refresh ran outside the stage"; fi
n=$((n + 1)); if (cd "$TMP/p" && bash "$LR" --expect x upgrade/helmup/stage 2>&1) | grep -q 'not a staged chart'; then :; else fail=$((fail + 1)); echo "FAIL: lock-refresh accepted the stage root itself"; fi
n=$((n + 1)); if (cd "$TMP/p" && bash "$LR" upgrade/helmup/stage/x 2>&1) | grep -q 'usage'; then :; else fail=$((fail + 1)); echo "FAIL: lock-refresh ran without --expect"; fi
# A sibling dependency moving with the target is exit 3; only the expected one moving is exit 0.
mkdir -p "$TMP/p/upgrade/helmup/stage/app"; printf 'apiVersion: v2\nname: app\nversion: 1.0.0\n' > "$TMP/p/upgrade/helmup/stage/app/Chart.yaml"
printf 'dependencies:\n- name: redis\n  repository: https://e.invalid\n  version: 1.0.0\n- name: pg\n  repository: https://e.invalid\n  version: 2.0.0\ndigest: x\n' > "$TMP/p/upgrade/helmup/stage/app/Chart.lock"
cat > "$TMP/fakebin/helm" <<'FAKE'
#!/usr/bin/env bash
d="${@: -1}"; printf 'dependencies:\n- name: redis\n  repository: https://e.invalid\n  version: 1.1.0\n- name: pg\n  repository: https://e.invalid\n  version: %s\ndigest: y\n' "$FAKE_PG" > "$d/Chart.lock"
FAKE
chmod +x "$TMP/fakebin/helm"
for pg in 2.0.0 2.1.0; do
  cp "$TMP/p/upgrade/helmup/stage/app/Chart.lock" "$TMP/lock.orig" 2>/dev/null
  (cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" FAKE_PG=$pg bash "$LR" --expect redis upgrade/helmup/stage/app >/dev/null 2>&1); rc=$?
  want=0; [ "$pg" = 2.1.0 ] && want=3
  n=$((n + 1)); [ "$rc" -eq "$want" ] || { fail=$((fail + 1)); echo "FAIL: lock-refresh with pg $pg exited $rc, want $want"; }
  printf 'dependencies:\n- name: redis\n  repository: https://e.invalid\n  version: 1.0.0\n- name: pg\n  repository: https://e.invalid\n  version: 2.0.0\ndigest: x\n' > "$TMP/p/upgrade/helmup/stage/app/Chart.lock"
done
# helmup-extract takes only Helm-repository extraction flags.
EX="${HERE}/../bin/helmup-extract"
for args in "--repo-path . --tag v1" "--clone-repo" "--force" "--chart-dir-in-repo x"; do
  n=$((n + 1))
  # shellcheck disable=SC2086
  if bash "$EX" $args 2>&1 | grep -q 'is not available here'; then :; else fail=$((fail + 1)); echo "FAIL: helmup-extract accepted: $args"; fi
done
# A bare values secret in helm's error is masked when the file comes in as -f=FILE, and in
# helmup-image-diff's render-failure output.
printf 'token: Bare52Value\n' > "$TMP/sv.yaml"; mkdir -p "$TMP/p/upgrade/helmup/c2"; printf 'replicas: 1\n' > "$TMP/p/upgrade/helmup/c2/values.yaml"
cat > "$TMP/fakebin/helm" <<'FAKE'
#!/usr/bin/env bash
echo 'Error: execution error at (c/templates/t.yaml:1:3): Bare52Value' >&2
exit 1
FAKE
err=$(cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-render-apis" r upgrade/helmup/c2 -f="$TMP/sv.yaml" 2>&1)
n=$((n + 1)); if printf '%s' "$err" | grep -q Bare52Value; then fail=$((fail + 1)); echo "FAIL: render-apis -f=FILE leaked a bare secret"; fi
mkdir -p "$TMP/c3/templates"; printf 'apiVersion: v2\nname: c\nversion: 1.0.0\n' > "$TMP/c3/Chart.yaml"; printf 'token: Bare52Value\n' > "$TMP/c3/values.yaml"
err=$(PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-image-diff" --old-chart "$TMP/c3" --new-chart "$TMP/c3" 2>&1)
n=$((n + 1)); if printf '%s' "$err" | grep -q Bare52Value; then fail=$((fail + 1)); echo "FAIL: image-diff leaked a bare secret from helm's error"; fi
# ensure_helm_repo re-binds only helmup's own aliases: a user's alias pointing elsewhere is a
# conflict, and `helm repo add` is never run for it.
cat > "$TMP/fakebin/helm" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  "repo list") printf 'NAME\tURL\nbitnami\thttps://charts.bitnami.com/bitnami\n_helm-upgrade-x\thttps://old.example.invalid\n' ;;
  "repo add") echo "$3" >> "$FAKE_ADDS" ;;
esac
exit 0
FAKE
adds="$TMP/adds"; : > "$adds"
(PATH="$TMP/fakebin:$PATH" FAKE_ADDS="$adds" bash -c 'source "$1"; ensure_helm_repo bitnami https://other.example.invalid' _ "${HERE}/../.claude/skills/shared/helm-repo.sh" >/dev/null 2>&1); rc=$?
n=$((n + 1)); [ "$rc" -eq 1 ] && ! grep -qx bitnami "$adds" || { fail=$((fail + 1)); echo "FAIL: a user's alias was re-bound (rc=$rc)"; }
(PATH="$TMP/fakebin:$PATH" FAKE_ADDS="$adds" bash -c 'source "$1"; ensure_helm_repo _helm-upgrade-x https://new.example.invalid' _ "${HERE}/../.claude/skills/shared/helm-repo.sh" >/dev/null 2>&1); rc=$?
n=$((n + 1)); [ "$rc" -eq 0 ] && grep -qx _helm-upgrade-x "$adds" || { fail=$((fail + 1)); echo "FAIL: helmup's own alias was not re-bound (rc=$rc)"; }
# helmup-pull-oci: oci:// only, safe name/version, destination fixed under ./upgrade/helmup.
PO="${HERE}/../bin/helmup-pull-oci"
for args in "https://e.invalid/c app 1.0.0" "oci://e.invalid/c ../x 1.0.0" "oci://e.invalid/c app 1.0.0 --untardir /tmp" "oci://e.invalid/c app"; do
  n=$((n + 1))
  # shellcheck disable=SC2086
  if (cd "$TMP/p" && bash "$PO" $args >/dev/null 2>&1); then fail=$((fail + 1)); echo "FAIL: helmup-pull-oci accepted: $args"; fi
done
cat > "$TMP/fakebin/helm" <<'FAKE'
#!/usr/bin/env bash
d=""; while [ $# -gt 0 ]; do [ "$1" = --untardir ] && d="$2"; shift; done
mkdir -p "$d/app"; echo ok > "$d/app/Chart.yaml"
FAKE
out=$(cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" bash "$PO" oci://e.invalid/charts app 1.2.3)
n=$((n + 1)); [ "$out" = "upgrade/helmup/app-1.2.3/app" ] && [ -f "$TMP/p/upgrade/helmup/app-1.2.3/app/Chart.yaml" ] || { fail=$((fail + 1)); echo "FAIL: helmup-pull-oci did not pull into the scratch area: $out"; }
n=$((n + 1)); (cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" bash "$PO" oci://e.invalid/charts app 1.2.3 >/dev/null 2>&1); [ $? -eq 4 ] || { fail=$((fail + 1)); echo "FAIL: helmup-pull-oci overwrote an existing pull"; }
# helmup-discover and helmup-version-check take only Helm-repository options: no git mode.
for args in "--repo-path ." "--clone-repo" "--tag v1" "--env-chart a=b" "v1.0.0 --repo-path ."; do
  n=$((n + 1))
  # shellcheck disable=SC2086
  if bash "${HERE}/../bin/helmup-discover" $args 2>&1 | grep -q 'is not available here'; then :; else fail=$((fail + 1)); echo "FAIL: helmup-discover accepted: $args"; fi
done
for args in "--git-url https://e.invalid/x" "--tag-prefix p-"; do
  n=$((n + 1))
  # shellcheck disable=SC2086
  if bash "${HERE}/../bin/helmup-version-check" $args 2>&1 | grep -q 'is not available here'; then :; else fail=$((fail + 1)); echo "FAIL: helmup-version-check accepted: $args"; fi
done
# helmup-pod-health asks kubectl for one release's pods with fixed columns, and nothing else.
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" > "%s"\n' "$TMP/kargs" > "$TMP/fakebin/kubectl"; chmod +x "$TMP/fakebin/kubectl"
PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-pod-health" myrel prod kind-dev >/dev/null 2>&1
n=$((n + 1)); grep -q -- '--context kind-dev get pods -n prod -l app.kubernetes.io/instance=myrel -o custom-columns=' "$TMP/kargs" || { fail=$((fail + 1)); echo "FAIL: pod-health ran: $(cat "$TMP/kargs")"; }
for args in "myrel -A" "myrel prod -o=yaml" "x;y prod"; do
  n=$((n + 1))
  # shellcheck disable=SC2086
  if PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-pod-health" $args >/dev/null 2>&1; then fail=$((fail + 1)); echo "FAIL: pod-health accepted: $args"; fi
done
# helmup-render-apis, pre-approved as well, refuses the two helm template flags that write files
# or run a program. Both refusals happen before helm is called.
R="${HERE}/../bin/helmup-render-apis"
for flag in --output-dir --output-dir=x --post-renderer --post-renderer=/bin/sh --post-renderer-args \
            --dependency-update --set-file --set=a=b --set-string --set-json --set-literal; do
  n=$((n + 1))
  if (cd "$TMP/p" && bash "$R" rel upgrade/helmup/rc "$flag" 2>&1) | grep -q 'is not available here'; then :; else fail=$((fail + 1)); echo "FAIL: render-apis accepted $flag"; fi
done
# ... and renders only a chart under ./upgrade/helmup.
mkdir -p "$TMP/p/outchart"
n=$((n + 1)); if (cd "$TMP/p" && bash "$R" rel outchart 2>&1) | grep -q 'must be under'; then :; else fail=$((fail + 1)); echo "FAIL: render-apis rendered a chart outside the scratch area"; fi
# helmup-extract writes only under ./upgrade/helmup.
for out in /tmp upgrade/../outchart --output-dir=/tmp; do
  n=$((n + 1))
  case "$out" in --*) args="--chart-name x $out" ;; *) args="--chart-name x --output-dir $out" ;; esac
  # shellcheck disable=SC2086
  if (cd "$TMP/p" && bash "$EX" $args 2>&1) | grep -q 'must be under'; then :; else fail=$((fail + 1)); echo "FAIL: helmup-extract accepted output dir $out"; fi
done
# --help reaches each allowlisted shim's script (the pack check runs it), and the no-argument
# helpers print their usage and exit 1.
for b in discover extract version-check; do
  n=$((n + 1))
  if bash "${HERE}/../bin/helmup-$b" --help 2>&1 | grep -q 'is not available here'; then fail=$((fail + 1)); echo "FAIL: helmup-$b refused --help"; fi
done
for b in lock-refresh pod-health pull-oci release-values; do
  n=$((n + 1))
  out=$(cd "$TMP/p" && PATH="$TMP/fakebin:$PATH" bash "${HERE}/../bin/helmup-$b" 2>&1); rc=$?
  { [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'usage: helmup-'"$b"; } || { fail=$((fail + 1)); echo "FAIL: helmup-$b without arguments: rc=$rc $out"; }
done
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
