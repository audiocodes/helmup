---
name: helm-values-migrate
description: Generate a new environment-specific values file for a Helm chart upgrade. Migrates from previous values using declarative rules from the profile config. Updates image tags, preserves environment overrides, removes deprecated keys, and adds new component stubs.
---

# Skill: helm-values-migrate

## Purpose

Generate a new environment-specific values file for a Helm chart upgrade. Starts from the previous version's values file and applies declarative migration rules defined in the chart's profile config. This is a **write** skill — it creates a new values file and never overwrites an existing one without an approved ledger pair (see Security).

## Configuration

Before running this skill, the agent must read the active profile from `.claude/profiles/<chart>.yaml` to obtain:

| Profile Field                   | Used For                                                          |
| ------------------------------- | ----------------------------------------------------------------- |
| `valuesFile.pattern`            | Naming the output values file                                     |
| `valuesFile.searchLocations`    | Finding the previous values file to use as migration base         |
| `environments.{env}.chartDir`   | Looking for previous values files inside chart dirs               |
| `environments.{env}.domain`     | Substituting `{env.domain}` in rule values                        |
| `environments.{env}.overrides`  | Environment-specific values to preserve                           |
| `migration.rules`               | Declarative rules to apply during migration                       |

## Inputs

| Parameter          | Required | Default | Description                                                       |
| ------------------ | -------- | ------- | ----------------------------------------------------------------- |
| `APP_VERSION`      | Yes      | --      | Target application version with `v` prefix (e.g., `v3.2.6`)      |
| Environment        | Yes      | --      | Environment name, or `all` for every env in `deploymentOrder`     |
| Extracted chart    | Yes      | --      | Path to the extracted upstream chart (for new component stubs)     |
| Diff report        | No       | --      | Output from `helm-chart-diff` (for new component identification)  |

## Prerequisites

- A previous version's values file must exist to use as the migration base. It must be the file
  that carries **this environment's values** — usually a separate overrides file, but legitimately
  the chart's own `values.yaml` when the deployment keeps its values there (common for thin
  wrappers, where it is often the only values file that exists). Step 0 tells the two apart from
  the one thing content cannot: what the caller says about where the base came from.
- The profile's `chart.layout` decides whether `Chart.yaml` may be touched at all — see Step 0.5.
- The extracted chart should exist (for new component stubs and schema validation).
- The diff report from `helm-chart-diff` is recommended (for identifying new components and removed keys).

## Security

**Write — creates new files only.** Writes the generated draft to the directory chosen by the draft-redirect rule in Step 5 (`searchLocations[0]`, or `extraction.dir` when that lies inside a guarded chartDir). Never overwrites an existing values file without an approved `values-draft-overwrite` ledger pair — when the target already exists and wasn't produced by this pipeline run, the output goes to `<name>.draft.yaml` alongside it instead (see Step 5). Never touches chart directories or any file outside the chosen output location.

## Workflow

### Step 0 — Locate the Previous Values File

Search for the most recent values file to use as the migration base. Substitute
`valuesFile.pattern` (with `{env}` resolved) into each `valuesFile.searchLocations` entry, in
profile order. Also glob any `<name>.draft.yaml` and prior generated drafts for the same env, so a
reviewed draft from an earlier stage wins over the deployed base:

```bash
ENV="test"  # or the target environment

# Pattern: valuesFile.pattern with {env} substituted (e.g. values-${ENV}.yaml), searched in
# each valuesFile.searchLocations entry — NOT a hardcoded name. A fixed prefix here silently
# matches nothing for any profile using a different pattern, and the step then "finds no base"
# for a chart whose base is sitting right there.
# Pick the highest-versioned candidate. NOT `sort -V | tail -1`: BSD/macOS sort REJECTS
# -V outright, so that pipeline failed, PREV_VALUES came back empty, and the check below
# reported "no previous values file" for a chart whose base was sitting right there — a
# hard stop wearing a missing-file message. And the prescribed `sort -t. -k1,1nr ...`
# cannot be dropped in directly either: these are PATHS, so the major version is trapped
# in field 1 behind the directory prefix and v9.5.11 would beat v10.2.2. So decorate each
# line with its bare version, sort on that, then strip it back off.
PREV_VALUES=$(
  ls -1 <searchLocation1>/<valuesFile.pattern> <searchLocation1>/<valuesFile.pattern>.draft.yaml \
        <searchLocation2>/<valuesFile.pattern> <searchLocation2>/<valuesFile.pattern>.draft.yaml 2>/dev/null \
  | sed -E 's/^(.*[^0-9])([0-9]+\.[0-9]+\.[0-9]+)(.*)$/\2 \1\2\3/' \
  | sort -t. -k1,1nr -k2,2nr -k3,3nr \
  | head -1 \
  | cut -d' ' -f2-
)

if [[ -z "$PREV_VALUES" ]]; then
  echo "Error: No previous values file found for ${ENV}"
  exit 1
fi

echo "Using base values file: ${PREV_VALUES}"
```

