---
name: helm-profile-create
description: Create a new helm-upgrade profile for a Helm chart. Inspects the upstream chart repository to auto-detect metadata, then interactively gathers environment-specific details from the user. Generates a ready-to-use profile YAML.
---

# Skill: helm-profile-create

## Purpose

Create a new profile configuration file for the helm-upgrade pipeline. Profiles are the single source of truth that makes all helm-upgrade skills work with a specific chart — without one, the pipeline cannot operate.

This skill combines **automated inspection** (script) with **interactive gathering** (agent questions) to produce a complete profile with minimal user effort.

This is a **write** skill — it creates a new profile file but does not modify deployed chart directories.

## Outputs

A new profile file at `.claude/profiles/<chart-name>.yaml` that follows the schema defined in `.claude/skills/shared/config-schema.yaml`.

## Prerequisites

- Git CLI on PATH.
- For OCI sources: Helm CLI on PATH.
- The user must know: which chart they want to profile, what environments they deploy to, and environment-specific details (domains, release names, chart directory locations).

## Security

**Write — creates one new file only.** Writes to `.claude/profiles/<chart-name>.yaml`. Never modifies existing profiles, charts, or any other files. If a profile already exists for the chart name, the agent must ask before overwriting.

## Workflow

**CRITICAL RULE**: This workflow MUST end with a profile file written to `.claude/profiles/<chart-name>.yaml`. If the agent conversation ends without this file on disk, the workflow has FAILED. Use sensible defaults for any unanswered optional questions rather than leaving the profile unwritten.

### Step 1 — Determine the Source

Ask the user how the upstream chart is sourced. Four options:

| Source Type | Input Required | Flag | When to Use |
| --- | --- | --- | --- |
| Helm repository | Helm repo URL + chart name | `--helm-repo` + `--chart-name` | **Preferred** for public charts |
| OCI registry | OCI URL + chart name | `--oci` + `--chart-name` | OCI-only charts |
| Git repository | Clone URL | `--repo-url` | When chart is not in a helm repo |
| Already cloned | Local path | `--repo-path` | Local development |

If the user provides a URL directly (e.g., as the `/create-profile` argument), detect the type:
- Starts with `oci://` → OCI mode
- Is a known Helm repo URL (e.g., `https://*.github.io/*`, `https://charts.*`) → Helm repo mode
- Ends with `.git` or is a github/gitlab URL → Git mode
- Is a local path → Repo-path mode

**Preference**: Always prefer `--helm-repo` over `--repo-url` when the chart is published to a Helm repository. This avoids slow git clones.

### Step 2 — Run the Inspection Script

Run `.claude/skills/helm-profile-create/scripts/inspect-chart.sh` from the workspace root to auto-detect chart metadata:

```bash
# Helm repository (preferred)
.claude/skills/helm-profile-create/scripts/inspect-chart.sh \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name>

# Git repository
.claude/skills/helm-profile-create/scripts/inspect-chart.sh \
  --repo-url https://github.com/<org>/<helm-repo>.git \
  --chart-name <chart-name>

# OCI registry
.claude/skills/helm-profile-create/scripts/inspect-chart.sh \
  --oci oci://ghcr.io/<org>/<helm-repo> \
  --chart-name <chart-name>

# Already cloned
.claude/skills/helm-profile-create/scripts/inspect-chart.sh \
  --repo-path ./upgrade/<helm-repo> \
  --chart-subpath charts/<chart-name>
```

If the repository contains **multiple charts** (the script returns `"multipleChartsFound": true`), present the list to the user and ask them to pick one. Then re-run the script with `--chart-subpath` or `--chart-name`.

### Step 2.5 — Deprecation Check (MANDATORY)

After the inspection script completes, the agent **MUST** check the `"deprecated"` field in the JSON output before proceeding.

**If `"deprecated": true`:**

1. **Present a prominent warning** to the user — do NOT bury it or skip it:

   ```
   ⚠️  CHART DEPRECATED
   The upstream chart '<chart-name>' is marked as DEPRECATED.
   Proceeding with an upgrade of a deprecated chart carries risk —
   it may stop receiving security patches or be removed entirely.
   ```

2. **Ask the user two things** (combined in a single interaction — do NOT split across messages):

   - **Continue?** "Do you want to continue creating the profile for this deprecated chart?" (default: yes — proceed)
   - **Alternative chart for comparison?** "Do you want to provide an alternative chart name, Helm repo URL, or Git repo URL to use for diffing/comparing during upgrades?" (default: no — skip)

   Use the AskUserQuestion tool to collect both answers at once.

3. **If the user declines to continue** → abort gracefully. The profile is not written.

