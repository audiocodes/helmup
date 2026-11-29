---
name: helm-feature-analyze
description: Analyze a new Helm chart version's ADDITIVE changes and score their relevance to the current deployment. Combines diff-based key discovery with upstream release notes to produce a tiered feature recommendation report. Read-only — never modifies files.
---

# Skill: helm-feature-analyze

## Purpose

Identify genuinely new capabilities in the target chart version that are relevant to the user's
deployment. This is a **read-only** skill. It never creates, modifies, or deletes any file.

## Configuration

Before running, the agent must have already read the active profile from
`.claude/profiles/<chart>.yaml` to obtain:

| Profile Field                        | Used For                                                       |
| ------------------------------------ | -------------------------------------------------------------- |
| `upstream.helmRepoName`              | Fetch upstream values via `helm show values`                   |
| `upstream.helmRepoUrl`               | Register or update the helm repo                               |
| `upstream.repoUrl`                   | Git fallback — fetch release notes, changelog, git log         |
| `upstream.releaseNotesUrl`           | Direct URL for changelog / release notes (optional)            |
| `extraction.dir` + `extraction.namePattern` | Locate the extracted chart under `upgrade/`              |
| `valuesFile.searchLocations`         | Locate the migrated values file produced by `@helm-prepare`    |
| `valuesFile.pattern`                 | Values file naming pattern                                     |
| `environments.*`                     | Per-environment deployed chart dirs                            |
| `deploymentOrder`                    | Which environments to analyze                                  |

## Inputs

| Parameter              | Required | Description                                                            |
| ---------------------- | -------- | ---------------------------------------------------------------------- |
| Extracted chart path   | Yes      | `upgrade/<chart>-<version>/` — output of `helm-chart-extract`         |
| Migrated values file   | Yes      | Output of `helm-values-migrate` for the target environment             |
| Current chart version  | Yes      | Deployed chart version (from profile or `Chart.yaml`)                  |
| Target chart version   | Yes      | The version being upgraded to                                          |

## Security

**Read-only.** All operations are file reads, `diff`, `helm show`, and web fetches. No files are
created, modified, or deleted. Outbound HTTP (read-only GETs): `upstream.releaseNotesUrl`, GitHub
releases pages / CHANGELOG.md derived from `upstream.repoUrl` (Step 3), and helm-repo index queries
(`helm show values`, Step 1). Only the chart name/version and target tag appear in request URLs or
paths; no credentials are sent.

## Workflow

### Step 1 — Collect ADDITIVE changes

Use the fastest available source for the new upstream default values:

**Helm-first (preferred)** — when the profile has `upstream.helmRepoName`:

```bash
# Ensure the repo is registered (update at most once per invocation per alias)
helm repo list | grep -q "<helmRepoName>" || helm repo add <helmRepoName> <helmRepoUrl>
helm repo update <helmRepoName>   # skip if already updated earlier in this invocation

# Fetch default values for both versions into a secure temp directory
_tmpdir=$(mktemp -d "./upgrade/.tmp-feature-analyze-XXXXXX")
trap 'rm -rf "$_tmpdir"' EXIT INT TERM

helm show values <helmRepoName>/<chartName> --version <currentChartVersion> > "$_tmpdir/values-old.yaml"
helm show values <helmRepoName>/<chartName> --version <targetChartVersion>  > "$_tmpdir/values-new.yaml"

diff "$_tmpdir/values-old.yaml" "$_tmpdir/values-new.yaml"
```

**Extracted-chart fallback** — when the extracted chart is already on disk:

```bash
diff "${DEPLOYED_CHART_DIR}/values.yaml" "${EXTRACTED_CHART_DIR}/values.yaml"
```

From the diff output, collect every hunk tagged `+` (present in new, absent in old):
- New top-level keys
- New nested keys under existing sections
- New sub-sections (blocks) added under an existing key

Ignore lines that are only whitespace or comment changes (`# …`).

#### Also check for new template capabilities

```bash
# New template files or directories in the extracted chart not present in the deployed chart
diff <(ls -1 "${EXTRACTED}/templates/" | sort) \
     <(ls -1 "${DEPLOYED}/templates/"  | sort) \
  | grep '^<' | sed 's/^< /NEW TEMPLATE DIR: /'
```

For each new template directory, list its files — this surfaces new optional components
(e.g., a new `notifications/` block) that values keys may enable.

### Step 2 — Score relevance against the user's values

Read the migrated values file (output of `@helm-prepare`) and the current deployed values file.

For every new key/section discovered in Step 1, determine its **relevance tier**:

| Tier | Condition | Example |
|------|-----------|---------|
| **HIGH** | The user's values file already configures the parent section — the new key extends something already in use | User has `ingress.enabled: true`; new version adds `ingress.pathType` |
| **MEDIUM** | The new key improves reliability, performance, or security for any deployment (not component-specific) | New `podDisruptionBudget`, `topologySpreadConstraints`, `resources.limits` |
| **LOW** | The new key belongs to a component or sub-chart the user has not enabled | New `notifications.enabled` when user has no `notifications:` block |

```bash
# Pseudo-logic for each new key <K>:
# 1. Extract parent section from <K> (e.g., "ingress" from "ingress.pathType")
# 2. Check if parent section appears in the migrated values file
grep -q "^<parentSection>:" "${MIGRATED_VALUES_FILE}" && echo "HIGH" || echo "check_medium"
# 3. If not HIGH, check keyword list for MEDIUM signals
# Keywords: podDisruptionBudget, topologySpreadConstraints, resources, securityContext,
#           networkPolicy, serviceMonitor, priorityClassName, terminationGracePeriodSeconds,
#           revisionHistoryLimit, readinessProbe, livenessProbe, startupProbe
# 4. Otherwise LOW
```

### Step 3 — Fetch upstream release notes

Try sources in order; stop at the first that returns useful content:

1. **Profile release notes URL** — if `upstream.releaseNotesUrl` is set, fetch it:
   ```
   web fetch: <upstream.releaseNotesUrl>
   ```

2. **GitHub releases page** — derive from `upstream.repoUrl`:
   ```
   web fetch: https://github.com/<org>/<repo>/releases/tag/<targetTag>
   ```
   Fallback to `https://github.com/<org>/<repo>/releases` if the direct tag URL fails.

3. **CHANGELOG.md in upstream repo** — if a local clone is available:
   ```bash
   git -C "${UPSTREAM_CLONE}" show "<targetTag>:CHANGELOG.md" 2>/dev/null | head -200
   ```

4. **Git log between versions**:
   ```bash
   git -C "${UPSTREAM_CLONE}" log --oneline "<currentTag>".."<targetTag>" 2>/dev/null | head -50
   ```

For each new feature discovered in Step 1, scan the fetched release notes for a matching
description. Attach a 1-2 sentence human-readable explanation to the recommendation entry.
If no match is found for a key, derive the explanation from the key name and default value only.

### Step 4 — Build the recommendation report

For each new key/section, construct a recommendation entry:

```
Feature:     <dot-notation path>   (e.g., ingress.pathType)
Relevance:   HIGH | MEDIUM | LOW
Description: <1-2 sentence explanation>
New default: <upstream default value>
Suggested:   <recommended value for this deployment, or "keep default">
```

Sort entries: HIGH first, then MEDIUM, then LOW.

### Step 5 — Present the report

Output the structured report in this format:

```
=== Feature Recommendation Report ===
Chart:   <chartName>
Version: <currentVersion> → <targetVersion>

--- HIGH Relevance (recommended to adopt) ---
  F1. ingress.pathType
     What: Helm chart now supports explicit pathType on Ingress resources.
     Default: "Prefix"
     Suggested: "Prefix"  (matches current behavior — safe to add explicitly)

--- MEDIUM Relevance (consider for reliability / security) ---
  F2. podDisruptionBudget.enabled
     What: Adds a PodDisruptionBudget to protect against simultaneous evictions.
     Default: false
     Suggested: true  (recommended for production workloads)

--- LOW Relevance (not currently in use — skip unless needed) ---
  F3. notifications.enabled
     What: New notifications controller sub-chart.
     Default: false
     Suggested: skip

---
Total: <n> HIGH, <n> MEDIUM, <n> LOW
```

Assign each feature a stable ID (`F1`, `F2`, … in tier order — keep IDs stable across
invocations). The adoption prompt is returned as data in the agent's `## QUESTIONS` envelope
block (never asked-and-waited):
> "Which features would you like to adopt?
> Options: **all-high** | **all-high-and-medium** | **pick <IDs>** | **none**"

## Outputs

The COMPLETE recommendation report, embedded verbatim in the agent's final-response `## REPORT`
block — in-memory-only reports are lost when sub-agent output collapses; never reference earlier
output. No files are written by this skill; the conductor renders or saves the report.

## Error Handling

| Situation | Action |
|-----------|--------|
| No ADDITIVE changes found | Report "No new features detected in this version bump." and exit cleanly |
| `helm show values` fails for one version | Fall back to extracted chart diff; note in report |
| Release notes URL unreachable | Skip release notes enrichment; note in report; continue with key-name descriptions |
| Migrated values file not found | Stop and instruct the user to run `@helm-prepare` first |
| Extracted chart not found | Stop and instruct the user to run `@helm-prepare` first |
