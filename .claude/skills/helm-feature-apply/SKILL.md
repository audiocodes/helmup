---
name: helm-feature-apply
description: Apply user-approved new features to an existing migrated values file. Inserts new keys from the target chart version, runs validation and cross-check to confirm correctness, and produces a changelog. Writes only to the migrated values file (plus removed transient backup/staging siblings) — no other file persists past the run.
---

# Skill: helm-feature-apply

## Purpose

Apply a set of user-approved feature keys from the target chart version into the already-migrated
values file produced by `@helm-prepare`. After insertion, validate the modified file against the
extracted chart and run a migration cross-check to ensure nothing was inadvertently broken.

This skill writes **only to the migrated values file** as its lasting output. Transient sibling
files (`<file>.bak-XXXXXX` backup, `<file>.tmp-XXXXXX` staging — see Steps 3-4) are created during
the run; the temp file is atomically renamed over the target and the backup is removed once
quick-validate passes (kept only for rollback on failure). No other files persist past the run.

## Configuration

Before running, the agent must supply:

| Input | Source |
|-------|--------|
| Migrated values file path | Output of `helm-values-migrate` — the path it actually wrote (the draft-redirect rule may have placed it under `extraction.dir` rather than a `searchLocations` path) |
| Extracted chart path | `upgrade/<chart>-<version>/` — output of `helm-chart-extract` |
| Approved feature list | Selection relayed in the agent's task prompt (or the pending selection file, for a chartDir-resident target) |
| Breaking changes list | Produced during `@helm-prepare` diff phase (or re-read from the saved report) |
| Profile path | `.claude/profiles/<chart>.yaml` |

## Security

Writes exclusively to the migrated values file path supplied by the agent (plus the transient
`.bak-XXXXXX`/`.tmp-XXXXXX` siblings from Steps 3-4, both removed or absorbed by the end of a
successful run). Never touches deployed chart directories, backup paths, or any file outside
`upgrade/` and the values search locations defined in the profile.

The invoking agent has already run the **guarded-target test** on the values file path. When the
target is under `upgrade/`, the selection relayed in the agent's task prompt is the authority — no
approval-ledger pair exists or is needed, on exactly the terms `helm-prepare` writes this same file.
When the target resolves inside a deployed `environments.<env>.chartDir` (legal for `git-sync`
repos), the agent has verified a valid `feature-apply` pair (pending selection file + hash-bound
token). Either way, mid-run user interaction is impossible: every decision must come from the
selection the agent passed in, the pending selection file, the profile, or upstream defaults.

