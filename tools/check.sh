#!/usr/bin/env bash
# check.sh — every offline check helmup has, in one command. Run before each commit and in CI.
#   bash tools/check.sh            all checks (image-diff contract test needs helm + network)
#   bash tools/check.sh --offline  skip the one check that pulls charts from the network
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OFFLINE=false; [ "${1:-}" = "--offline" ] && OFFLINE=true
failed=0
step() { printf '\n== %s\n' "$1"; }
run() { if "$@"; then echo "   ok"; else echo "   FAILED: $*"; failed=1; fi; }

SCRIPTS=$(find hooks lib tests tools bin -type f \( -name '*.sh' -o -path 'bin/*' \) | sort)

step "bash -n (macOS /bin/bash 3.2 syntax)"
for f in $SCRIPTS; do /bin/bash -n "$f" || { echo "   syntax error: $f"; failed=1; }; done
echo "   $(printf '%s\n' "$SCRIPTS" | grep -c .) script(s) checked"

step "portability (no bash-4-only or GNU-only constructs)"
# Comment lines are skipped: they legitimately name the constructs they avoid.
bad=$(grep -nE 'declare -A|mapfile|readarray|grep -P|sort -V|\$\{[A-Za-z_]+(,,|\^\^)\}' $(printf '%s\n' $SCRIPTS | grep -v '^tools/check.sh$') 2>/dev/null \
  | awk -F: '{ line = $0; sub(/^[^:]*:[^:]*:/, "", line); if (line !~ /^[ \t]*#/) print }' \
  | grep -v '# portability-ok' || true)
if [ -n "$bad" ]; then printf '%s\n' "$bad"; failed=1; else echo "   ok"; fi

step "smoke-check (.claude/skills + .claude/hooks portability, mirror drift)"
# /bin/bash, not PATH bash: smoke-check must pass on the 3.2 a Mac ships.
run /bin/bash .claude/skills/shared/smoke-check.sh

step "smoke-check rule fixtures"
run /bin/bash .claude/skills/shared/smoke-check-test.sh

step "guard: read-only cluster allowlist"
run bash tests/guard-cluster-test.sh

step "guard: cluster commands and executor-pod program shapes"
run bash .claude/hooks/guard-cluster-commands-test.sh

step "values diff fixtures"
run bash tests/values-diff-test.sh

step "gap: versions crossed and recommended stops"
run bash tests/gap-test.sh

step "markers: strip, record, list, shim confinement"
run bash tests/markers-test.sh

step "pre-approved shims (scratch confinement, argument allowlists)"
run bash tests/validate-shim-test.sh

step "credential redaction (free text, pre-approved shims)"
run bash tests/redact-text-test.sh
run bash tests/redact-shims-test.sh

step "version-check parsing and comparison"
run bash tests/version-check-parse-test.sh
run bash tests/version-compare-test.sh

step "discover: version sort, git tags, failed searches"
run bash tests/version-sort-test.sh
run bash tests/discover-tag-test.sh
run bash tests/discover-search-fail-test.sh
run bash tests/discover-successor-test.sh

step "staging copy"
run bash tests/stage-test.sh

step "doctor: a second helmup plugin on PATH"
run bash tests/doctor-test.sh

step "plugin root: skills run their own helpers"
run bash tests/plugin-root-test.sh

step "release rules (tools/release-check.sh)"
run bash tools/release-check-test.sh

step "version listing contract"
run bash .claude/skills/helm-chart-discover/scripts/listing-contract-test.sh

step "CRD delivery contract"
run bash .claude/skills/helm-chart-diff/scripts/crd-delivery-contract-test.sh

step "changed defaults contract"
run bash .claude/skills/helm-chart-diff/scripts/changed-defaults-contract-test.sh

step "silent no-op contract"
run bash .claude/skills/helm-chart-diff/scripts/silent-noop-contract-test.sh

step "chart values composition contract"
run bash .claude/skills/helm-chart-diff/scripts/chartvalues-contract-test.sh

if [ "$OFFLINE" = false ] && command -v helm >/dev/null 2>&1; then
  step "image diff contract (renders real charts)"
  run bash .claude/skills/helm-chart-diff/scripts/image-diff-contract-test.sh
fi