**When the base is the chart's own `values.yaml`, find out WHY before you interpret it.** Two very
different situations produce the same filename, they are indistinguishable by content, and they call
for opposite reports. The caller's warning is the only evidence that separates them — read it, and
`valuesFile.deployedName`, before drawing any conclusion:

1. **It is the file this deployment keeps its values in** (the caller says the *configured* values
   file is the chart's own `values.yaml`). The overrides reached you correctly and there is nothing
   to caveat about them. What you have lost is a **defaults reference**: chart defaults and your
   migration base are now the same document. So do not read `<chartDir>/values.yaml` as chart
   defaults, and do not classify a key as an upstream default because it appears in both — every
   such comparison is wrong in the same direction. When you need real defaults, use the extracted
   target chart under `extraction.dir`, which is a genuinely separate document.
2. **Nothing else was found and this was the fallback** (the caller says the base is the chart's OWN
   `values.yaml`, chart defaults rather than environment overrides). Then it really does hold
   defaults, this environment's overrides were never read, and migrating from it drops every one of
   them silently. Do **not** report "this environment has no customizations" — that is a statement
   about the base you were handed, not about the deployment. Name the file you used and say the real
   overrides may live in a file this run never opened.

If no warning is present and the base is `<chartDir>/values.yaml`, treat it as case 2: assuming the
overrides are absent costs a caveat, while assuming they are present costs a confident false claim.

### Step 0.5 — Classify the Chart Layout (decides whether `Chart.yaml` may move)

Read `chart.layout` from the profile. It answers one question: does bumping `Chart.yaml` assert
anything this migration can back up?

| `chart.layout` | What the chart dir is | What this migration may change |
| --- | --- | --- |
| `thin-wrapper` | The upstream chart is a **dependency**; the upstream version lives in `dependencies[].version` and the body arrives as `charts/*.tgz` | Bump the upstream chart's `dependencies[].version` to the target **and** migrate values — together that is the complete upgrade |
| `fat`, or **absent/unknown** | The chart dir **IS** the upstream chart: `templates/` and `charts/` hold the upstream's own files, so `Chart.yaml`'s `version` asserts what those files contain | Values only. **Do not touch `Chart.yaml`** — not `version`, not `appVersion`, not `dependencies[].version` |

If `chart.layout` is missing, treat the chart as `fat`. Refusing an unbacked bump costs a follow-up;
emitting one costs a broken deployment.

**Why `fat` is a hard stop.** This skill migrates values. Replacing `templates/` and `charts/` with
the target version's files is `helm-chart-update`'s procedure, run by `helm-update-config` — it is
not part of values migration. A `Chart.yaml` bumped without that refresh produces a chart that
renders target-version values against previous-version templates. It passes `helm lint` and
`helm template` (the old templates render fine against the new values), so no validation step
catches it. What breaks is per-resource and later: an image tag that moved in values can reach a
ServiceAccount whose RBAC lives in a template that did not move — e.g. an admission-webhook
certgen image that switched to server-side apply while its ClusterRole still granted only
`get` + `update`, so the hook Job fails `patch` forever.

For a `fat` chart, finish the values migration, then report the vendored body refresh as a required
follow-up. Do not improvise the body refresh here.

**The stop is on `Chart.yaml`, not on the run.** A values-only migration of a fat chart is a
*complete* run of this skill: hand back a **success** verdict whose report names the outstanding
body refresh, and recommend `helm-update-config` — the agent whose procedure performs it. Do not
report `blocked`. In the CLI pipeline that is simply where the next stage is; on the platform it
costs more, because any non-success status is recorded as a `partial` analysis, which makes the
migrated tree unpushable, unusable as a feature review's basis, and a stopped chain. Report the
*state* (`data.chart_body.refreshed: false` in platform mode) rather than a verdict about work that
was never yours; reserve `blocked` for steps you genuinely could not complete.

### Step 1 — Read Environment Config from Profile

Load the environment-specific values from the profile's `environments.<env>` section. These values are used for template substitution in migration rules.

### Step 2 — Apply Migration Rules

Starting from the previous values file, apply the rules defined in `migration.rules` from the profile in order. Each rule is independent and additive.

#### Rule Actions

The profile defines rules using these action types:

##### `set` — Always Set a Value

Unconditionally set a YAML path to a value. Template variables are substituted.

```yaml
- id: R1
  action: set
  path: global.image.tag
  value: "{appVersion}"       # Substituted with the target version
```

The agent should:
1. Find the YAML path in the values content
2. Replace its value with the substituted value
3. If the path doesn't exist, create it

##### `set-if-missing` — Set Only If Not Present

Set a YAML path only if it does not already exist in the base values file.

```yaml
- id: R2
  action: set-if-missing
  path: global.domain
  value: "{env.domain}"       # Substituted from environments.<env>.domain
```

The agent should:
1. Check if the YAML path exists in the base values
2. If missing, add it with the substituted value
3. If present, leave it unchanged

##### `remove` — Delete a Path

Remove a YAML path from the values file.

```yaml
- id: R4
  action: remove
  path: apiVersionOverrides.cloudgoogle
```

The agent should:
1. Find the YAML path
2. Remove it (replace the block with an empty map if it was the only child)

##### `preserve` — Copy Verbatim from Previous

Copy specified paths exactly from the previous values file without modification.

```yaml
- id: R5
  action: preserve
  paths:
    - nameOverride
    - configs.cm.url
    - "configs.cm.accounts.*"
    - configs.cm.dex.config
```

The agent should:
1. For each path, copy the value from the previous values file
2. Do NOT modify these values in any way
3. If a path uses `*` (glob), preserve all matching sub-keys

##### `add-upstream-stubs` — Add Defaults for New Components

For each new top-level key in the upstream chart's `values.yaml` that doesn't exist in the previous values file, add the upstream defaults as a stub.

```yaml
- id: R6
  action: add-upstream-stubs
```

The agent should:
1. Compare top-level keys between the extracted chart's `values.yaml` and the base values
2. For each key present in upstream but absent from the base, extract its defaults
3. Add those defaults to the new values file as-is
4. Do NOT invent configuration — use only what the upstream chart provides

#### Comment Handling

When applying rules, comments in the values file must be handled deliberately:

**These rules are graded, not merely asked for.** Step 6 runs `shared/check-comments.sh` over the
file this skill writes and branches on its exit code: **4** (blocking) on `keys-reordered`,
`reindented` or `value-restyled`, which Safety Invariant #10 states absolutely and which are
decidable from the base and the produced document alone; **3** (disclose / advisory) on
`comment-dropped` and `key-dropped` — #10 *permits* dropping a comment a new version makes
irrelevant, and a `remove` rule legitimately deletes a key, so both must be disclosed and neither may
ever block — and on the two heuristics `comment-too-long` and `comment-stale`; **0** clean; **2** for
a usage or I/O error, which means the check did not run and may never be reported as a clean one. The
grading map lives in Go beside the rule constants (`cmd/commentcheck/main.go`); this section
describes it and never re-derives it.

`value-restyled` is the regeneration fingerprint, and it is what "mutate, do not regenerate" means
here: a key whose value still decodes to exactly what it decoded to before, written differently —
`"1.2.3"` re-emitted as `1.2.3`, a block mapping re-emitted in flow style, a scalar moved onto its
own line. It compares the **code half** of the line only, so updating an inline comment to match a
new value — which the `set` action below prescribes — is never a finding. It fires only where the
value did **not** change; a value a rule changed is out of scope, and a line whose **only** change is
its indentation is `reindented`'s finding rather than a second one here — a line that was also
rewritten can legitimately carry both. It is withheld where the key shares its source line with
another key the draft added, dropped or gave a new value: an authorised `remove` from a flow mapping
like `net: {port: 80, tls: true}` rewrites that whole line however it is done, and the churn is not
the untouched sibling's finding.

`key-dropped` is the "same keys" half: a dotted **mapping** path present in the base and absent from
the draft. It discloses and never blocks, because the checker cannot read `migration.rules` and so
cannot tell an authorised `remove` from a key lost to a re-generation. A whole dropped section is
reported once, by its parent path, not once per key beneath it. Keys **inside a sequence item** —
`env`, `tolerations`, `volumes`, `ingress.hosts` — are not walked at all, so neither this rule nor
`value-restyled` grades them; preserve those by hand, because nothing will tell you that you did not.

##### Per-action comment behavior

- **`preserve`** — copy the entire block INCLUDING surrounding inline and block comments verbatim.
  Same lines, same position, no reformatting.
- **`set`** — update ONLY the value portion. Keep any inline comment on the same line unchanged
  unless it references the old value specifically (e.g., `tag: v2.1.0  # pinned for bug X`). If
  the comment references the old value, update the comment to match — keep it short.
- **`set-if-missing`** — add the key with NO attribution comment. This is a routine addition.
- **`remove`** — if the key has a custom user value:
  - AND removal won't break chart logic → replace the line with a deprecation marker:
    `# deprecated <chartVersion>` (one short line, no verbose explanation)
  - AND removal WOULD break chart logic → skip the removal, surface in the dry-run review as
    "requires migration" so the user can decide
  - If the key has only the default value (no user customization) → remove silently
- **`add-upstream-stubs`** — carry over any comments from the upstream chart's `values.yaml`
  as-is (they are provider-originated). Do NOT add extra attribution comments.
- **Never copy chart annotations** — drop upstream `# @schema …` lines (and any block between two
  bare `# @schema` markers) and helm-docs tags (`# @default`, `# @notationType`, `# @ignored`,
  `# @section`, `# @raw`) from every comment you carry; keep the `# --` description. They feed
  `values.schema.json` and the README generator, not the reader. The checker does not count an
  omitted annotation as a dropped comment. Never edit the chart's own `values.yaml` to remove them.

##### File structure stability

- Change only the specific value/key being acted upon
- Never reorder sections, reformat indentation, or shift existing lines
- Insert new content at the logical position (end of parent section or end of file)
- Preserve blank lines between sections as-is

##### Stale comment detection

Before presenting the dry-run review (Step 3), scan existing comments in the generated output for:
- References to previous version numbers that are being upgraded from
- Descriptions of workarounds for bugs fixed in the target version
- Explanations of deprecated behavior that no longer applies

Flag stale comments in the dry-run output:
```
STALE COMMENTS:
  line N: "# workaround for bug in v2.1" — fixed in target version
  line M: "# deprecated since v2.0" — key being removed
```
List each stale comment under `Notes:` in the draft diff. Do NOT auto-remove — removal/update
happens only via an explicitly approved follow-up edit.

#### Template Variables

The following variables can be used in rule `value` fields:

| Variable             | Source                                | Example                                |
| -------------------- | ------------------------------------- | -------------------------------------- |
| `{appVersion}`       | Target application version            | `v3.2.6`                               |
| `{chartVersion}`     | Target chart version                  | `9.3.5`                                |
| `{env}`              | Current environment name              | `test`                                 |
| `{env.domain}`       | `environments.<env>.domain`           | `test.<app-name>.example.com`          |
| `{env.overrides.*}`  | `environments.<env>.overrides.<key>`  | (any value from overrides map)         |

### Step 3 — Draft Diff

Produce a change preview between the previous values file and the generated content. In
interactive use, show it before writing; in sub-agent use (the normal case), write the file first
(Step 5) and emit this preview plus the full unified diff in the final response's `## DRAFT DIFF`
block — the file on disk is a DRAFT until the user reviews it:

```
=== Dry-Run: Values Migration Preview ===
Environment: <env>
Base file:   <previous_values_file>
Target file: <output_path>

Changes:
  UPDATED: global.image.tag: "<old>" -> "<new>"
  ADDED:   global.domain: <value>
  REMOVED: <deprecated.key>
  ADDED:   <newComponent> (stub from upstream defaults)
  KEPT:    nameOverride, configs.cm.*, ...
```

In sub-agent use, do NOT ask-and-wait — the review happens after the run via `## DRAFT DIFF`.
The pipeline must not proceed to `helm-update-config` before the user has seen the diff.

### Step 4 — Schema Validation

Validate that all top-level keys in the generated values file exist in the new chart's `values.yaml`:

```bash
EXTRACTED="<extracted_chart_path>"
NEW_VALUES="<path to generated file>"

echo "=== Schema Validation ==="
grep -E '^\w' "$NEW_VALUES" | while IFS= read -r line; do
  key=$(echo "$line" | cut -d: -f1)
  if ! grep -qE "^${key}:" "${EXTRACTED}/values.yaml"; then
    echo "  WARNING: Key '${key}' not found in upstream values.yaml — may be ignored"
  fi
done
```

### Step 5 — Write the Values File

The filename comes from `valuesFile.pattern` with template variables substituted. The **directory**
comes from the draft-redirect rule below.

**Choosing the directory — the draft-redirect rule.** `valuesFile.searchLocations` is a READ list
(Step 0's job: finding the migration base). Resolve its first entry, then check it against every
`environments.<env>.chartDir` in the profile:

```bash
grep -n '^    chartDir:' .claude/profiles/<chart>.yaml
```

- The first search location is **outside** every chartDir → write the draft there.
- It **equals or lies inside** a chartDir → write the draft to `extraction.dir` (`upgrade/`) instead

**The comparison is lexical, so it is a claim about the path STRING.** A path can be inside a
`chartDir` by name and outside it on disk, because git stores symlinks. `guard-deployed-dirs.sh`
refuses that in **every** posture, ahead of any token — so no ledger pair makes it writable.
Before writing, check the target and every component from the `chartDir` down to it with `[ -L … ]`
(never `realpath`/`readlink -f`, which would desync your verdict from the hook's). Any link →
report it and stop; a linked path is a repo to fix, not one to route around.
  and say so in the report: "output redirected to `upgrade/` — `searchLocations[0]` is the deployed
  chartDir". Name the actual path in the report's "Files created" list so downstream stages source
  it correctly.

A search location inside a chartDir is legal and common (`git-sync` repos commit
`values-<env>.yaml` beside the chart). Never require an `update-config` token to place a draft: the
draft is scratch, and `helm-update-config` copies it into the chartDir later as
`valuesFile.deployedName` under its own approval.

**If the file already exists** and was not produced by this pipeline run, do NOT overwrite it:
write `<name>.draft.yaml` alongside, flag it in `## STATUS`, and note that replacing the original
requires an approved `values-draft-overwrite` ledger pair.

### Step 6 — Clear the comment checker before reporting

Before composing any report block, grade the file Step 5 wrote against Safety Invariant #10. The
base is the file Step 0 resolved into `PREV_VALUES`; the produced document is the draft just
written; `--target-version` is the chart version being migrated to (the value `{chartVersion}`
substitutes, needed by the `comment-stale` rule).

```bash
bash .claude/skills/shared/check-comments.sh \
  --base "${PREV_VALUES}" \
  --produced "${NEW_VALUES}" \
  --target-version "<target chart version>"
```

Branch on the **exit code**, never on the text:

| Exit | Class               | What this skill must do                                                   |
| ---- | ------------------- | ------------------------------------------------------------------------- |
| `0`  | clean               | Say so in the report, naming the file graded and the base used             |
| `3`  | disclose / advisory | **Never blocks.** Reproduce every finding verbatim under `Notes:` in the `## DRAFT DIFF` block, each marked with its class |
| `4`  | blocking            | Repair the file and re-run the checker **once**. If the same finding survives, report a **failure** verdict naming the rule and the key path — never a success |
| `2`  | usage / I/O         | The check did not run. Say that in `## STATUS` in those words. Never report it as a clean check, and never swallow it |

**The write is not withdrawn.** A blocking finding refuses the *report*, not the file: the draft
stays on disk, because refusing the write leaves the operator with no values file at all. The file
was already a DRAFT pending the user's review, so the refusal costs nothing and loses nothing.

**Pass `--advisory-only` on the two documented routes where the base IS the chart's own
`values.yaml`** — both rows are in `## Error Handling` below. There the key order and indentation
being graded are upstream's, not this skill's, and a blocking verdict would be a false positive on a
route this skill itself prescribes. The finding is still printed and still disclosed under `Notes:`;
it just cannot refuse the report.

**`key-dropped` is the one exception, and the checker makes it for you.** Under `--advisory-only` it
*withholds* `key-dropped` instead of downgrading it: on that route the base is upstream's entire
`values.yaml`, so every key this environment never overrode would read as dropped and the list would
run to one line per upstream default, burying the findings that mean something. The withheld count
is still printed, and carried in the JSON report as `keyDroppedSuppressed` — when it is non-zero,
say so under `Notes:` with the count, and never report that the draft kept every key. Every other
rule, `value-restyled` included, is printed in full and still owed verbatim under `Notes:`.

## Outputs

| Output              | Example                                    | Description                                        |
| ------------------- | ------------------------------------------ | -------------------------------------------------- |
| Values file path    | `charts/new-values-test-v3.2.6.yaml`       | Path to the generated values file                  |
| Migration summary   | (structured text)                          | List of all changes applied                        |
| Schema warnings     | (list)                                     | Keys that may not be recognized by the new chart   |

## Adding Rules for New Charts

To use this skill with a different Helm chart:

1. Create a new profile at `.claude/profiles/<chart-name>.yaml`
2. Define the `migration.rules` section with rules specific to that chart
3. Common rules like `set global.image.tag` and `add-upstream-stubs` apply to most charts
4. Chart-specific rules (like removing deprecated keys) are unique to each profile

Rules are applied in the order they appear in the profile. Each rule is idempotent.

## Error Handling

| Situation                             | Action                                                                |
| ------------------------------------- | --------------------------------------------------------------------- |
| `migration.rules` is empty or absent  | **Warn prominently** — Step 2 applies nothing, so the output is a copy of the base file with no image-tag bump, no upstream stubs and no deprecated-key removal. Say so in the report rather than presenting the file as migrated: a downstream cross-check will otherwise mark every rule-addressable change UNADDRESSED and the cause will look like a diff problem. Do not stop — a chart may legitimately need no rules — but name the likely fix (add R1 set-image-tag + a trailing `add-upstream-stubs`, per `helm-profile`'s defaults) |
| No previous values file found         | Stop and report. User must provide a base file or create one manually |
| Base file is the chart's own `values.yaml`, **fallen back to** because nothing else was found (caller warns it is the chart's OWN values.yaml) | Migrate from it if there is nothing else, but **never report "this environment has no overrides"** — that is a fact about the base you were handed, not about the deployment. Name the file you used, note that real overrides may live elsewhere (`valuesFile.deployedName`), and flag it for the user. Run Step 6's checker with `--advisory-only` on this route: the key order, indentation and line style it would grade are upstream's, not yours, and the keys it would call dropped are defaults this environment never overrode |
| Base file is the chart's own `values.yaml` because it **is the configured values file** (caller warns defaults and base are the same file) | Migrate normally — the overrides are real and need no caveat. Do NOT claim they may live elsewhere. Instead stop using `<chartDir>/values.yaml` as a defaults reference: take defaults from the extracted target chart, and never call a key an upstream default because it appears in both. Note in the report which document you used for defaults. Run Step 6's checker with `--advisory-only` here too — the base is still the chart's own `values.yaml`, so a `keys-reordered`, `reindented` or `value-restyled` verdict would be grading upstream's layout |
| `chart.layout` is `fat` (or absent) and the upgrade needs a new chart version | Migrate values only and leave `Chart.yaml` untouched. Report the vendored body refresh (`templates/` + `charts/` from the target version) as a required follow-up, return a **success** verdict and recommend `helm-update-config` — the run is complete, the missing step is that agent's. Never emit a version bump this skill cannot back — see Step 0.5 |
| Output file already exists            | Ask user to confirm overwrite or skip                                  |
| Write denied by `guard-deployed-dirs.sh` (target inside a chartDir) | Do not retry, and do NOT ask for an `update-config` token — it cannot legitimately exist at this stage. Apply the draft-redirect rule: write to `extraction.dir` instead, report the substituted path in `## STATUS`, and note the redirect in "Files created" |
| Schema validation finds unknown keys  | Warn but do not block — the key may be a valid custom override         |
| Diff report not available             | Skip `add-upstream-stubs` rule; warn that stubs may be missing        |
| Environment config missing            | Stop and report. Check the profile config                             |
| A blocking comment finding (Step 6, exit 4) survives one repair | Report a **failure** verdict naming the rule (`keys-reordered`, `reindented` or `value-restyled`) and the key path. Never report success over it, and never re-run the checker a third time. The draft stays on disk — the refusal is on the report, not on the write |
| Comment checker unavailable or misused (Step 6, exit 2) | Say the comment check **did not run** in `## STATUS`, in those words, and carry the reason the wrapper printed. Never report it as a clean check and never swallow it — a checker that did not run is not a checker that passed |
