---
name: helm-chart-update
description: Update deployed chart files for an environment using one of three strategies — backup-replace (mv + copy), sibling-dir (new version-suffixed dir, old kept as backup, thin-wrapper rebuild), or git-sync (rsync in-place). Highest-risk file operation, gated by an approval-ledger pair. Works with any Helm chart.
---

# Skill: helm-chart-update

## Purpose

Update the deployed chart files for a target environment. This is a **write** skill and the
**highest-risk** file operation in the upgrade pipeline — it modifies the files on disk that
represent the deployed state. It does **not** deploy anything to a cluster.

Three strategies (see Strategy Resolution below):
- **backup-replace** (default) — `mv` the current dir to a backup, copy the extracted chart in
- **sibling-dir** — create a NEW version-suffixed directory next to the current one; the old dir
  is left completely untouched as the de facto backup (thin-wrapper repos like
  `charts/argo-cd-<env>-<version>/`)
- **git-sync** — rsync in-place; auto-selected whenever `chartDir/.git` exists, and honoured when
  set explicitly with no `.git/` present (platform-generated profiles always set it: the
  workspace copy has no `.git/`, but the operator's real repository is git and the platform
  pushes the result there). Optionally carries forward local template patches the caller lists —
  see Step 3a-patches; this is also the shape the helmsman platform's `refresh-body` values
  migrations run headlessly.

## Configuration

Before running this skill, the agent must read the active profile from `.claude/profiles/<chart>.yaml` to obtain:

| Profile Field                     | Used For                                                      |
| --------------------------------- | ------------------------------------------------------------- |
| `chart.name`                      | `{chart}` substitution in dir patterns                        |
| `environments.{env}.chartDir`     | Path to the deployed chart directory for the target env       |
| `backup.strategy`                 | Update strategy: `backup-replace` (default) / `sibling-dir` / `git-sync` |
| `backup.pattern`                  | backup-replace only: backup dir name (RELATIVE patterns resolve against the PARENT of chartDir, never CWD) |
| `backup.dirPattern`               | sibling-dir only: NEW dir name, created in chartDir's parent (e.g., `argo-cd-{env}-{chartVersion}`) |
| `valuesFile.pattern`              | Naming convention for values files                            |
| `valuesFile.deployedName`         | Filename the values file gets inside the deployed dir (default: generated name; thin-wrapper repos typically use `values.yaml`) |
| `deploymentOrder`                 | Enforcement of upgrade order (e.g., test before prod)         |

## Inputs

| Parameter            | Required | Default | Description                                                    |
| -------------------- | -------- | ------- | -------------------------------------------------------------- |
| Environment          | Yes      | --      | Environment name from the profile                              |
| Extracted chart path | Yes      | --      | Path to the extracted chart (e.g., `upgrade/<chart-name>-X.Y.Z`)   |
| Values file path     | Yes      | --      | Path to the generated values file                              |
| Previous chart version | Yes    | --      | Version string for the backup name (e.g., `7.7.23`)           |
| Preserve list        | No       | (none)  | git-sync only. Anchored chart-dir-relative paths the sync must not touch, beyond the fixed `.git*`/`values-*.yaml` excludes — the merge target and any other declared values file living inside the chart dir, EXCEPT the chart's own `values.yaml`, which is vendored body the refresh must be free to move unless it IS the merge target |
| Patch list           | No       | (none)  | git-sync only. Chart-dir-relative files whose deployed bytes differ from pristine upstream at the PREVIOUS version — carried forward by Step 3a-patches rather than silently overwritten. On the platform this is server-computed; see "Computing the patch list" for a CLI conductor |

## Prerequisites

- The extracted chart must exist (run `helm-chart-extract` first).
- The generated values file must exist (run `helm-values-migrate` first).
- The current deployed chart directory must exist.
- **Follow the deployment order** from the profile. Typically upgrade lower environments first.

## Security

**Write — scoped to deployed chart directories (plus the single profile field changes listed in
the approved plan).** This is the highest-risk skill in the pipeline.