step "skill frontmatter (strict YAML: quote values with ': ', ' #' or a leading indicator)"
frontmatter_lint() {
  local f out bad=0
  for f in skills/*/SKILL.md; do
    out=$(awk '
      NR == 1 { if ($0 != "---") exit; next }
      $0 == "---" { exit }
      /^[A-Za-z_-]+:/ {
        key = $0; sub(/:.*/, "", key)
        val = $0; sub(/^[A-Za-z_-]+:[ \t]*/, "", val); sub(/\r$/, "", val)
        if (val == "") next
        q = substr(val, 1, 1)
        if (q == "\047" || q == "\"") {
          if (length(val) < 2 || substr(val, length(val), 1) != q) print "\"" key "\" opens with " q " but does not close it"
          next
        }
        if (val ~ /:[ \t]/ || val ~ /:$/) print "\"" key "\" is unquoted and contains \": \""
        else if (val ~ /[ \t]#/) print "\"" key "\" is unquoted and contains \" #\""
        else if (val ~ /^[]{}[?:,#&*!|>%@`-]/) print "\"" key "\" is unquoted and starts with \"" q "\""
      }' "$f")
    [ -z "$out" ] || { printf '%s\n' "$out" | sed "s#^#   $f: #"; bad=1; }
  done
  return "$bad"
}
run frontmatter_lint

step "plugin pack contents"
pack_contents() {
  local list stage work p f rc bad=0 out a b
  list=$(bash tools/pack-files.sh) || { echo "   tools/pack-files.sh failed"; return 1; }
  [ -n "$list" ] || { echo "   tools/pack-files.sh listed nothing"; return 1; }
  for p in $list; do
    case "$p" in
      *-test.sh) echo "   not shippable (contract test): $p"; bad=1 ;;
      .claude-plugin/*|bin/helmup-*|skills/*|hooks/*|lib/*|LICENSE|NOTICE|README.md|CHANGELOG.md) ;;
      .claude/skills/shared/helm-repo.sh|.claude/skills/*/scripts/*.sh) ;;
      *) echo "   not shippable: $p"; bad=1 ;;
    esac
  done
  # Required paths come from the working tree, not the list, so a dropped one fails here.
  for p in bin/* .claude/skills/shared/helm-repo.sh .claude-plugin/plugin.json \
    .claude-plugin/marketplace.json skills/*/SKILL.md hooks/guard-cluster.sh LICENSE NOTICE \
    README.md CHANGELOG.md $(grep -ho '\${ROOT}/[^" ]*' bin/* | sed 's#^\${ROOT}/##' | LC_ALL=C sort -u); do
    printf '%s\n' "$list" | grep -qxF -- "$p" || { echo "   missing from the pack: $p"; bad=1; }
  done
  stage="$(mktemp -d)/standalone"; work=$(mktemp -d)
  bash tools/export.sh --flavor standalone --out "$stage" >/dev/null || { echo "   tools/export.sh --flavor standalone failed"; return 1; }
  for f in "$stage"/bin/*; do
    [ -x "$f" ] || { echo "   not executable in the pack: bin/${f##*/}"; bad=1; continue; }
    case "${f##*/}" in
      helmup-crd-delivery) a=$(mktemp -d); b=$(mktemp -d)
        out=$(cd "$work" && bash "$f" "$a" "$b" 2>&1); rc=$?; rmdir "$a" "$b" ;;
      helmup-doctor) out=$(cd "$work" && bash "$f" --quiet 2>&1); rc=$?
        [ "$rc" -eq 1 ] && rc=0 ;;
      helmup-lock-refresh|helmup-pod-health|helmup-pull-oci|helmup-release-values)
        # No --help: their documented no-argument usage exits 1 and names the command.
        out=$(cd "$work" && bash "$f" 2>&1); rc=$?
        case "$out" in *"usage: ${f##*/}"*) [ "$rc" -eq 1 ] && rc=0 ;; esac ;;
      *) out=$(cd "$work" && bash "$f" --help 2>&1); rc=$? ;;
    esac
    [ "$rc" -eq 0 ] || { echo "   bin/${f##*/} exited $rc from the packed tree:"; printf '%s\n' "$out" | sed -n '1,5s/^/     /p'; bad=1; }
  done
  rm -rf "$work"
  PACK_STAGE=$stage
  [ "$bad" -eq 0 ] && echo "   $(printf '%s\n' "$list" | grep -c .) file(s) shipped"
  return "$bad"
}
PACK_STAGE=""
run pack_contents

step "plugin export: both flavors, digests, ac-skills suites from a read-only copy"
run bash tools/export-test.sh

step "leak scan"
run bash tools/leak-scan.sh

step "internal marketplace content sweeps (ac-skills export)"
if [ -f tools/skills-content-check.sh ] && [ -f tools/export/ac-skills.json ]; then
  run bash tools/skills-content-check.sh
  CC_FIX=$(mktemp -d)
  printf 'cp "$x" ~/.ss''h/id_rs''a\n' > "$CC_FIX/planted.sh"
  run bash -c '! bash tools/skills-content-check.sh "$1" >/dev/null' _ "$CC_FIX"
  run bash -c 'bash tools/skills-content-check.sh "$1/missing" >/dev/null 2>&1; [ $? -eq 2 ]' _ "$CC_FIX"
  if [ "$(id -u)" -ne 0 ]; then   # root reads a mode-000 file
    chmod 000 "$CC_FIX/planted.sh"
    run bash -c 'bash tools/skills-content-check.sh "$1" >/dev/null 2>&1; [ $? -eq 2 ]' _ "$CC_FIX"
    chmod 600 "$CC_FIX/planted.sh"
  fi
  rm -rf "$CC_FIX"
else
  echo "   SKIP: no tools/skills-content-check.sh or ac-skills.json (not published)"
fi

step "skills-sync.sh: the plugin folder is the source of its marketplace entry"
if [ -f tools/skills-sync-test.sh ] && [ -f tools/skills-sync.sh ] && [ -f tools/export/ac-skills.json ]; then
  run bash tools/skills-sync-test.sh
else
  echo "   SKIP: no tools/skills-sync.sh, its test or ac-skills.json (not published)"
fi

if command -v claude >/dev/null 2>&1; then
  step "claude plugin validate --strict"
  if [ -n "$PACK_STAGE" ]; then
    run claude plugin validate "$PACK_STAGE/.claude-plugin/plugin.json" --strict
  else
    echo "   FAILED: no packed stage to validate"; failed=1
  fi
  run claude plugin validate .claude-plugin/marketplace.json --strict
  run claude plugin validate skills --strict
fi
[ -z "$PACK_STAGE" ] || { chmod -R u+w "$PACK_STAGE"; rm -rf "$(dirname "$PACK_STAGE")"; }

echo ""
if [ "$failed" -eq 0 ]; then echo "check: ALL PASSED"; exit 0; fi
echo "check: FAILED"; exit 1