**The comparison is lexical, so it is a claim about the path STRING.** A path can be inside a
`chartDir` by name and outside it on disk, because git stores symlinks. `guard-deployed-dirs.sh`
refuses that in **every** posture, ahead of any token — so no ledger pair makes it writable.
Before writing, check the target and every component from the `chartDir` down to it with `[ -L … ]`
(never `realpath`/`readlink -f`, which would desync your verdict from the hook's). Any link →
report it and stop; a linked path is a repo to fix, not one to route around.

### Platform mode (`feature-apply` task in the helmsman executor)

When the kickoff prompt carries `[FEATURE-APPLY — ADOPT THE AUTHORIZED FEATURES]`, three things
about the paragraphs above change and one does not.

- **There is no guarded target and no ledger.** The workspace is throwaway and contains no
  deployed chart directory, so the lexical containment test has nothing to test and no token
  exists or is needed. Write the values file the prompt names.
- **The selection is the prompt's frozen id list**, resolved by the server against the review's
  own findings before the run started. It is not a recommendation to refine: apply exactly those
  ids, and record every one that did not land in `data.skipped[]` with a reason.
- **The values file is already migrated** to the target version — it is a completed
  `values-migrate`'s output tree, seeded as the working tree. Do not re-derive it and do not
  re-apply migration rules; this skill's insertion is the whole edit.

What does NOT change is Step 1: the conflict gate still runs, and a feature whose parent key is
on the BREAKING list is still skipped rather than applied. Nor does the rule that an explicit
existing value wins — the operator's own setting outranks an adoption unconditionally.

`Chart.yaml` is out of scope here as everywhere else in this skill, and the platform verifies it:
the server compares the uploaded `Chart.yaml` against the seeded migration's byte-for-byte and
fails the run on any difference, because the chart directory is replaced wholesale when the tree
is pushed.

## Workflow

### Step 1 — Safety gate: verify no breaking conflict

Before making any edits, check if any BREAKING change from the `@helm-prepare` diff would
conflict with the features being added.

A **conflict** exists when:
- A BREAKING change removes or renames a key that is the **parent section** of a feature being added
- A BREAKING change changes the type of a field the new feature extends

```bash
# For each approved feature key, check if its parent path appears in the BREAKING list
# Example: approving "ingress.ingressClassName" when "ingress" was flagged as BREAKING
# is a conflict — the entire ingress section changed structure
```

If a conflict is detected for any approved feature:
1. **Skip** that feature — do not apply it.
2. Record it in the changelog under "Skipped (conflict)" with the specific BREAKING change as
   the reason, e.g.:
   > Skipped (conflict): `<path>` — conflicts with BREAKING change `<breaking-item>`;
   > applying it may cause `helm template` errors. Re-approve explicitly to force.
3. Do NOT pause to ask — no user reply can reach this skill mid-run. The user can explicitly
   re-approve a skipped feature in a follow-up `feature-apply` invocation that names it.

### Step 2 — Resolve each feature's value

For every approved feature:

1. **User-specified value** — if the user provided an explicit value during selection, use it.
2. **"Use default"** — pull the default from the extracted chart's `values.yaml`:
   ```bash
   # Extract the default value for the key from the upstream values
   grep -A5 "^<topLevelKey>:" "${EXTRACTED_CHART}/values.yaml"
   ```
   Record each resolved default in the changelog — it is reviewed by the user afterwards via the
   final diff (no mid-run confirmation; values come from the approved pending selection or
   upstream defaults only).

3. **Nested keys** — when the key is nested (e.g., `ingress.pathType`), read the full parent block
   from the upstream `values.yaml` to understand context. Insert only the specific key, not the
   entire parent block (which already exists in the migrated values file).

### Step 3 — Insert into the migrated values file

Before the first insertion, create the on-disk backup used for diffing and rollback:
```bash
BACKUP_FILE=$(mktemp "${MIGRATED_VALUES_FILE}.bak-XXXXXX")
cp "${MIGRATED_VALUES_FILE}" "${BACKUP_FILE}"
```

For each approved feature, in order:

```bash
# Strategy: use the agent's edit capability (not sed/awk) to insert YAML keys.
# This preserves comments, indentation, and surrounding structure.
```

Rules for insertion:
- **New top-level key**: append at the end of the file, preceded by a blank line. Add an inline
  comment ONLY if the upstream chart's `values.yaml` has a comment above that key (carry it as-is)
  or if this is a major breaking change requiring brief explanation (≤60 chars). For routine
  feature adoptions, do NOT add attribution comments.
- **New nested key under an existing section**: locate the parent section's closing line and insert
  the key immediately before it, preserving indentation level. No attribution comment.
- **A feature whose value equals the target chart default changes nothing**: do not write it, and
  never add a comment for it. Carried upstream comments never include `# @schema` or helm-docs tag
  lines (`# @default`, `# @notationType`, `# @ignored`, `# @section`, `# @raw`).
- **New sub-block (multi-key section)**: insert as a YAML block after the last key in the parent
  section, or at end-of-file if the parent section doesn't exist. Carry over any upstream chart
  comments that accompanied the block.
- Never add duplicate keys — if the key already exists (e.g., it was added by the migration rules),
  skip it and note it in the changelog.
- **File structure stability**: never reorder existing sections or shift existing lines. Insert at
  the logical position without reformatting surrounding content.

After all insertions, produce the unified diff for the agent's `## DRAFT DIFF` envelope block:
```bash
diff -u "${BACKUP_FILE}" "${MIGRATED_VALUES_FILE}"
```
Do NOT pause for a mid-run "apply? (yes/no)" — approval already arrived as the ledger pair; the
user reviews the diff after the run.

### Step 4 — Write the file

Apply the edits using an **on-disk atomic write** pattern to guard against agent crashes or
interruptions (the backup from Step 3 remains until quick-validate passes):

```bash
# 1. Write edits to a temp file alongside the target (same filesystem for atomic mv)
TEMP_OUT=$(mktemp "${MIGRATED_VALUES_FILE}.tmp-XXXXXX")
# ... apply edits to TEMP_OUT (copy original + insert new keys) ...

# 2. Atomically replace the values file
mv "${TEMP_OUT}" "${MIGRATED_VALUES_FILE}"
```

### Step 5 — Quick-validate (syntax only)

Run a lightweight syntax check to catch obvious errors introduced by the insertion:

```bash
helm template "<releaseName>" "${EXTRACTED_CHART_DIR}" \
  --values "${MIGRATED_VALUES_FILE}" \
  --debug 2>&1 | grep -E 'Error|error' | head -20
```

**If quick-validate fails:**
1. Show the error output
2. Restore the values file from the on-disk backup:
   ```bash
   mv "${BACKUP_FILE}" "${MIGRATED_VALUES_FILE}"
   ```
3. Report which features caused the failure
4. Suggest removing the conflicting feature and re-running, or fixing the value manually

**If quick-validate passes:** the file renders, but it has not yet been graded against Safety
Invariant #10. Do that **while `${BACKUP_FILE}` still exists** — that file is the only baseline, and
the `rm -f` below destroys it. Order matters here; run the check first.

1. Grade the insertion, base = the backup, produced = the file Step 4 wrote:
   ```bash
   bash .claude/skills/shared/check-comments.sh \
     --base "${BACKUP_FILE}" \
     --produced "${MIGRATED_VALUES_FILE}" \
     --target-version "<targetVersion>"
   ```
2. Branch on the **exit code**, never on the text:
   - **`0`** — clean. Say so in Step 6's changelog, naming the file graded and the base used.
   - **`3`** — disclose / advisory. **Never blocks.** Reproduce every finding verbatim in Step 6's
     changelog, each marked with its class, and continue. `key-dropped` lands here: the backup is
     this file before the insertion, so a key missing from it after is one the insertion lost.
   - **`4`** — blocking (`keys-reordered`, `reindented` or `value-restyled`). `value-restyled` names
     a key whose value still decodes to what it decoded to before but whose line was rewritten — the
     fingerprint of re-emitting the document instead of splicing the feature into it. Repair the
     insertion and re-run the checker **once**. If the same finding survives, restore the file using the rollback above:
     ```bash
     mv "${BACKUP_FILE}" "${MIGRATED_VALUES_FILE}"
     ```
     then report a **failure** verdict naming the rule, the key path, and the feature insertion that
     caused it. Never report success over it, and never re-run the checker a third time.
   - **`2`** — usage or I/O error. The check did not run: say that in `## STATUS` in those words and
     carry the wrapper's reason. Never report it as a clean check and never swallow it.
3. Only once the checker has cleared (exit `0` or `3`), remove the backup file:
   ```bash
   rm -f "${BACKUP_FILE}"
   ```
4. Proceed to Step 6.

> **NOTE:** Full validation (validate.sh) and cross-check are NOT run here. They are performed
> by `@helm-prepare` during the tail re-run that follows this skill. This avoids duplicating
> validation logic and ensures the full migration rules are re-applied on top of the features.

### Step 6 — Produce changelog

Build a feature-apply changelog to include in the summary report:

```
=== Feature Apply Changelog ===
Chart:   <chartName>
Version: <currentVersion> → <targetVersion>
File:    <migrated values file path>

Changes applied:
  + ingress.pathType = "Prefix"    (HIGH — extended existing ingress config)
  + podDisruptionBudget.enabled = true  (MEDIUM — reliability improvement)

Skipped (already present):
  - global.imageRegistry  (key already existed in migrated values)

Skipped (user declined):
  - notifications.enabled

Quick-validate: PASSED
Full validation: deferred to @helm-prepare re-run
```

## Outputs

| Output | Description |
|--------|-------------|
| Modified migrated values file | Feature keys inserted; quick-validated (full validation deferred to `@helm-prepare` tail re-run) |
| Feature apply changelog | Summary of what was added, skipped, and why |

## Error Handling

| Situation | Action |
|-----------|--------|
| Approved feature key already exists in values | Skip it; add to "already present" list in changelog |
| Conflict with BREAKING change | Skip the feature; record under "Skipped (conflict)" in the changelog; re-approval requires a follow-up `feature-apply` invocation naming it |
| `helm template` fails after insertion | Revert file; report error; suggest removing the specific key |
| `validate.sh` fails | Revert file; show full error; do not proceed |
| Cross-check finds newly unaddressed items | Report them; do not suggest `@helm-update-config` until resolved |
| Migrated values file not found | Stop; direct user to `@helm-prepare` |
| Extracted chart not found | Stop; direct user to `@helm-prepare` |