4. **If the user provides an alternative chart** → record it and include it as `upstream.comparisonChart` in the generated profile (Step 4). Accept any combination of: chart name, Helm repo URL, OCI URL, or Git repo URL.

5. **If the user does NOT provide an alternative** → proceed normally to Step 3. Do **NOT** search for successor charts automatically — no discover scripts, no repo scans, no ArtifactHub lookups.

6. Always set `chart.deprecated: true` in the generated profile (Step 4) so downstream skills can surface warnings.

**If `"deprecated": false` or the field is absent:** proceed normally to Step 3.

### Step 3 — Present Results and Gather All Input (single interaction)

After the inspection script completes, present the auto-detected metadata AND ask all environment/migration questions in **one combined interaction**. This is a single agent turn — do NOT split it across multiple messages.

Show the inspection results:

```
Inspection results:

  Chart name:     <chart-name>
  Description:    A Helm chart for <App Name>
  Repo URL:       https://github.com/<org>/<helm-repo>.git
  Chart subpath:  charts/<chart-name>
  Tag prefix:     <chart-name>-
  Latest version: X.Y.Z (app vX.Y.Z)

  Detected image tag paths: global.image.tag   (as the UPSTREAM chart declares them)
  Dependencies: redis-ha (bitnami)
```

Then immediately ask the environment and migration questions. Use the AskUserQuestion tool to collect structured input, or present all questions together and accept the answers in one response:

**Environment questions:**
1. What environments do you have? (e.g., test, staging, prod — or just one)
2. For each environment: chart directory path, Helm release name, domain (optional)
3. Upgrade order? (e.g., test first, then prod)
4. How is the deployed dir updated on an upgrade? → `backup.strategy`:
   - in-place backup+replace (default)
   - a NEW version-suffixed sibling dir per version, old dir kept (→ `sibling-dir` +
     `backup.dirPattern`; auto-suggest this when the chartDir name ends in a version suffix,
     e.g. `charts/<chart>-test-9.5.11`)
   - the chartDir is a git repo (auto-detected → `git-sync`)
5. Thin-wrapper repos: what filename does the deployed values file use? → `valuesFile.deployedName`
   (usually `values.yaml`; auto-suggest when the deployed Chart.yaml has a `dependencies:` block)

**Migration questions (with proposed defaults):**
6. Here are the proposed migration rules based on inspection — adjust or accept:
   - R1: `set` image tag to `{appVersion}` (auto-detected — path rooted and verified in Step 3.6;
     omitted entirely when the deployed values file pins no tag)
   - R-last: `add-upstream-stubs` (always)
7. Any `preserve` paths? (values customized per-environment to keep during upgrades) —
   these become `preserve` migration RULES. Never write the string `preserve` as an
   `environments.<env>.overrides` value: `overrides` holds REAL data used by
   `{env.overrides.*}` substitution.
8. Any `remove` paths? (deprecated keys to clean up)

#### Sensible Defaults (when user skips or gives minimal answers)

If the user confirms the inspection results without providing environment details, apply these defaults:

| Field | Default | Rationale |
| --- | --- | --- |
| Environments | Single `prod` environment | Most common setup |
| `chartDir` | `.` (workspace root) | Chart lives at repo root |
| `releaseName` | `<chart-name>` (e.g., `my-app`) | Matches chart name |
| `domain` | *(empty)* | Optional field |
| `deploymentOrder` | `[prod]` | Single environment |
| Migration rules | R1 (set image tag, only if the deployed values already pin one) + R-last (add-upstream-stubs) | Standard rules; see Step 3.6 for the path |

**The agent MUST proceed to Step 4 even if the user only says "yes" or "looks good" — use the defaults above and generate the profile.**

### Step 3.5 — Classify the Chart Layout (`chart.layout`)

Runs after Step 3, because it inspects the deployed `chartDir` the user just named. It records
whether a `Chart.yaml` version bump on this deployment asserts anything — the single fact that
decides whether a values migration may touch `Chart.yaml` at all.

For the first environment in `deploymentOrder`:

```bash
CHART_DIR="<environments.<env>.chartDir>"
CHART_NAME="<chart.name>"        # the UPSTREAM chart name

# Is the upstream chart a dependency of this chart?
grep -A 2 '^dependencies:' "${CHART_DIR}/Chart.yaml" 2>/dev/null | grep -c "name: ${CHART_NAME}"

# Does the chart dir carry the upstream's own templates?
ls -1 "${CHART_DIR}/templates" 2>/dev/null | head -3

# What name does the deployed Chart.yaml declare?
grep '^name:' "${CHART_DIR}/Chart.yaml" 2>/dev/null
```