**Runs only inside an `update-config` execute invocation** — the invoking agent has already
verified a valid approval-ledger pair (pending plan + hash-bound token the conductor wrote on the
user's yes) **or the headless platform posture** (`HELM_UPGRADE_APPROVAL=auto` +
`[PLATFORM-RUN]` in the task prompt — see `helm-update-config.md`'s "Headless platform posture").
Mid-run user interaction is impossible; every operation must come from the approved pending plan
or, headlessly, from the invoking prompt's own parameters. The `guard-deployed-dirs.sh` hook
enforces this deterministically — it allows these mutations because the token is valid (or the
posture is `auto`), and denies any deployed-dir write that lacks one.

One thing the token cannot cover: if the `chartDir`, the target, or any component between them is a
**symbolic link**, the hook denies in every posture. Its prefix check is lexical and cannot see
where a link points, so a valid token would otherwise authorize a write outside the directory its
own scope names. Check with `[ -L … ]` before mutating and stop if it fires — a linked chart dir is
a repo to fix, not a path to route around.

## Strategy Resolution

Resolve the strategy in this order — first match wins:

1. `chartDir/.git` exists → **git-sync** (always wins, regardless of profile; git IS the backup)
2. `profile.backup.strategy` is set → use it (`backup-replace`, `sibling-dir`, or `git-sync` —
   the last one legitimately fires with no `.git/` present, for a chart dir the operator syncs
   into a repo some other way, and is what every platform-generated profile sets)
3. Default → **backup-replace**

## Workflow

### Step 1 — Pre-Flight Checks

Before any mutations, verify all prerequisites are met:

```bash
ENV="<environment name>"
EXTRACTED_CHART="<extracted chart path>"
VALUES_FILE="<generated values file path>"
CHART_DIR="<from profile: environments.<env>.chartDir>"
PREVIOUS_VERSION="<previous chart version>"
# backup-replace only. A RELATIVE backup.pattern resolves against the PARENT of chartDir —
# never against the current working directory (a relative pattern once nearly moved a deployed
# dir across repos into the config repo).
BACKUP_DIR="<backup.pattern with {env}/{chartVersion} substituted; if relative: $(dirname "$CHART_DIR")/<pattern>>"
# sibling-dir only: the NEW deployed dir, created in chartDir's parent
NEW_DIR="$(dirname "$CHART_DIR")/<backup.dirPattern with {chart}/{env}/{chartVersion} substituted>"

echo "=== Pre-Flight Checks ==="

# 1. Source extracted chart exists
if [[ ! -d "$EXTRACTED_CHART" ]]; then
  echo "FAIL: Extracted chart not found: ${EXTRACTED_CHART}"
  echo "  Run helm-chart-extract first."
  exit 1
fi

# 2. Values file exists
if [[ ! -f "$VALUES_FILE" ]]; then
  echo "FAIL: Values file not found: ${VALUES_FILE}"
  echo "  Run helm-values-migrate first."
  exit 1
fi

# 3. Current chart directory exists
if [[ ! -d "$CHART_DIR" ]]; then
  echo "FAIL: Current chart directory not found: ${CHART_DIR}"
  exit 1
fi

# 4. Detect git repository
IS_GIT_REPO=false
if [[ -d "${CHART_DIR}/.git" ]]; then
  IS_GIT_REPO=true
  echo "INFO: chartDir is a git repository — using in-place sync mode (no backup/rename)"
  # Check for uncommitted changes
  if git -C "${CHART_DIR}" status --porcelain 2>/dev/null | grep -q .; then
    echo "WARNING: Git repo has uncommitted changes. Consider committing or stashing before proceeding."
  fi
  # rsync is preferred, not required: Step 3a-fallback covers its absence with per-file
  # comm/cp/rm-f. A hard FAIL here on an older image would refuse a sync the fallback can do.
  HAVE_RSYNC=true
  if ! command -v rsync &>/dev/null; then
    HAVE_RSYNC=false
    echo "WARNING: rsync not found on PATH — using Step 3a-fallback (per-file sync)"
  fi
fi

# Resolve strategy: git-detect wins -> profile backup.strategy -> default backup-replace
STRATEGY="<from profile: backup.strategy, default backup-replace>"
[[ "$IS_GIT_REPO" == "true" ]] && STRATEGY="git-sync"

# 5a. backup-replace: backup target must not already exist
if [[ "$STRATEGY" == "backup-replace" ]] && [[ -d "$BACKUP_DIR" ]]; then
  echo "FAIL: Backup directory already exists: ${BACKUP_DIR}"
  echo "  Remove it or rename it before proceeding."
  exit 1
fi

# 5b. sibling-dir: the NEW dir must not already exist; the old dir is NEVER touched
if [[ "$STRATEGY" == "sibling-dir" ]] && [[ -d "$NEW_DIR" ]]; then
  echo "FAIL: Target sibling directory already exists: ${NEW_DIR}"
  echo "  A previous run may have created it — inspect before proceeding."
  exit 1
fi

# 5c. sibling-dir: detect thin-wrapper layout (Chart.yaml with a dependencies: block)
IS_WRAPPER=false
if grep -qE '^dependencies:' "${CHART_DIR}/Chart.yaml" 2>/dev/null; then
  IS_WRAPPER=true
fi

# 6. Verify extracted chart has expected files (not required for sibling-dir wrapper rebuilds,
#    which vendor the upstream chart via `helm dependency update` instead of copying it)
for f in Chart.yaml values.yaml templates; do
  if [[ ! -e "${EXTRACTED_CHART}/${f}" ]]; then
    echo "FAIL: Missing ${f} in extracted chart"
    exit 1
  fi
done

echo "All pre-flight checks passed."
echo "Strategy: ${STRATEGY}  (wrapper: ${IS_WRAPPER})"
```

### Step 2 — The Plan (Phase A output; approval arrives via the ledger)

These plan blocks are what the agent writes to `upgrade/.pending/update-config-<chart>-<env>.md`
and returns in `## PLAN` during Phase A. Execution happens only in a later invocation with a
valid token (the conductor writes it on the user's yes; the token-file Write is the prompt) — the
skill never asks "yes/no" inline.

#### backup-replace:

```
=== Chart Files Update Plan (BACKUP + REPLACE) ===
Environment:      <env>
Current chart:    <chartDir>  (version <PREVIOUS_VERSION>)
New chart source: <extracted_chart_path>
Values file:      <values_file_path>

⚠ This updates chart files on disk only — no cluster deployment.

File operations:
  1. BACKUP  <chartDir>  ->  <backup_dir>
  2. COPY    <extracted_chart_path>  ->  <chartDir>
  3. COPY    <values_file_path>  ->  <chartDir>/<deployed values name>
```

#### sibling-dir (old dir untouched; thin-wrapper rebuild):

```
=== Chart Files Update Plan (SIBLING-DIR — old dir untouched) ===
Environment:      <env>
Current chart:    <chartDir>  (version <PREVIOUS_VERSION>)  [kept as-is = backup]
New chart dir:    <new_dir>   (from backup.dirPattern)
Values file:      <values_file_path>

⚠ This creates a NEW directory only — the current dir and the deployment pointer are untouched.

File operations:
  1. MKDIR   <new_dir>
  2. WRITE   <new_dir>/Chart.yaml        (copy of old wrapper Chart.yaml with version/appVersion/
                                          dependency version bumped; name + description preserved)
  3. VENDOR  helm dependency update <new_dir>   (only if the old dir has Chart.lock / charts/*.tgz)
  4. COPY    <values_file_path>  ->  <new_dir>/<deployed values name (e.g., values.yaml)>
  5. VALIDATE <new_dir>
  6. PROFILE  environments.<env>.chartDir  ->  <new_dir>   (repoint — this exact field only)
  7. PROFILE  upgradeState.environments.<env>  ->  version/status/upgradedAt stamp (after recheck)
```

#### git-sync (`.git/` detected in chartDir, or `backup.strategy: git-sync` set explicitly):

```
=== Chart Files Update Plan (GIT REPO — in-place sync) ===
Environment:      <env>
Current chart:    <chartDir>  (version <PREVIOUS_VERSION>)  [GIT REPO]
New chart source: <extracted_chart_path>
Values file:      <values_file_path>

⚠ This updates chart files in-place — .git/ is preserved, no backup directory created.
⚠ Use `git diff` to review changes, `git checkout .` to rollback.

File operations:
  0. MERGE   <each patch, if any> deployed ⊕ pristine <PREVIOUS_VERSION> ⊕ pristine <target> ->
             per-file planned action (merged / kept-local-addition / merged-into-renamed / deleted)
             or dropped-with-reason — see Step 3a-patches. Skip this line when no patch list is given.
  1. RSYNC   <extracted_chart_path>/  ->  <chartDir>/
             (excludes: .git, .gitignore, values-*.yaml, new-values-*.yaml
              + preserve list: <each preserve-list path, anchored, or "(none)">)
  2. RESTORE merged patches over the synced tree; re-delete any operator deletion the fixed
             excludes let survive — see Step 3b-restore. Skip when no patch list is given.
  3. COPY    <values_file_path>  ->  <chartDir>/<deployed values name>
             — SKIPPED in the headless platform posture (the values file is already at its
             canonical path there; the platform merges server-side and discards this profile).
```

### Step 3 — Apply Changes

#### sibling-dir mode (old dir untouched — thin-wrapper rebuild)

The session-proven flow for repos that keep one version-suffixed dir per release
(`charts/argo-cd-test-9.5.11` → `charts/argo-cd-test-10.1.4`). The extracted chart tree is NOT
copied — a thin wrapper vendors the upstream chart as a dependency.

**Step 3a — Create the new dir and rebuild the wrapper Chart.yaml:**

```bash
mkdir -p "${NEW_DIR}"

# Copy the OLD wrapper Chart.yaml and bump exactly three fields:
#   version:      -> <target chartVersion>
#   appVersion:   -> <target appVersion>
#   dependencies[].version (the upstream chart dep) -> <target chartVersion>
# Preserve the hand-built name:, description:, and everything else verbatim.
# Use the agent's edit capability (not sed) to keep comments/structure intact.
cp "${CHART_DIR}/Chart.yaml" "${NEW_DIR}/Chart.yaml"
# ... then edit the three version fields in ${NEW_DIR}/Chart.yaml ...
```

**Step 3b — Mirror the old dir's vendoring convention:**

```bash
# Vendor dependencies ONLY if the old dir does (Chart.lock or charts/*.tgz present)
if [[ -f "${CHART_DIR}/Chart.lock" ]] || ls "${CHART_DIR}"/charts/*.tgz >/dev/null 2>&1; then
  helm dependency update "${NEW_DIR}"   # writes Chart.lock + charts/<dep>-<ver>.tgz
fi
```

**Step 3c — non-wrapper variant** (deployed Chart.yaml has no `dependencies:` block): instead of
3a/3b, `cp -r "${EXTRACTED_CHART}/." "${NEW_DIR}/"` — a full chart copy into the new dir.

The old `${CHART_DIR}` is never renamed, modified, or deleted — it IS the backup
(Safety Invariant #6 holds by construction).

#### backup-replace mode (non-git directory)

**Step 3a — Backup Current Chart:**

```bash
echo "Backing up current chart..."
mv "${CHART_DIR}" "${BACKUP_DIR}"
echo "Backed up to: ${BACKUP_DIR}"
```

**Step 3b — Copy Extracted Chart (atomic):**

```bash
echo "Copying new chart..."
# Copy to a temp directory alongside the target (same filesystem guarantees atomic mv)
TEMP_CHART=$(mktemp -d "${CHART_DIR}.new-XXXXXX")
cp -r "${EXTRACTED_CHART}/." "${TEMP_CHART}/"
mv "${TEMP_CHART}" "${CHART_DIR}"
echo "New chart installed at: ${CHART_DIR}"
```

If `cp -r` fails, clean up the partial temp directory:
```bash
rm -rf "${TEMP_CHART}"
```
The backup remains intact for recovery.

#### Git-repo mode (in-place sync)

This mode is also what the helmsman platform runs headlessly for a `refresh-body` values
migration (`helm-update-config.md`'s Headless platform posture): the platform supplies a
**patch list** (local template modifications to carry forward) and a **preserve list**
(operator-owned files the sync must not touch beyond the fixed excludes). Both are optional — an
interactive run with neither behaves exactly as before this section existed.

**Step 3a-patches — carry local patches forward, BEFORE the sync:**

The platform computed PATCH_FILES from a comparison against pristine upstream at
`PREVIOUS_VERSION`; a CLI conductor without that comparison can derive one — see "Computing the
patch list" below. Skip this whole step when `PATCH_FILES` is empty.

```bash
# Inputs: CHART, ENV, PREVIOUS_VERSION, TARGET_VERSION, CHART_DIR, EXTRACTED_CHART,
# PATCH_FILES (whitespace-separated chart-dir-relative paths; empty => nothing to do).
WORK="upgrade/.body-refresh/${CHART}-${ENV}"
PRISTINE_OLD="upgrade/${CHART}-${PREVIOUS_VERSION}"
mkdir -p "${WORK}/deployed" "${WORK}/merged"
: > "${WORK}/carried.tsv"   # file<TAB>action<TAB>output_file<TAB>note
: > "${WORK}/dropped.tsv"   # file<TAB>reason

# Pristine OLD is the merge base. helm-first, --skip-deps: template bytes need no dependency
# build. (git upstream: add --tag <tagPrefix><PREVIOUS_VERSION> --repo-path upgrade/repo
# --chart-dir-in-repo <chartSubpath> per the profile's upstream config.)
if [ -n "$PATCH_FILES" ] && [ ! -f "${PRISTINE_OLD}/Chart.yaml" ]; then
  bash .claude/skills/helm-chart-extract/scripts/extract.sh \
    --chart-name "$CHART" --chart-version "$PREVIOUS_VERSION" --skip-deps --output-dir upgrade
fi

for f in $PATCH_FILES; do
  dep="${CHART_DIR}/${f}"
  old="${PRISTINE_OLD}/${f}"
  new="${EXTRACTED_CHART}/${f}"

  if [ ! -f "$dep" ]; then
    # The operator DELETED an upstream file — nothing to merge; carry the deletion forward
    # (Step 3b-restore re-removes it if the sync's fixed excludes let it survive).
    printf '%s\t%s\t%s\t%s\n' "$f" deleted "$f" "absent in deployed tree" >> "${WORK}/carried.tsv"
    continue
  fi
  mkdir -p "$(dirname "${WORK}/deployed/${f}")" "$(dirname "${WORK}/merged/${f}")"
  cp "$dep" "${WORK}/deployed/${f}"

  if [ ! -f "$old" ]; then
    # The operator ADDED a file with no pristine-old equivalent — no merge base.
    if [ -f "$new" ] && ! cmp -s "$dep" "$new"; then
      printf '%s\t%s\n' "$f" upstream-added-same-path >> "${WORK}/dropped.tsv"
    else
      cp "$dep" "${WORK}/merged/${f}"
      printf '%s\t%s\t%s\t%s\n' "$f" kept-local-addition "$f" "" >> "${WORK}/carried.tsv"
    fi
    continue
  fi

  if [ ! -f "$new" ]; then
    echo "SUCCESSOR-SEARCH: $f — upstream removed or renamed it, see Step 3a-successor below"
    continue
  fi

  git merge-file -p --diff3 -L deployed -L "upstream ${PREVIOUS_VERSION}" -L "upstream ${TARGET_VERSION}" \
    "${WORK}/deployed/${f}" "$old" "$new" > "${WORK}/merged/${f}"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    if cmp -s "${WORK}/merged/${f}" "$new"; then
      rm -f "${WORK}/merged/${f}"
      printf '%s\t%s\n' "$f" upstreamed >> "${WORK}/dropped.tsv"
    else
      printf '%s\t%s\t%s\t%s\n' "$f" merged "$f" "clean 3-way merge" >> "${WORK}/carried.tsv"
    fi
  elif [ "$rc" -gt 127 ]; then
    rm -f "${WORK}/merged/${f}"
    printf '%s\t%s\n' "$f" "merge-error rc=$rc" >> "${WORK}/dropped.tsv"
  else
    echo "CONFLICT: $rc hunk(s) in $f — go to Step 3a-conflict"
  fi
done
```

**Step 3a-conflict** — a conflicted hunk is a QUESTION, and answering it is your job, not
`git merge-file`'s. The three-way merge only reports that the operator and upstream both edited
the same region; whether those two edits actually contradict each other is a judgement, and you
hold all three versions (`${WORK}/deployed/${f}`, `$old`, `$new`) to make it with.

Read the conflict region in `${WORK}/merged/${f}` and decide:

- **Reconcilable** — the two edits touch the same lines but express different intentions that can
  both stand. The commonest shape by far: the operator reordered or reformatted a region and
  upstream changed a value inside it. Write the resolved file over `${WORK}/merged/${f}` with the
  conflict markers gone, keeping the operator's intent AND upstream's new value, then record it as
  `merged` with a `note` naming what you reconciled — for example
  `reordered keys preserved; upstream's new appVersion taken`.
- **Contradictory or unclear** — the two edits cannot both be true (upstream removed the thing the
  patch configures, or rewrote it so the local change no longer means anything), or you cannot
  establish what the operator intended. Drop it: `printf '%s\t%s\n' "$f" conflict >> dropped.tsv`,
  and let the sync's fresh copy stand.

Two rules, and the first is absolute:

1. **Never silently prefer one side.** Every conflicted file leaves this step named in exactly one
   of `carried.tsv` or `dropped.tsv`. Resolving by taking upstream wholesale and calling it
   `merged` is the one outcome that is worse than either honest answer, because the report then
   says a patch was carried that was in fact discarded — and the server re-derives that claim from
   the output bytes, so it will be caught and the whole analysis marked `suspect`.
2. **Prefer dropping to guessing.** A dropped patch is reported by name and the operator re-applies
   it in the same PR; a wrongly merged one ships a chart nobody wrote. Uncertainty resolves toward
   `dropped.tsv`.

**Step 3a-successor** — for each `SUCCESSOR-SEARCH` hit (upstream removed the path at the OLD
version): look for a same-kind, same-name resource the target chart renamed to.

```bash
# $f is the patched path, $old its pristine-OLD copy, from the loop above.
kind=$(grep -m1 '^kind:' "$old" | awk '{print $2}')
name=$(grep -m1 '  name:' "$old" | awk '{print $2}')
candidates=$(grep -rlE "^kind:[[:space:]]*${kind}[[:space:]]*\$" "${EXTRACTED_CHART}/templates" 2>/dev/null \
  | while IFS= read -r cand; do grep -q "  name: ${name}" "$cand" 2>/dev/null && echo "$cand"; done)
count=$(printf '%s\n' "$candidates" | grep -c . || true)
if [ "$count" -eq 1 ]; then
  rel="${candidates#"${EXTRACTED_CHART}"/}"
  git merge-file -p --diff3 -L deployed -L "upstream ${PREVIOUS_VERSION}" -L "upstream ${TARGET_VERSION}" \
    "${WORK}/deployed/${f}" "$old" "$candidates" > "${WORK}/merged/${rel}"
  printf '%s\t%s\t%s\t%s\n' "$f" merged-into-renamed "$rel" "successor found by kind+name" >> "${WORK}/carried.tsv"
else
  printf '%s\t%s\n' "$f" removed-upstream >> "${WORK}/dropped.tsv"
fi
```

Chart.yaml rule: if `Chart.yaml` was in the patch list and got carried, verify afterward that its
`version:` reads the TARGET version — a merge that resolved to the deployed side (the version
hunk did not change, since deployed == old there) is fine; anything else means the local patch
touched the version line itself, which cannot both carry the patch and land on the target
version, so move it to `dropped.tsv` with reason `chart-yaml-version` and let the sync's own copy
of the target `Chart.yaml` stand.

A `Chart.yaml` that differs from pristine ONLY in key order or indentation is not in the patch
list at all — the server's pre-check compares that one file semantically, so reformatting alone
never reaches you. If `Chart.yaml` IS listed, something in its CONTENT differs, and Step
3a-conflict's judgement applies to it like any other file.

**Step 3a-form — give each subchart the deployed chart's packaging, BEFORE the sync:**

A published chart archive carries its subcharts as directories (`charts/<name>/`), and
`helm dependency build` then adds `charts/<name>-<ver>.tgz` beside them, so the extracted target can
hold one subchart twice. Helm loads both copies. Keep exactly one form per subchart: packaged where
the deployed chart packages it (or packages any subchart, for one new at the target), expanded
otherwise. This edits `EXTRACTED_CHART` only — it is under `upgrade/`, never a chart dir — so the
`--delete` sync below then lands the deployed form. The server refuses a refresh whose output still
vendors a subchart both ways.

```bash
archive_chart_name() {   # $1: a subchart archive -> the name in its own Chart.yaml
  local m n
  m=$(tar -tzf "$1" 2>/dev/null | grep '^[^/]*/Chart\.yaml$') || return 1
  case "$m" in *$'\n'*) return 1 ;; esac   # two chart roots, or one listed twice: ambiguous
  n=$(tar -xzOf "$1" "$m" 2>/dev/null | sed -n 's/^name:[[:space:]]*//p' | tr -d "\"'") || return 1
  n="${n%%$'\n'*}"
  case "$n" in ''|.|..|*/*|*\\*) return 1 ;; esac   # a bare name only: it feeds rm -rf charts/<name>
  printf '%s\n' "$n"
}
: > "${WORK}/packaged.txt"
for f in "${CHART_DIR}"/charts/*.tgz "${CHART_DIR}"/charts/*.tar.gz; do
  [ -e "$f" ] || continue
  n=$(archive_chart_name "$f") || continue
  if [ -n "$n" ] && [ ! -d "${CHART_DIR}/charts/${n}" ]; then echo "$n" >> "${WORK}/packaged.txt"; fi
done
for t in "${EXTRACTED_CHART}"/charts/*.tgz "${EXTRACTED_CHART}"/charts/*.tar.gz; do
  [ -e "$t" ] || continue
  n=$(archive_chart_name "$t") || continue
  if [ -z "$n" ] || [ ! -d "${EXTRACTED_CHART}/charts/${n}" ]; then continue; fi   # one form already
  if grep -qx "$n" "${WORK}/packaged.txt" ||
     { [ ! -d "${CHART_DIR}/charts/${n}" ] && [ -s "${WORK}/packaged.txt" ]; }; then
    rm -rf "${EXTRACTED_CHART:?}/charts/${n}"
    echo "subchart ${n}: packaged, as deployed (charts/$(basename "$t"))"
  else
    rm -f "$t"
    echo "subchart ${n}: expanded, as deployed (charts/${n}/)"
  fi
done
while IFS= read -r n; do
  if [ -n "$n" ] && [ -d "${EXTRACTED_CHART}/charts/${n}" ]; then
    echo "FORM CHANGE: ${n} was packaged; the target has no archive for it, so it lands expanded"
  fi
done < "${WORK}/packaged.txt"
```

Name every `FORM CHANGE` line in the report: the push diff will show that archive replaced by a
directory, which renders the same but is not what the repository committed before.

**Step 3a — Sync chart files in-place:**

```bash
echo "Syncing chart files in-place (git repo mode)..."
EXCL="--exclude=.git --exclude=.gitignore --exclude=.gitattributes --exclude=.helmsman --exclude=values-*.yaml --exclude=new-values-*.yaml"
for p in $PRESERVE_FILES; do EXCL="$EXCL --exclude=/${p}"; done   # anchored: a PATH, not a glob

( cd "${CHART_DIR}" && find . -type f ! -path './.git/*' | sed 's|^\./||' | sort ) > "${WORK}/before.txt"

if [ "$HAVE_RSYNC" = "true" ]; then
  # shellcheck disable=SC2086
  rsync -a --delete $EXCL "${EXTRACTED_CHART}/" "${CHART_DIR}/"
else
  echo "rsync unavailable — using Step 3a-fallback"
  # See Step 3a-fallback below; it reads the same PRESERVE_FILES.
fi

( cd "${CHART_DIR}" && find . -type f ! -path './.git/*' | sed 's|^\./||' | sort ) > "${WORK}/after.txt"
comm -23 "${WORK}/before.txt" "${WORK}/after.txt" > "${WORK}/deleted.txt"   # files_deleted
echo "Chart files synced to: ${CHART_DIR}"
```

**Step 3a-fallback — no rsync on PATH.** Per-file, bash-3.2-clean, and `rm -f` only (never
`rm -r`/`rm -rf` — that floor holds even here, and `guard-deployed-dirs.sh` denies it in every
posture regardless):

```bash
keep_path() {   # $1: chart-dir-relative path. Returns 0 (keep) for the fixed excludes or the
                # preserve list — same rule the rsync arm's exclude flags express.
  case "$1" in .git|.git/*|.helmsman|.helmsman/*|*/.helmsman|*/.helmsman/*) return 0 ;; esac
  case "${1##*/}" in .gitignore|.gitattributes|values-*.yaml|new-values-*.yaml) return 0 ;; esac
  for p in $PRESERVE_FILES; do [ "$1" = "$p" ] && return 0; done
  return 1
}
( cd "${EXTRACTED_CHART}" && find . -type f | sed 's|^\./||' | sort ) > "${WORK}/source.txt"
while IFS= read -r f; do        # 1. delete dest files the source no longer has
  [ -n "$f" ] || continue
  keep_path "$f" && continue
  [ -e "${EXTRACTED_CHART}/${f}" ] || rm -f "${CHART_DIR}/${f}"
done < "${WORK}/before.txt"
while IFS= read -r f; do        # 2. copy source files over the destination
  [ -n "$f" ] || continue
  keep_path "$f" && continue
  mkdir -p "$(dirname "${CHART_DIR}/${f}")"
  cp "${EXTRACTED_CHART}/${f}" "${CHART_DIR}/${f}"
done < "${WORK}/source.txt"
find "${CHART_DIR}" -depth -type d -empty ! -name .git -exec rmdir {} + 2>/dev/null || true
```

**Step 3b-restore — lay the merged patches back over the fresh tree, AFTER the sync:**

```bash
while IFS="$(printf '\t')" read -r f action out note; do
  [ -n "$f" ] || continue
  case "$action" in
    deleted) rm -f "${CHART_DIR}/${out}" ;;
    *)
      mkdir -p "$(dirname "${CHART_DIR}/${out}")"
      cp "${WORK}/merged/${f}" "${CHART_DIR}/${out}"
      # A file that landed IDENTICAL to the just-synced target was upstreamed after all —
      # move it from carried to dropped rather than reporting a patch that changed nothing.
      if cmp -s "${CHART_DIR}/${out}" "${EXTRACTED_CHART}/${out}" 2>/dev/null; then
        echo "UPSTREAMED after all: ${f} — move to patches_dropped (reason upstreamed)"
      fi
      ;;
  esac
done < "${WORK}/carried.tsv"
```

Key behaviors:
- `--delete` removes files from chartDir that no longer exist in the extracted chart (e.g., removed templates) — `deleted.txt` above is that same set, kept as the `files_deleted` record
- Excludes preserve: `.git/`, `.gitignore`, `.gitattributes`, every `values-*.yaml`, and every anchored preserve-list path — kept as the `files_preserved` record. The chart's OWN `values.yaml` is **not** among them unless the caller names it: it is vendored body, so a refresh that keeps it leaves the deployed version's defaults under the target version's templates
- If the sync fails partway, the repo is partially updated but `.git/` is intact — user can `git checkout .` to revert
- **Report every drop.** On the platform a dropped patch makes the migration `suspect` and **unpushable** — there is no attended push to confirm it; the operator resolves the patch in the repository and re-runs. The server already removes patches the target version contains (`upstreamed`) and refuses predicted conflicts before the run, so a drop here is a real loss. Never omit one to avoid it.


**Step 3c-charts — reconcile `charts/` against `Chart.yaml`, AFTER the sync:**

The sync replaces `charts/` wholesale, and the extracted target tree was built with
`helm dependency build` — so a target that declares dependencies ships `charts/<dep>-<ver>.tgz`
whether or not the deployed chart had one. Helm loads **every** chart under `charts/` regardless of
what `Chart.yaml` declares, so an archive the merged `Chart.yaml` does not name still renders and
still deploys objects nobody asked for. The server cannot catch this: its pre-check compares the
DEPLOYED body against pristine at the DEPLOYED version, and an archive that only exists at the
target is invisible to it.

```bash
# Declared dependency names from the MERGED Chart.yaml (the one that will be committed).
DECLARED=$(awk '/^dependencies:/{d=1;next} d&&/^[a-zA-Z]/{d=0} d&&/^[[:space:]]*-[[:space:]]*name:/{print $3}' \
  "${CHART_DIR}/Chart.yaml" 2>/dev/null | sort -u)

for f in "${CHART_DIR}"/charts/*.tgz "${CHART_DIR}"/charts/*.tar.gz; do
  [ -e "$f" ] || continue
  base=$(basename "$f")
  # <name>-<semver>.tgz -> <name>
  name=$(printf %s "$base" | sed -E 's/-[0-9]+\.[0-9]+\.[0-9]+.*$//')
  if grep -qx "$name" <<<"$DECLARED"; then continue; fi
  rm -f "$f"
  echo "removed undeclared subchart archive: charts/${base}"
done
```

The rule is deterministic — declared versus present — so it is not a judgement call. Two outcomes,
both reported:

- **Removed**: record it in `data.remediations[]` as `{path: "charts/<file>", action: "removed",
  reason: "arrived from <target> via the body sync; not declared in Chart.yaml dependencies"}`.
  This is a real deletion inside the chart directory and it shows up in the push diff, which is
  where a human reviews it.
- **Kept**: every archive the merged `Chart.yaml` declares stays. Record the ones the sync ADDED in
  `data.chart_body.files_added[]` — they are in none of the other lists (not `files_preserved`,
  they were not excluded; not `files_deleted`, they are additions; not `patches_*`, those iterate
  the patch list), so without this they reach the operator's repo unmentioned.

Then re-run validation. If `charts/` was the only thing wrong, this is what turns a blocked run
into a passing one.

### Computing the patch list (CLI conductor, no server pre-check available)

```bash
# Candidates: deployed files whose bytes differ from pristine OLD, plus files only the deployed
# dir has. Confirm the list with the user before passing it as PATCH_FILES — a stray editor
# backup or a build artifact is not a patch.
diff -rq "$PRISTINE_OLD" "${CHART_DIR}" | grep -v -e '/\.git' -e '/values-[^/]*\.yaml'
#   "Files A and B differ"        -> patched (goes through the merge)
#   "Only in <chartDir>…: X"      -> operator-added (kept-local-addition)
#   "Only in <PRISTINE_OLD>…: X"  -> operator-deleted (deleted)
```

### Step 4 — Copy Values File

```bash
# Destination dir: NEW_DIR for sibling-dir, CHART_DIR otherwise.
# Destination name: valuesFile.deployedName if set (thin-wrapper repos typically use
# values.yaml), otherwise the generated file's own name.
DEST_VALUES="<dest dir>/<deployed values name>"

echo "Copying values file..."
cp "${VALUES_FILE}" "${DEST_VALUES}"
echo "Values file copied to: ${DEST_VALUES}"
```

### Step 5 — Verify

Confirm the updated chart directory is correct (`TARGET_DIR` = `NEW_DIR` for sibling-dir,
`CHART_DIR` otherwise):

```bash
echo "=== Verification ==="

# Check Chart.yaml version
echo "Chart.yaml contents:"
grep -E '^(version|appVersion):' "${TARGET_DIR}/Chart.yaml"

# Check values file is in place
echo ""
echo "Values file:"
ls -la "${DEST_VALUES}"

# Check chart content (templates/ for full charts; Chart.lock + charts/ for wrapper rebuilds)
echo ""
ls -1 "${TARGET_DIR}"
```

Then run full validation (`helm-validate` skill / `validate.sh`) against `TARGET_DIR` and report
the script verdict verbatim.

### Step 6 — Rollback Procedures (include in the report, per strategy)

#### sibling-dir:

```
=== Rollback (SIBLING-DIR) ===
The old directory <chartDir-old> was never touched and the deployment pointer never moved —
to roll back, simply don't cut over (or repoint it back). If the profile was already
repointed/stamped, revert:

  environments.<env>.chartDir  ->  <chartDir-old>
  upgradeState.environments.<env>  ->  previous version/status

The new directory <new_dir> can be removed by YOU if unwanted — the pipeline never deletes it.
```

#### backup-replace:

```
=== Rollback (BACKUP + REPLACE) ===
To revert the file changes — whether before deployment or after a failed rollout — restore the backup:

  rm -rf <chartDir>
  mv <backup_dir> <chartDir>

After the chart has been successfully deployed and validated in the cluster, you may remove the backup:

  rm -rf <backup_dir>
```

#### git-sync:

```
=== Rollback (GIT REPO) ===
To revert all file changes:

  cd <chartDir>
  git checkout .
  rm -f .helmsman/upgrade.yaml

`git checkout .` cannot remove the upgrade summary while it is untracked (the first upgrade of
a chart), so without the `rm -f` a rolled-back chart keeps a summary asserting an upgrade that
was reverted. On a SECOND or later upgrade the summary is tracked instead: `git checkout .`
restores the previously committed one, which is already the correct end state, so skip the
`rm -f` there — and if it has already run, `git checkout -- .helmsman/upgrade.yaml` puts that
copy back. Check `git status` before committing either way: a `D .helmsman/upgrade.yaml` left in
the tree commits the deletion of the operator's own record.

Delete the one named file, never the directory. `rm -rf` under a deployed chart dir is
prohibited and `guard-deployed-dirs.sh` denies it in every posture, subdirectories included, and
both paths above stay relative to the `cd` — a `<chartDir>`-prefixed path after that `cd`
resolves to `<chartDir>/<chartDir>/…`, which does not exist, so the removal exits 0 and leaves
the summary in place.

To review what changed before committing:

  cd <chartDir>
  git diff
  git status

Once satisfied, commit:

  cd <chartDir>
  git add -A
  git commit -m "chore: upgrade <chart-name> to <chartVersion> (app <appVersion>)"
```

### Step 7 — Post-Update: End-of-Run Recheck, Then Profile Stamp

Only after ALL previous steps succeeded, re-verify on disk before recording anything:

1. **Recheck** — `TARGET_DIR/Chart.yaml` shows the target `version`/`appVersion`; the deployed
   values file exists; validation ran. If any recheck fails → report `result: blocked`, do NOT
   stamp anything (a partial run must never look completed).
2. **Profile repoint** (sibling-dir only, listed in the approved plan):
   `environments.<env>.chartDir` → `NEW_DIR`. This exact field only.
3. **State stamp** (all strategies, listed in the approved plan):
   `upgradeState.environments.<env>` → `version: <target>`, `status: upgraded`,
   `upgradedAt: <today>`, `adoptedFeatures: [<keys from feature-review, if any>]`.
   Never stamp mid-run or on partial completion. **Skipped entirely in the headless platform
   posture** — the generated profile is not part of the uploaded tree, so there is nothing here
   for a stamp to reach.

### Step 7.4 — Upgrade summary

Write `<TARGET_DIR>/.helmsman/upgrade.yaml` — one machine-readable record of this upgrade,
living inside the deployed chart directory so it travels with the chart into the operator's
own repository. Unlike the profile stamp it is not the conductor's bookkeeping: it is what the
NEXT run reads before it re-derives anything, and for git-sync the patch lists turn "Computing
the patch list" from an interrogation into a pre-populated proposal.

Same gate as the stamp: only after the Step 7 recheck passed. On `result: blocked` or
`mismatch`, write nothing. **Skipped entirely in the headless platform posture** — there the
platform's own `analysis_artifacts` hold these facts and writing into the operator's production
repo is not this skill's decision to make.

Flat YAML, no comments, rewritten in full each upgrade — git holds the history:

```yaml
schemaVersion: 1
chart: <chart.name>
environment: <env>
strategy: git-sync                # backup-replace | sibling-dir | git-sync
upgradedAt: "YYYY-MM-DD"
from: { chartVersion: <old>, appVersion: <old> }
to:   { chartVersion: <new>, appVersion: <new> }
valuesFile: <deployed values name written, or "" when none was>
validation: <validate.sh verdict token, verbatim>
adoptedFeatures: []
patchesCarried:                   # git-sync only; [] for the other strategies
  - { file: templates/x.yaml, action: merged, note: <short reason> }
patchesDropped:
  - { file: templates/y.yaml, reason: upstreamed }
filesPreservedCount: 0
filesDeletedCount: 0
filesAddedCount: 0
```

- **Counts, not lists, for the three file sets.** The full lists stay in the report; this file
  exists so the next run can START, not so it can re-read the last one. `patchesCarried` /
  `patchesDropped` are the exception — they are the input the next git-sync run genuinely needs.
- `validation` carries the script's own verdict token verbatim, never "effective PASS".
- Empty lists are `[]`, never omitted — an absent list reads as "nothing looked".
- **`patchesCarried` / `patchesDropped` are block-style, one `- ` item per line**, exactly as
  the template shows. `state-scan.sh`'s `summary_list_count` counts those `- ` lines, so a
  flow-style `patchesCarried: [{file: a}, {file: b}]` scans as zero and under-reports the one
  field this file exists to carry forward.
- `.helmsman` is a fixed exclude in Step 3a's `EXCL` and Step 3a-fallback's `keep_path()`, so a
  later sync never deletes it. `helm package` will include the directory; an operator who minds
  adds one `.helmsman/` line to the chart's `.helmignore` (`helm lint`/`helm template` are
  unaffected — nothing outside `templates/` renders).

## Report

For git-sync, end the report with four lists, exactly these keys — a caller (a conductor, or the
helmsman platform's executor main thread in the headless posture) copies them verbatim into
`result.json` `data.chart_body` with no re-derivation:

```
files_preserved:
  - <chart-dir-relative path>       # from Step 3a's before/after diff — everything excluded that existed
files_deleted:
  - <chart-dir-relative path>       # comm -23 before.txt after.txt
patches_carried:
  - file: <path>
    action: merged                  # merged | kept-local-addition | merged-into-renamed | deleted
    output_file: <path>             # present only when it differs from file
    note: <short reason>
patches_dropped:
  - file: <path>
    reason: upstreamed              # upstreamed | conflict | removed-upstream | upstream-added-same-path | chart-yaml-version | merge-error
```

Empty lists are `[]`, never omitted — an absent list reads as "nothing looked", not "nothing
found". For backup-replace and sibling-dir, omit this section entirely; those strategies carry no
patch list.

## Outputs

| Output              | Description                                                   |
| ------------------- | ------------------------------------------------------------- |
| Updated chart dir   | backup-replace/git-sync: `<chartDir>` holds the new chart; sibling-dir: `<new_dir>` created next to the untouched old dir |
| Backup              | backup-replace: `<backup_dir>`; sibling-dir: the untouched old `<chartDir>`; git-sync: git history |
| Values file         | Copied into the target dir as `<deployed values name>` — skipped in the headless platform posture (already canonical) |
| Local patches       | git-sync only: carried forward by merge or reported dropped — see Report above |
| Profile updates     | sibling-dir: `chartDir` repoint; all strategies: `upgradeState` stamp — only after the Step 7 recheck, only the fields in the approved plan; skipped entirely in the headless platform posture |
| Upgrade summary     | `<chartDir>/.helmsman/upgrade.yaml` — machine-readable record of this upgrade (Step 7.4); written only after the Step 7 recheck; skipped entirely in the headless platform posture |
| Rollback procedure  | Per-strategy block (Step 6) included in the report            |

## Error Handling

| Situation                         | Action                                                                      |
| --------------------------------- | --------------------------------------------------------------------------- |
| Pre-flight check fails            | Stop immediately (`result: blocked`); report which check failed and how to fix it |
| Backup directory already exists   | Stop; the user resolves (rename or remove the existing backup)              |
| Sibling target dir already exists | Stop; a previous run may have created it — the user inspects before retry   |
| No valid approval-ledger pair, and no headless platform posture | Do not mutate anything; return the plan (Phase A) only |
| Workspace no longer matches plan  | `result: mismatch`; zero writes; a fresh Phase A plan is needed             |
| Copy fails (disk space, perms)    | Remove partial `TEMP_CHART`/`NEW_DIR`; report error; old dir/backup intact — user can restore |
| `helm dependency update` fails    | Remove the partial `NEW_DIR`; report error; old dir untouched               |
| Verification/recheck shows wrong version | Report mismatch; provide rollback instructions; do NOT stamp upgradeState |
| chartDir is a dirty git repo      | Warn in STATUS; suggest `git stash`/`git commit`. Do NOT abort automatically — the user decides |
| rsync not available (git-sync)    | Warn, not fail — use Step 3a-fallback (per-file sync)                       |
| rsync partial failure             | Report error; `.git/` is intact — user can `git checkout .` to revert       |
| A local patch merge has conflicts you cannot resolve unambiguously | Drop it, reason `conflict` — never guess; the diff goes in the report for a human |
| A patched file was removed upstream with no successor | Drop it, reason `removed-upstream` — see Step 3a-successor |
| A carried file turns out identical to pristine target | Move it to `patches_dropped`, reason `upstreamed` — the change is already in the new version |

## Deployment Order

Per the profile's `deploymentOrder`, always follow the defined sequence. Typically:

1. **Update lower environment first** — run this skill for the first environment in the list
2. **Validate** — run `helm-validate`, then deploy to the cluster and verify
3. **Update next environment** — only after the previous environment is validated
4. **Repeat** until all environments are upgraded

Never skip ahead in the deployment order.
