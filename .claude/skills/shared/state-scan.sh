#!/usr/bin/env bash
# state-scan.sh — one-call, read-only pipeline state report for the helm-upgrade orchestrator.
#
# Usage:
#   state-scan.sh <chart-name>     # one chart
#   state-scan.sh --all            # every profile in .claude/profiles/
#
# Emits FACTS ONLY (no next-step logic — the agent decides):
#   - profile existence
#   - per-env: chartDir path/existence, deployed Chart.yaml version/appVersion,
#     version-suffixed sibling dirs, recorded upgradeState (if present),
#     the chart dir's own upgrade summary <chartDir>/.helmsman/upgrade.yaml (if present)
#   - extracted charts under the profile's extraction dir
#   - generated values files
#   - reports per stage in upgrade/reports/
#   - approval-ledger entries (upgrade/.pending, upgrade/.approvals), flagging stale items
#     (>30 days) as cleanup candidates — never deletes anything
#
# Recorded upgradeState and disk facts are printed side by side so the conductor can spot
# discrepancies (e.g. disk shows an upgrade the profile doesn't record) in a single call.
#
# Portability: must run on macOS /bin/bash 3.2 and BSD userland — no declare -A, no mapfile,
# no grep -P, no \s in sed. See CLAUDE.md "Shell Command Style".

set -euo pipefail

PROFILES_DIR=".claude/profiles"
REPORTS_DIR="upgrade/reports"
PENDING_DIR="upgrade/.pending"
APPROVALS_DIR="upgrade/.approvals"
STALE_DAYS=30

usage() {
  echo "Usage: state-scan.sh <chart-name> | --all"
}

[ $# -ge 1 ] || { usage >&2; exit 1; }

TARGET="$1"
case "$TARGET" in
  -h|--help) usage; exit 0 ;;
esac

if [ ! -d "$PROFILES_DIR" ]; then
  echo "profiles-dir: $PROFILES_DIR (MISSING — no charts managed yet)"
  exit 0
fi

# yaml_value FILE KEY-REGEX  -> first value for a top/next-level "key: value" line
yaml_value() {
  sed -n "s/^[[:space:]]*$2:[[:space:]]*\"\{0,1\}\([^\"#]*\).*/\1/p" "$1" 2>/dev/null \
    | sed 's/[[:space:]]*$//' | head -1
}

# chart_yaml_field DIR FIELD -> value from DIR/Chart.yaml
chart_yaml_field() {
  [ -f "$1/Chart.yaml" ] || return 0
  sed -n "s/^$2:[[:space:]]*\"\{0,1\}\([^\"#]*\).*/\1/p" "$1/Chart.yaml" 2>/dev/null \
    | sed 's/[[:space:]]*$//' | head -1
}