Decide in this order — the dependency test comes first, because a vendored chart usually declares
dependencies too (a fat `kube-prometheus-stack` depends on grafana, kube-state-metrics and more).
The question is never "does it have dependencies" but "is the **upstream** chart one of them":

1. The upstream chart appears in `dependencies[]` → `layout: thin-wrapper`.
2. Otherwise, deployed `Chart.yaml` `name:` equals `chart.name` **and** `templates/` is non-empty →
   `layout: fat`.
3. Anything else (renamed chart, no `templates/`, unreadable `Chart.yaml`) → **omit the field**.
   Consumers read absent as `fat`, which is the safe direction.

Do not ask the user to choose this — it is a property of the files, and a wrong answer is worse than
an absent one. State the verdict in the profile summary with its reason, e.g.
`chart.layout: fat (Chart.yaml declares kube-prometheus-stack and templates/ holds 194 files)`.

**What it is for.** For a `fat` chart, `Chart.yaml`'s `version` is the upstream chart's own version
and asserts what `templates/` contains, so it can only move when the vendored body moves with it
(`helm-chart-update`'s job, not values migration's). A bump without that refresh renders
target-version values against previous-version templates — it passes `helm lint` and `helm template`,
so no validation step catches it, and what breaks is per-resource and later: an image tag that moved
in values reaching RBAC that lives in a template that did not.


### Step 3.6 — Root the image-tag rule, and prove the path exists

Inspection reports image-tag paths **as the upstream chart declares them** (`global.image.tag`) —
that is where the upstream's own `values.yaml` carries them. The operator's file is a different
document: for `layout: thin-wrapper` helm requires a subchart's values to nest under the subchart's
own name, so the real path is `<chart.name>.global.image.tag`.

Emitting the un-rooted path fails twice, and the two compound:

* the real pin is never maintained, so the upgrade bumps `Chart.yaml` and leaves the application
  image at the deployed version — new chart templates, old image, under a commit saying "upgrade";
* `set` **creates a path that does not exist** (see `helm-values-migrate` SKILL.md), so it also
  writes a top-level `global.image.tag` that helm never reads — a dead key beside a stale pin.

Root it against the layout from Step 3.5, then verify it against the real file:

```bash
VALUES_FILE="<deployed values file for the first env in deploymentOrder>"
CHART_NAME="<chart.name>"          # the UPSTREAM chart name
DETECTED="global.image.tag"        # from inspection, upstream-relative
LAYOUT="<chart.layout>"            # from Step 3.5

if [ "$LAYOUT" = "thin-wrapper" ]; then
  RULE_PATH="${CHART_NAME}.${DETECTED}"
else
  RULE_PATH="${DETECTED}"
fi
echo "candidate rule path: ${RULE_PATH}"

# Prove the pin is really there before emitting a rule that would otherwise CREATE it.
grep -n "tag:" "$VALUES_FILE"
```

**Emit R1 only when the deployed values file already pins that path with a real value.** The rule
*maintains* a pin; it never invents one. A chart whose owner lets the tag float has no pin to
maintain, and creating one freezes a tag they deliberately left open — a change invisible until it
reaches the cluster.

**The key being present is not enough**, and this is the case that is easy to get wrong:

```yaml
controller:
  image:
    tag: ''          # NOT a pin — the ecosystem's idiom for "inherit"
```

`tag: ''`, `tag: ""`, a bare `tag:` (null) and a `tag:` holding a map or list are all **absent** for
this purpose. argo-cd's real values carry `controller.image.tag: ''` and `commitServer.image.tag: ''`
beside one genuine `global.image.tag` — and `set` overwrites a path that exists, so treating those
as pins would pin three components where the operator pinned one.

An empty candidate must not stop the search either: if `global.image.tag` is `''` and `image.tag`
carries a real value, R1 names `image.tag`.

When no candidate holds a real value, omit R1 and say so in the profile summary, e.g.
`migration.rules: no image-tag rule (values-prod.yaml pins no tag; the chart default is used)`.

The platform's generator applies exactly this test (`workspace.lookupPinnedPath`), and the
write-back refuses the same shapes when it maintains a pin server-side
(`writeback.setScalarIfPresent`). Three places, one rule.

The platform's own profile generator applies exactly this rule
(`internal/workspace.defaultMigrationRules`), so a CLI-authored profile and a generated one name
the same path for the same chart. Keep the two in step.

### Step 4 — Generate and Write the Profile

Assemble the complete profile YAML using:
- Auto-detected values from Step 2
- User-provided or default values from Step 3
- Conventions from the `suggestedProfile` section of the inspection output

The profile must include all sections defined in the schema (`.claude/skills/shared/config-schema.yaml`):
- `chart` — name, display name, `deprecated: true` if Step 2.5 detected deprecation and the user chose to proceed, and `layout` from Step 3.5 (omitted when inconclusive)
- `upstream` — repo type, URL, helmRepoName/helmRepoUrl (if available), local clone path, chart subpath, Chart.yaml path, tag prefix. If the user provided an alternative chart in Step 2.5, include `upstream.comparisonChart` with the provided details (repoType, repoUrl, helmRepoUrl, chartName, description).
- `extraction` — directory and name pattern
- `valuesFile` — pattern, search locations, and `deployedName` when the deployed filename differs (thin wrappers).
  `searchLocations` is a **READ** list (where the migration base is found). A location that equals or
  lies inside a `chartDir` is **legal and common** with `git-sync` repos where `values-<env>.yaml` is
  committed beside the chart — do not "fix" it by removing the entry, it is how the base is found.
  Note in the profile summary that generated drafts will then be redirected to `extraction.dir`.
- `backup` — `strategy` (+ `pattern` for backup-replace / `dirPattern` for sibling-dir)
- `environments` — one entry per environment with chartDir, releaseName, domain, overrides (REAL values only — preservation lives in migration rules)
- `deploymentOrder` — ordered list
- `upgradeState` — initial state block: per env, `version` read from the chartDir's Chart.yaml and `status: pending` ("not upgraded yet"). This block is maintained automatically by the pipeline from then on. When updating an EXISTING profile that lacks `upgradeState` (or any newer schema field), backfill it with disk-derived values without asking — note the backfill in the report.
- `migration.rules` — ordered rule list

**Important**: If the source was `--helm-repo` or the chart is known to be published in a Helm repository, always populate `upstream.helmRepoName` and `upstream.helmRepoUrl` in the profile.

#### Template Variable Conventions

Use these standard patterns (from the inspection `suggestedProfile`):

| Field | Pattern | Example |
| --- | --- | --- |
| `extraction.namePattern` | `<chart-name>-{chartVersion}` | `<chart-name>-X.Y.Z` |
| `valuesFile.pattern` | `new-values-{env}-v{appVersion}.yaml` | `new-values-test-vX.Y.Z.yaml` |
| `valuesFile.deployedName` | `values.yaml` (thin wrappers) | `values.yaml` |
| `backup.pattern` | `<chart-name>-{env}-backup-{chartVersion}` (backup-replace; resolved against chartDir's PARENT) | `<chart-name>-test-backup-X.Y.Z` |
| `backup.dirPattern` | `<chart-name>-{env}-{chartVersion}` (sibling-dir) | `<chart-name>-test-X.Y.Z` |
| `upstream.localClone` | `upgrade/<chart-name>` or `upgrade/<repo-name>` | `upgrade/<helm-repo>` |

#### Write procedure

1. Present the complete profile YAML for user review
2. Run `mkdir -p .claude/profiles` to ensure the directory exists
3. Write the file to `.claude/profiles/<chart-name>.yaml`
4. If the file already exists, ask the user to confirm overwrite
5. Verify the file was written by checking it exists on disk (`ls -la .claude/profiles/<chart-name>.yaml`)

After writing, confirm success:

```
Profile created: .claude/profiles/<chart-name>.yaml

You can now use all helm-upgrade skills with this chart:
  - @helm-scout            Check for available upgrades
  - @helm-upgrade          Full upgrade pipeline

To customize the profile later, edit it directly — the schema is documented in:
  .claude/skills/shared/config-schema.yaml
```

## Error Handling

| Situation | Action |
| --- | --- |
| Clone fails | Report the error. Suggest checking URL, network, or authentication |
| Multiple charts found | Present list and ask user to pick one |
| No Chart.yaml found | Report error. The subpath may be wrong or the repo may not contain Helm charts |
| Profile already exists | Ask user to confirm overwrite. Show diff if possible |
| User skips optional fields | Use sensible defaults from the table in Step 3. The profile MUST still be written. |
| User says only "yes" / "looks good" | Apply all defaults and proceed to generate + write the profile immediately. Do NOT ask more questions. |
| Agent conversation is ending without profile written | This is a **FAILURE**. Before ending, use all defaults and write the profile. A conversation that ends without `.claude/profiles/<chart-name>.yaml` on disk has failed its primary objective. |
| OCI tag listing unavailable | Note in output. User can manually check the registry for available versions |

## Reference

- **Profile schema:** `.claude/skills/shared/config-schema.yaml`
- **Example profile:** `.claude/profiles/<chart-name>.yaml`
- **Inspection script:** `.claude/skills/helm-profile-create/scripts/inspect-chart.sh`