# summary_versions FILE KEY -> "chartVersion|appVersion" from a flow-mapped from:/to: line
summary_versions() {
  awk -v want="$2:" '
    $1 == want {
      line = $0
      sub(/^[^{]*\{/, "", line); sub(/\}.*$/, "", line)
      n = split(line, parts, ",")
      for (i = 1; i <= n; i++) {
        split(parts[i], kv, ":")
        k = kv[1]; v = kv[2]
        gsub(/[[:space:]"]/, "", k); gsub(/[[:space:]"]/, "", v)
        if (k == "chartVersion") cv = v
        if (k == "appVersion")   av = v
      }
      print cv "|" av; exit
    }
  ' "$1" 2>/dev/null
}

# summary_list_count FILE KEY -> number of "- " items under a top-level list key
summary_list_count() {
  awk -v want="$2" '
    $0 ~ "^" want ":"                        { in_list = 1; next }
    in_list && /^[^[:space:]-]/              { in_list = 0 }
    in_list && /^[[:space:]]*-[[:space:]]/   { n++ }
    END { print n + 0 }
  ' "$1" 2>/dev/null
}

# env_chartdirs PROFILE -> lines "env|chartDir"
env_chartdirs() {
  awk '
    /^environments:/            { in_env = 1; next }
    in_env && /^[^[:space:]]/   { in_env = 0 }
    in_env && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {
      env = $1; sub(/:$/, "", env); next
    }
    in_env && /chartDir:/ {
      line = $0
      sub(/.*chartDir:[[:space:]]*/, "", line)
      gsub(/"/, "", line)
      sub(/[[:space:]]*(#.*)?$/, "", line)
      if (env != "" && line != "") print env "|" line
    }
  ' "$1"
}

# upgrade_state PROFILE ENV -> "version|status|upgradedAt" from upgradeState.environments.<env>
upgrade_state() {
  awk -v want="$2" '
    /^upgradeState:/                       { in_us = 1; next }
    in_us && /^[^[:space:]]/               { in_us = 0 }
    in_us && /^  environments:[[:space:]]*$/ { in_envs = 1; next }
    in_us && in_envs && /^    [A-Za-z0-9_-]+:[[:space:]]*$/ {
      env = $1; sub(/:$/, "", env); next
    }
    in_us && in_envs && env == want {
      if ($1 == "version:")    { v = $2; gsub(/"/, "", v) }
      if ($1 == "status:")     { s = $2 }
      if ($1 == "upgradedAt:") { u = $2; gsub(/"/, "", u) }
    }
    END { if (v s u != "") print v "|" s "|" u }
  ' "$1"
}

scan_chart() {
  local profile="$1"
  local chart
  chart=$(basename "$profile" .yaml)

  echo "=== state-scan: ${chart} ==="
  echo "profile: ${profile} (exists)"

  if [ "$(yaml_value "$profile" kind)" = "terraform-iac" ]; then
    local iac_repo
    iac_repo=$(yaml_value "$profile" repo)
    echo "deployer: terraform (IaC profile — owned by helm-tf; releases come from the tfvars inventory)"
    if [ -n "$iac_repo" ] && [ -d "$iac_repo" ]; then
      echo "  iac repo: ${iac_repo} (exists)"
    else
      echo "  iac repo: ${iac_repo:-<unset>} (MISSING)"
    fi
    echo "  valuesDir: $(yaml_value "$profile" valuesDir)"
    if [ -d "upgrade/tf/${chart}" ]; then
      echo "  outputs under upgrade/tf/${chart}:"
      find "upgrade/tf/${chart}" -type f | sort | sed 's/^/    /'
    else
      echo "  outputs: none"
    fi
    echo ""
    return 0
  fi

  local target_version
  target_version=$(awk '/^upgradeState:/{f=1;next} f&&/^[^[:space:]]/{f=0} f&&/targetVersion:/{gsub(/.*targetVersion:[[:space:]]*/,"");gsub(/"/,"");print;exit}' "$profile")
  [ -n "$target_version" ] && echo "recorded targetVersion: ${target_version}"

  # --- per environment ---
  env_chartdirs "$profile" | while IFS='|' read -r env dir; do
    [ -n "$env" ] || continue
    echo "env ${env}:"
    if [ -d "$dir" ]; then
      echo "  chartDir: ${dir} (exists)"
      local dv da
      dv=$(chart_yaml_field "$dir" "version")
      da=$(chart_yaml_field "$dir" "appVersion")
      [ -n "$dv" ] && echo "  deployed Chart.yaml: version=${dv} appVersion=${da:-n/a}"
    else
      echo "  chartDir: ${dir} (MISSING)"
    fi
    # version-suffixed sibling dirs next to the chartDir (sibling-dir update convention)
    local parent base_prefix
    parent=$(dirname "$dir")
    base_prefix=$(basename "$dir" | sed 's/-[0-9][0-9.]*$//')
    if [ -d "$parent" ]; then
      local siblings
      siblings=$(ls -1 "$parent" 2>/dev/null | grep -E "^${base_prefix}-[0-9][0-9.]*$" || true)
      if [ -n "$siblings" ]; then
        echo "  sibling dirs in $(basename "$parent")/:"
        echo "$siblings" | while IFS= read -r s; do
          local sv
          sv=$(chart_yaml_field "$parent/$s" "version")
          echo "    ${s} (Chart.yaml version=${sv:-n/a})"
        done
      fi
    fi
    local rec
    rec=$(upgrade_state "$profile" "$env")
    if [ -n "$rec" ]; then
      echo "  recorded upgradeState: version=$(echo "$rec" | cut -d'|' -f1) status=$(echo "$rec" | cut -d'|' -f2) upgradedAt=$(echo "$rec" | cut -d'|' -f3)"
    else
      echo "  recorded upgradeState: (none)"
    fi
    # The chart dir's own record of the upgrade that produced it (helm-chart-update Step 7.4).
    local summary
    summary="${dir}/.helmsman/upgrade.yaml"
    if [ -f "$summary" ]; then
      local sfrom sto sfcv scv sav
      sfrom=$(summary_versions "$summary" from)
      sto=$(summary_versions "$summary" to)
      sfcv=$(echo "$sfrom" | cut -d'|' -f1)
      scv=$(echo "$sto" | cut -d'|' -f1)
      sav=$(echo "$sto" | cut -d'|' -f2)
      echo "  upgrade summary: ${summary}"
      echo "    from=${sfcv:-n/a} to=${scv:-n/a} appVersion=${sav:-n/a} strategy=$(yaml_value "$summary" strategy) upgradedAt=$(yaml_value "$summary" upgradedAt)"
      echo "    validation=$(yaml_value "$summary" validation) valuesFile=$(yaml_value "$summary" valuesFile) patchesCarried=$(summary_list_count "$summary" patchesCarried) patchesDropped=$(summary_list_count "$summary" patchesDropped)"
      echo "    filesPreserved=$(yaml_value "$summary" filesPreservedCount) filesDeleted=$(yaml_value "$summary" filesDeletedCount) filesAdded=$(yaml_value "$summary" filesAddedCount)"
    else
      echo "  upgrade summary: (none at ${summary})"
    fi
  done

  # --- extracted charts ---
  local exdir
  exdir=$(awk '/^extraction:/{f=1;next} f&&/^[^[:space:]]/{f=0} f&&/dir:/{gsub(/.*dir:[[:space:]]*/,"");gsub(/"/,"");print;exit}' "$profile")
  if [ -n "$exdir" ] && [ -d "$exdir" ]; then
    echo "extracted charts (${exdir}):"
    ls -1 "$exdir" 2>/dev/null | while IFS= read -r e; do
      [ -f "$exdir/$e/Chart.yaml" ] && echo "  ${e}"
    done
    echo "generated values (${exdir}):"
    ls -1 "$exdir" 2>/dev/null | grep -E '^new-values-.*\.yaml$' | sed 's/^/  /' || echo "  (none)"
  else
    echo "extracted charts: (extraction dir ${exdir:-unset} not present)"
  fi

  # --- reports per stage ---
  echo "reports (${REPORTS_DIR}):"
  local found_reports=false stage
  # Must list EVERY canonical stage token (CLAUDE.md § Report export), plus the
  # version-report token /helm-watch writes. A stage missing here is invisible to the
  # orchestrator's single-call state scan, so a saved report reads as never produced —
  # which is how k8s-compat reports went unseen.
  for stage in scout analysis prepare features k8s-compat crd-requirements update version-report; do
    local files
    files=$(ls -1 "${REPORTS_DIR}/${chart}"-*"${stage}"* 2>/dev/null || true)
    if [ -n "$files" ]; then
      found_reports=true
      echo "$files" | sed "s|^|  ${stage}: |"
    fi
  done
  [ "$found_reports" = false ] && echo "  (none)"

  # --- approval ledger ---
  echo "ledger:"
  local any_ledger=false f
  if [ -d "$PENDING_DIR" ]; then
    for f in "$PENDING_DIR"/*-"${chart}"-*.md; do
      [ -f "$f" ] || continue
      any_ledger=true
      if [ -n "$(find "$f" -mtime +"$STALE_DAYS" 2>/dev/null)" ]; then
        echo "  pending: $(basename "$f") [STALE >${STALE_DAYS}d — cleanup candidate]"
      else
        echo "  pending: $(basename "$f")"
      fi
    done
  fi
  if [ -d "$APPROVALS_DIR" ]; then
    for f in "$APPROVALS_DIR"/*-"${chart}"-*.yaml; do
      [ -f "$f" ] || continue
      any_ledger=true
      local consumed
      consumed=$(yaml_value "$f" "consumedAt")
      local flag=""
      [ -n "$(find "$f" -mtime +"$STALE_DAYS" 2>/dev/null)" ] && flag=" [STALE >${STALE_DAYS}d — cleanup candidate]"
      if [ -n "$consumed" ] && [ "$consumed" != "null" ]; then
        echo "  approval: $(basename "$f") consumedAt=${consumed}${flag}"
      else
        echo "  approval: $(basename "$f") UNCONSUMED (approved-but-unexecuted — resumable)${flag}"
      fi
    done
  fi
  [ "$any_ledger" = false ] && echo "  (none)"
  echo ""
}

if [ "$TARGET" = "--all" ]; then
  found=false
  for p in "$PROFILES_DIR"/*.yaml; do
    [ -f "$p" ] || continue
    found=true
    scan_chart "$p"
  done
  [ "$found" = false ] && echo "no profiles found in ${PROFILES_DIR}"
else
  profile="$PROFILES_DIR/${TARGET}.yaml"
  if [ ! -f "$profile" ]; then
    echo "=== state-scan: ${TARGET} ==="
    echo "profile: ${profile} (MISSING — run helm-profile first)"
    exit 0
  fi
  scan_chart "$profile"
fi
