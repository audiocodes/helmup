---
name: helm-chart-diff
description: Compare an extracted upstream Helm chart against the currently deployed chart. Produces a structured diff report with template, values, Chart.yaml, CRD, and rendered container image changes categorized as breaking, additive, or cosmetic. Detects image tag bumps, registry/repository moves, and untagged images. Works with any Helm chart.
---

# Skill: helm-chart-diff

## Purpose

Compare an extracted upstream Helm chart against the currently deployed chart for one or more environments. Produces a structured diff report categorizing all changes. This is a **read-only** skill — it never modifies any files.

## Configuration

Before running this skill, the agent must read the active profile from `.claude/profiles/<chart>.yaml` to obtain:

| Profile Field                     | Used For                                                  |
| --------------------------------- | --------------------------------------------------------- |
| `environments.{env}.chartDir`     | Path to the currently deployed chart for each environment |
| `extraction.dir`                  | Where extracted charts live                               |
| `extraction.namePattern`          | How extracted chart dirs are named                        |
| `valuesFile.searchLocations`      | Where to find existing custom values files                |
| `valuesFile.pattern`              | Values file naming pattern                                |
| `deploymentOrder`                 | Which environments to diff and in what order              |
| `environments.{env}.releaseName`  | Release name for the Step 4 render (`release-<env>` if unset) |

## Inputs

| Parameter            | Required | Default                       | Description                                                        |
| -------------------- | -------- | ----------------------------- | ------------------------------------------------------------------ |
| Extracted chart path | Yes      | --                            | Path to the extracted upstream chart (e.g., `upgrade/<chart-name>-X.Y.Z`) |
| Environment          | No       | `all`                         | Single env name, or `all` for every env in `deploymentOrder`       |

## Prerequisites

- The extracted chart must exist (run `helm-chart-extract` first).
- The deployed chart directories must exist (from the profile's `environments.*.chartDir`).

## Security

**Read-only.** All operations are file reads and diff comparisons. Step 4 additionally renders both charts with `helm template` — in memory, no cluster contact, no files written. No files are created, modified, or deleted. No scratch files either, not even under `/tmp`: compare renders with `diff <(helm template …) <(helm template …)`. For the read-only agents a redirect to a file is refused by `.claude/hooks/guard-read-only-agents.sh`.

## Workflow

For each target environment, perform the comparisons below and compile the results into a structured report. Steps 1–3 are file diffs. Step 4 renders both charts with `helm template` and runs whenever its preconditions hold — it is gated on capability, not on which agent invoked the skill.

### Step 1 — Template Directory Diff

Compare the template directory structures to identify new, removed, or renamed components.

```bash
EXTRACTED="<extracted_chart_path>"
DEPLOYED="<from profile: environments.<env>.chartDir>"

# List template directories in both
echo "=== New Upstream Template Directories ==="
diff <(ls -1 "${EXTRACTED}/templates/" | sort) \
     <(ls -1 "${DEPLOYED}/templates/" | sort) \
  | grep '^<' | sed 's/^< /  NEW: /'

echo ""
echo "=== Removed Template Directories ==="
diff <(ls -1 "${EXTRACTED}/templates/" | sort) \
     <(ls -1 "${DEPLOYED}/templates/" | sort) \
  | grep '^>' | sed 's/^> /  REMOVED: /'
```

For each **new** template directory, list its contents:

```bash
for dir in $(diff <(ls -1 "${EXTRACTED}/templates/" | sort) \
                  <(ls -1 "${DEPLOYED}/templates/" | sort) \
               | grep '^<' | sed 's/^< //'); do
  echo ""
  echo "  Files in new directory: templates/${dir}/"
  ls -1 "${EXTRACTED}/templates/${dir}/" 2>/dev/null | sed 's/^/    /'
done
```

**Also compare individual files** within template directories that exist in both charts:

```bash
diff -rq "${EXTRACTED}/templates/" "${DEPLOYED}/templates/" 2>/dev/null \
  | grep -E 'Only in|differ'
```

#### Vendored Subcharts

List the subcharts each tree vendors, as directories or `.tgz` archives under `charts/`. A bumped
subchart archive reads as one removed and one new file.

```bash
diff <(ls -1 "${EXTRACTED}/charts/" 2>/dev/null | sort) \
     <(ls -1 "${DEPLOYED}/charts/" 2>/dev/null | sort) \
  | grep -E '^[<>]' | sed -e 's/^< /  NEW SUBCHART: /' -e 's/^> /  REMOVED SUBCHART: /'
```

#### CRD Detection

CRD changes require special attention — they are applied cluster-wide and can affect other instances.

A chart ships CRDs three ways, and `helm upgrade` treats them differently: the chart-root `crds/`
directory (and a vendored subchart's `charts/<sub>/crds/`) is installed **once** and never upgraded
or deleted; a `kind: CustomResourceDefinition` under `templates/` (including `templates/crds/`, which
is an ordinary templates subdirectory) is applied — and deleted — like any other resource; and a
template CRD carrying `helm.sh/hook` is applied only on the hook events it names. Diffing
`templates/crds/` alone covered only the case that is *not* the caveat, so the check is a script:

```bash
echo "=== CRD Changes ==="
bash .claude/skills/helm-chart-diff/scripts/crd-delivery.sh "${EXTRACTED}" "${DEPLOYED}"
```

It prints one tab-separated row per CRD file that differs, sorted by file, and a row count on
stderr. Identical files produce no row; empty output with `0 CRD file(s) differ` means no CRD
file moved. It always exits 0 — a missing side is warned on stderr and treated as empty, so every
CRD on the other side reads as `added` or `removed`; say so in the report.

A subchart vendored as an archive in a `charts/` dir is read in memory, never unpacked, and its
files are listed under the path it would unpack to: `charts/<top>/…`, where `<top>` is the
archive's top directory (the chart name). So a subchart bump that renames `charts/sub-1.0.0.tgz`
to `charts/sub-1.1.0.tgz` pairs its CRDs by path, and an unpacked `charts/sub/` pairs with its
archive. When two sources carry the same manifest path, the first wins (an unpacked dir, then
archives in name order) even when it is no CRD, and a stderr warning names each CRD that loses.

```
file  change  delivery  applies_on_helm_upgrade  group  keep_policy
```

| delivery | how recognised | change | applies_on_helm_upgrade |
| -------- | -------------- | ------ | ----------------------- |
| `crds-dir` | file under `crds/` or `charts/<sub>/crds/` | added / changed / removed | `no` — Helm installs it once; never upgrades, never deletes |
| `template` | file under `templates/` with a `kind: CustomResourceDefinition` line (or under `templates/**/crds/`), no `helm.sh/hook` | added / changed | `yes` |
| `template` | same, **removed** | removed | `yes` — **the upgrade DELETES the CRD and every CR of it**, unless the deployed file carries `helm.sh/resource-policy: keep`; `keep_policy` says which |
| `hook` | a `template` file that also carries `helm.sh/hook:` | any | `yes` if the literal value names `pre-upgrade` or `post-upgrade`; `no` if it is literal and names neither; `unknown` if it is a `{{ ... }}` expression |

`group` is the CRD's `spec.group` when it is literal YAML, empty otherwise (a `.json` manifest,
recognised by its `"kind": "CustomResourceDefinition"` key, always has an empty `group`).
`keep_policy` is set only on a removed `template` row. For it and for `helm.sh/hook`, only a real
key under the top-level `metadata.annotations` counts, in YAML or JSON — a comment, a block
scalar or a nested object containing the text does not.

Report treatment:

- **A removed `template` row with `keep_policy` false is severity `critical`.** The upgrade
  deletes the CRD, and Kubernetes garbage-collects every custom resource of that kind with it.
- **Read a removed `template` row and an added `crds-dir` row for the same CRD together.** A CRD
  moving from `templates/` to `crds/` is the most dangerous CRD change a chart can ship: the
  upgrade deletes the templated CRD (and its CRs) and then does **not** install the `crds/` copy,
  because Helm installs `crds/` only on first install. Report the pair as one finding.
- **A `crds-dir` row's `action_required` must say "not applied by `helm upgrade` — apply it
  manually".** A changed root CRD otherwise reads as a routine edit the upgrade will silently skip.
- **`applies_on_helm_upgrade` is Helm CLI semantics only.** An Argo CD sync renders with
  `helm template` and applies `crds/` on every sync, so `no` does not mean "will not reach the
  cluster" for an Argo-managed release. State the column as what `helm upgrade` does; never widen
  it into a cluster verdict — this task is not told the release source.
- **A miss is not absence.** Classification greps the unrendered files, so a CRD whose `kind:` is
  itself templated or emitted through `include`/`tpl` is not seen. Neither is one in a skipped
  archive. An archive is skipped when it is nested inside another archive, when it will not
  open, or when it has an absolute, `..`, link or special entry, a manifest name `tar` would
  read as a pattern, or one manifest path twice (`a/./b` counts as `a/b`). Each skip prints a
  stderr warning naming the tree (`extracted` or `deployed`) and the archive. When the skipped
  archive's subchart path is known, the warning names it (`CRDs under charts/sub/ are not
  compared on either side`), and the other tree's rows under that path are dropped, so a skip
  never reads as an addition or a removal. A path an unpacked `charts/sub/` beside the archive
  holds is still compared, and the warning says so. An archive that
  will not open has no known path: treat the other tree's rows for that subchart as unverified,
  never as real additions or removals. A CRD file both trees list but one cannot read is not
  compared either, and its warning says so. Relay every such warning in the report, and state
  the limitation when the chart builds manifests through helpers.

If any row is printed, flag it prominently in the report with:

> **WARNING: CRD changes detected.** CRDs are cluster-scoped resources. Review these changes carefully before merging into your chart — they affect all instances in the cluster.

#### Recording CRD changes on the result

Every row also goes into `data.crd_changes[]` — `file`, `change`, `delivery` and
`applies_on_helm_upgrade` copied verbatim, `group` when the row has one, `keep_policy` on a removed
`template` row, and `change_id` naming the `id` of its `changes[]` entry. Each row keeps that
`changes[]` entry, with `area: "crds"` and category BREAKING; both rows of a templates-to-crds move
point at one `change_id`. Omit the array when `data.diff_depth` is `light`: absent means not
examined, never "no CRD moved".

### Step 2 — values.yaml Diff

Compare the default values files to identify new, removed, or renamed configuration keys.

This is the raw orientation diff, and it is **capped**. Every question it is actually used to
answer — new keys, removed keys, silent no-ops, changed defaults — is answered by one of the
bounded checks immediately below, from the same two files. Reading the whole thing costs
thousands of tokens per run for a second opinion on findings that are about to be enumerated
anyway, and on a large chart it was one of the three biggest reads in the trace.

```bash
echo "=== values.yaml Diff (first 150 lines) ==="
_diff_out=$(diff "${EXTRACTED}/values.yaml" "${DEPLOYED}/values.yaml" || true)
printf '%s\n' "$_diff_out" | sed -n '1,150p'
_diff_lines=$(printf '%s\n' "$_diff_out" | wc -l | tr -d ' ')
if [ "$_diff_lines" -gt 150 ]; then
  echo "... ($((_diff_lines - 150)) more diff lines not shown — the checks below enumerate them)"
fi
```

A cap must SAY it capped: an elided diff and a genuinely short one are otherwise
indistinguishable, which is the same rule the version-listing trailer exists for. And it must
be `sed -n '1,150p'` rather than `head -150`: head exits as soon as it has its lines, which
SIGPIPEs the `printf` feeding it, and under `set -euo pipefail` that 141 becomes the
pipeline's status and aborts the block — the cap would then break precisely the large-chart
runs it exists for. sed reads to EOF.

From the diff output, identify and categorize:

#### New Top-Level Keys

Keys present in the extracted chart but absent from the deployed chart. These may expose new features or components that need configuration.

```bash
# Extract top-level keys from both
diff <(grep -E '^\w' "${EXTRACTED}/values.yaml" | sort) \
     <(grep -E '^\w' "${DEPLOYED}/values.yaml" | sort) \
  | grep '^<' | sed 's/^< /  NEW KEY: /'
```

#### Removed or Renamed Keys

Top-level keys present in the deployed chart but absent from the extracted chart. This is
orientation only: it sees the top level of the chart's defaults, not the operator's overrides.
Which overrides a removal or rename actually silences, at any depth, is the next check's answer.

```bash
diff <(grep -E '^\w' "${EXTRACTED}/values.yaml" | sort) \
     <(grep -E '^\w' "${DEPLOYED}/values.yaml" | sort) \
  | grep '^>' | sed 's/^> /  REMOVED KEY: /'
```

#### Subchart Defaults

Helm reads a subchart's values under its dependency `alias` when `Chart.yaml` sets one, else under
its name. The Silent No-Op and Changed Defaults walks below are passed the chart **directories**
and compose each tree first: the chart's `values.yaml` over every vendored subchart's, from
`charts/<dir>/` and from `charts/*.tgz` read in memory, recursively. A subchart's keys sit under
that key (`cache.auth.enabled`, `cache.lib.k` for a nested one), the parent's value wins, and a
chart without subcharts is walked exactly as before.

- When either tree has subcharts, a `SUBCHARTS:` line lists each one with its source, its version
  change and its `condition`. A disabled dependency is composed anyway: say so when a finding
  sits under a subchart whose condition the operator's values turn off.
- A finding whose path starts with a `SUBCHARTS:` key belongs to that subchart: report it under
  `SUBCHART <key>:` with the chart name and versions from that line.
- The operator's top-level `global.<k>` overrides `<key>.global.<k>`, because Helm copies the
  parent's `global` into each subchart. It is no finding in Changed Defaults, and Silent No-Op
  reads a `global.<k>` that any subchart declares as declared.
- A `values.yaml` or `Chart.yaml` that will not parse, an archive that will not open, and an
  archive that inflates past 64 MiB each make the walk print `NOT CHECKED` naming the file.

#### Silent No-Op Detection

An override is a silent no-op when the key it sets is no longer declared by the target chart:
helm accepts it and nothing reads it. The key that matters is usually nested
(`backend.persistence.ephemeralDataVolume`), so this check walks **every depth**.

First resolve the environment's real values file. Changed Defaults below reads `VALUES_FILE`
too, so resolve it whichever arm you take. Use the profile's `valuesFile.searchLocations` and
`valuesFile.pattern` with `{env}` substituted; on a platform workspace that is
`environments/<env>/values-<env>.yaml`, the migration base. Never use `new-values-*.yaml`: that
is a migration's OUTPUT, and a chart-diff runs before any migration.

For a `thin-wrapper` profile (`chart.layout`), also set `VALUES_ROOT` to the upstream chart name,
and resolve it whichever arm you take: Changed Defaults reads it too. The overrides and the
deployed wrapper's `values.yaml` nest under that key, while the extracted chart's do not. Leave it
unset for any other layout.

When the prompt carries `[DECLARED VALUES FILES]`, that migration base is the **composition** of
the declared files: read it to learn what helm deploys, and never cite it, because the repo does
not contain it. The `upgrade/values-files/NN-*` copies are the operator's own files, the inputs it
was built from. Cite those, by the repo path the section lists, in each finding's `values_file`;
their `file:line` holds against the repo file. They are not a rival to the composition, so never
report the two as candidates or ask which one is deployed.

```bash
VALUES_FILE=""
for _loc in <searchLocations>; do
  if [ -f "${_loc}/<pattern>" ]; then
    VALUES_FILE="${_loc}/<pattern>"
    break
  fi
done
echo "VALUES_FILE=${VALUES_FILE:-<not found>}"
```

**Platform arm.** When the prompt has a `[VALUES IMPACT — PRECOMPUTED BY THE SERVER]` block
naming `upgrade/analysis/values-impact.json`, that file IS the answer. Read it, treat it as
authoritative, and run no script. The server computed it at every depth with the same code as the
platform's values-impact panel, from the migration base, the deployed chart's `values.yaml` and
the target chart's `values.yaml` and `values.schema.json`:

| Member | Meaning |
| ------ | ------- |
| `removedByUpgrade[]` | The operator sets it, the deployed chart declared it, the target does not. A silent no-op. |
| `neverDeclared[]` | Neither version declares it. `similarPaths` names where the target declares the same leaf name, the rename candidate. A key under a subchart's name may be read by that subchart: check `<target>/charts/<sub>/values.yaml` first. |
| `retyped[]`, `stalePins[]` | The default changed kind, or the override equals an old default that moved. |
| `counts`, `truncated` | True totals; each list is capped at 50. Say how many were not listed. |
| `targetSchema` | `examined: false` means NOT checked (`reason` says why): report it as not checked, never as passing. `examined: true, schemas: 0` means no schema ships. A `failures[]` path at or above an override is BREAKING. `failures[]` is capped at 50; `failuresTotal` is the true count. |
| `notes[]` | Degradations. A note saying nothing was compared means the no-op check did NOT run: report it as not checked, never as zero no-ops. |

A `[VALUES IMPACT — NOT PRECOMPUTED]` block means the platform fetch degraded and there is no
target tree: report the silent no-op check as not checked, and do not run the fallback below.

**Fallback arm.** No values-impact block in the prompt (an interactive run, or a kind the server
does not seed): walk the real values file recursively, passing the `VALUES_ROOT` resolved above.
The walk writes no files.

```bash
bash .claude/skills/helm-chart-diff/scripts/silent-noop.sh "${VALUES_FILE:-}" "${DEPLOYED}" "${EXTRACTED}" "${VALUES_ROOT:-}"
```

It stops at an empty container (`configs: {}` means "take the chart's"), descends while either
version models the key as a map, and classifies a subtree neither version models as one finding.
The script prints `SILENT NO-OP CHECK: NOT CHECKED (...)` and exits 2 when PyYAML is missing,
`VALUES_FILE` is unresolved, any of the three files is missing, unreadable, unparsable or not a
mapping, a vendored subchart's files cannot be read (see Subchart Defaults), the target
`values.yaml` is empty, or `VALUES_ROOT` names a block the values file lacks.
The parenthesis names the file and the reason, and the report must carry both. `NOT CHECKED` is a
gap, not a pass: report the no-op check as not run, never as zero no-ops. An empty operator values
file is a true zero. Unlike Changed Defaults, a missing operator values file is NOT CHECKED here:
its overrides are what this check compares. With `VALUES_ROOT` set, a line
`NOT COMPARED: N key(s) outside the '<root>' block` after the header counts the operator's
wrapper-level keys, which belong to the wrapper chart and were not compared. Report it as N keys
not compared: it is not a finding, and it is not zero.

#### Changed Defaults

The three checks above compare key **names**. A key whose name survives but whose **value**
moved is invisible to all of them — and it is the change that reaches a cluster with nothing
written down, because the operator never set the key, so nothing in their values file records
a decision about it.

The case this exists for: argo-cd 10.2.2 moved `global.networkPolicy.create` from `false` to
`true`. Both versions declare the key, so it is neither new nor removed. On the next deploy
NetworkPolicy objects render for every component — in a namespace that has never had one, that
denies traffic by default and takes the whole app down.

This check is **recursive**, unlike the top-level ones above, because the keys that matter sit
two or three levels deep. A shell diff cannot walk nested YAML, so the walk is a Python script
(python3 and PyYAML are both installed and build-verified in the executor image):

```bash
bash .claude/skills/helm-chart-diff/scripts/changed-defaults.sh "${DEPLOYED}" "${EXTRACTED}" "${VALUES_FILE:-/dev/null}" "${VALUES_ROOT:-}"
```

The script prints `CHANGED DEFAULTS: NOT CHECKED (...)` and exits 2 in these cases: PyYAML is
missing; either chart's `values.yaml` or the operator values file is missing, unreadable,
unparsable or not a mapping; a vendored subchart's files cannot be read (see Subchart Defaults);
with `VALUES_ROOT` set, the deployed `values.yaml` has no
`<root>` mapping (an empty file included), its `<root>` block is empty, or that block equals the
operator's, which means it holds the operator's own values, not chart defaults; or the walk
itself raised. The parenthesis names the file and the reason, or the exception, and the report
must carry it. Only a missing operator values file is
tolerated; it means no overrides. Findings print only after the whole walk succeeds, so a walk
that raised prints none. A non-string key is reported by its string form (`ports.80`, `f.True`).
If the script prints `CHANGED DEFAULTS: NOT CHECKED`, or exits non-zero for any other reason,
report the check as **not run** with what it printed — never as "no changed defaults", and never
as a partial list. Do not rebuild the check
from rendered files: that needs scratch files, which a read-only agent may not write. A hand check
of selected keys is no substitute; if you make one, label it non-exhaustive.

With `VALUES_ROOT` set, only the deployed `values.yaml` and the operator file are unwrapped to
their `<root>` block; an operator file without the block means no overrides. Each finding carries
the root prefix (`argo-cd.global.networkPolicy.create`). A walk that succeeds also prints a
`CHANGED DEFAULTS BASIS:` line before the findings: carry it into the report verbatim, because it
says the old side is the wrapper's own `values.yaml`, which has two consequences. A value the
wrapper pins reads as its old default, and a default the wrapper does not copy is not compared at
all, so an upstream flip of such a key prints nothing. The report must say that upstream defaults
absent from the wrapper's `values.yaml` were not checked — never "no other changed defaults".
When the deployed wrapper vendors the upstream chart under `charts/`, the walk composes it first
and the `BASIS:` line says the old side is the wrapper's block over the vendored chart's defaults;
then neither caveat applies, and the report need not repeat them.

Two rules for reporting these:

- A path the operator **overrides** is not a finding at all. Their value wins at both versions,
  so the default moving underneath it changes nothing — listing it buries the ones that matter.
- **null is empty but is not a container.** A scalar becoming null (`hostUsers: "nil"` →
  `null`) is a moved scalar — ADDITIVE, never pinned: freezing the old string fails a target
  schema that now accepts only `boolean|null`. Only a null↔`true` move is a flip.
- Report the change at the **container's own path**, not its children's. When
  `nodeSelector: {}` becomes `{kubernetes.io/os: linux}`, the restorable value is the empty
  container; the child key never existed at the old version.

**You do not write these into the values file.** The platform's write-back computes the same
set server-side and freezes the BREAKING shapes at their current value before it commits (see
`helm-prepare`, Platform mode). Your job is to find them and explain the consequence.

### Step 3 — Chart.yaml Diff

Compare chart metadata and dependencies.

```bash
echo "=== Chart.yaml Diff ==="
diff "${EXTRACTED}/Chart.yaml" "${DEPLOYED}/Chart.yaml"
```

Pay attention to:

- **Chart version** changes (expected)
- **appVersion** changes (expected)
- **Dependency version changes** (e.g., sub-chart version bumps)
- **New dependencies** added
- **Removed dependencies**

Name each dependency by its `alias` when the entry sets one: it is the key its values nest under.

```bash
echo "=== Dependency Changes ==="
# Compare dependency sections
diff <(grep -A5 'dependencies:' "${EXTRACTED}/Chart.yaml") \
     <(grep -A5 'dependencies:' "${DEPLOYED}/Chart.yaml") 2>/dev/null
```

### Step 4 — Rendered Image Diff

Steps 1–3 compare files, which cannot see container images: a chart may bump every sub-chart's
`appVersion` — and therefore every image — with no values key changing at all. Such an upgrade
reads as ADDITIVE/COSMETIC while the actual workloads jump versions. This step closes that gap.

**Run this step whenever its preconditions hold; skip it, with a note in the report, when they do
not.** The gate is a capability, not an agent name:

| Precondition | If unmet |
| ------------ | -------- |
| `helm` CLI is available | Script prints `IMAGE DIFF SKIPPED` and exits 0 — record the skip |
| ONE chart dir fails to render (missing `charts/`, bad template, unset required value) | Script prints a one-sided listing plus a warning and exits 0 — report the degradation |
| BOTH fail to render | Script prints `IMAGE DIFF UNAVAILABLE`, a warning per side, and no listing at all; exits 0 — report that no image comparison was possible |
| A **required value with no chart default** makes the defaults render impossible (`langfuse.salt`, a mandatory password, an ingress host) | Pass `--fallback-values <the environment's current values file>`. The script tries chart defaults first and, only if a side fails, re-renders **both** sides with that file and says so in its header. Without it such a chart has no image diff on any run, ever |

`helm template` is read-only: it renders to stdout, contacts no cluster, and writes no files, so it
is compatible with a strictly read-only agent and with Safety Invariants #2 and #3. Never run
`helm dependency build` against a *deployed* chart dir to make a render succeed — that mutates a
guarded directory.

```bash
bash .claude/skills/helm-chart-diff/scripts/image-diff.sh \
  --old-chart "${DEPLOYED}" \
  --new-chart "${EXTRACTED}" \
  --release "<releaseName from profile, else release-<env>>" \
  --fallback-values "<the environment's current values file>"
```

Rendered with **chart defaults** — the comparison shows what *upstream* changed, not what your
environment deploys (your values files pin tags). The script prints that caveat in its header;
carry it into the report.

`--fallback-values` does not change that: chart defaults are still tried first, and the file is
used **only if a side fails to render**. It exists because a chart with a required value that has
no default cannot render at defaults at all, so for those charts the image diff was unavailable on
every single run — a permanent blind spot reported as an incident. When the fallback does fire the
script says so and states the second caveat, which you must carry too: the tags are what this
environment pins **today**, before the migration, so they are neither upstream defaults nor what
the migrated values file will pin. Pass the environment's **current** values file — for a platform
run that is `environments/<env>/values-<env>.yaml`, which for a multi-file release is already the
`-f`-ordered composition. On a multi-file release (the prompt carries `[DECLARED VALUES FILES]`),
pass it but never cite it: a pin found there is attributed to the declared file under
`upgrade/values-files/` that sets it, by that file's repo path.

`--old-values` / `--new-values` still exist for a caller that wants a deliberately values-aware
comparison of two configurations; they are mutually exclusive with `--fallback-values`, which
answers a different question. The standard pipeline passes neither.

Passing a values file is a **read**. It renders to stdout and mutates nothing, so it stays
compatible with a read-only agent — unlike `helm dependency build`, which is still prohibited
against a deployed chart dir.

Interpreting the output:

| Script output | Report treatment |
| ------------- | ---------------- |
| `BREAKING: registry/repository moved` | Numbered item in Breaking Changes Summary. Mirrors, pull secrets, and admission policies keyed on the old path break silently |
| `BREAKING: no explicit tag` / `mutable tag latest` | Numbered item in Breaking Changes Summary |
| `ADDITIVE: N new image(s)` | Image Changes section; note that each new image must be reachable from the cluster (mirrored registries, pull-through caches, egress allowlists) |
| `INFO: N image(s) changed tag` | Image Changes section. Informational — but call out major app-version jumps explicitly |

One component pulling one repository at several tags (an app container and a migration Job, say)
prints every tag on that row, comma-separated in sorted order (`app: 0.9.0, 1.0.0 -> 1.0.0`), so
a change to any of them shows as CHANGED. Record it as one `image_changes[]` entry per row, with
`old`/`new` carrying the tag lists as printed.

The script never fails the pipeline: a missing `helm` CLI or a chart that will not render produces
a warning and exit 0. Report the degradation; do not retry with mutations (see Error Handling).

A fallback render is a **complete** image diff, not a degraded one: do **not** report
`data.diff_depth: light` because of it. That member is about whether the target chart's own TREE
was available, which is a different question — say which values produced the tags in the report
instead.

#### Recording image changes on the result

Step 4's rows also go into `data.image_changes[]` — one entry per moved image, with `component`,
`repository`, `change` (`added`/`removed`/`changed`), `old`/`new`, and `registry_move` when the
basename stayed and only the path moved.

Structured because prose reached nothing: images were previously expressible only as free-text
`changes[]` rows with `area: images`, which carried no component, so no consumer could tell the
application's own image from a dependency service's — and the write-back that decides whether to
advance a pinned dependency image could not read them at all.

Omit the array when Step 4's preconditions were unmet. An omitted array means the rendered diff was
unavailable, **not** that no image moved; `data.diff_depth` is what says which.


## Outputs

The skill produces a structured diff report with the following sections:

### Report Structure

```
=== Chart Diff Report ===
Environment: <env>
Comparing: <extracted_path>/ vs <deployed_chart_dir>/

--- Version Summary ---
  Chart version: <old> -> <new>
  App version:   <old> -> <new>

--- Template Changes ---
Category: BREAKING | ADDITIVE | COSMETIC

  NEW DIRECTORIES:
    - <component>/    (new component — requires review)

  REMOVED DIRECTORIES:
    (none)

  CHANGED FILES:
    - templates/<component>/deployment.yaml    (modified)
    - templates/_helpers.tpl                    (modified)

  CRD CHANGES:                    (from crd-delivery.sh; applies = Helm CLI semantics only)
    WARNING: CRD files have changed. Review before merging into your chart.
    - crds/<resource>.yaml               changed  crds-dir  applies: no   -> apply it manually
    - templates/<resource>.yaml          removed  template  applies: yes  keep_policy: false
        CRITICAL: helm upgrade DELETES this CRD and every CR of it
    - templates/<hook-resource>.yaml     added    hook      applies: unknown

--- values.yaml Changes ---
  NEW KEYS:
    - <newComponent>
    - global.<newSetting>

  REMOVED KEYS:
    - <deprecatedKey>

  SILENT NO-OPS:                  (every depth: values-impact.json, or the fallback walk)
    REMOVED BY UPGRADE:
      - backend.persistence.ephemeralDataVolume   (deployed chart declared it; target does not)
    NEVER DECLARED:
      - existingSecret   similarPaths: redis.existingSecret, externalRedis.existingSecret
    TARGET SCHEMA:   examined, 1 schema, 0 failures   |   not checked: <reason>

  SUBCHART <key>:                 (from the walks' SUBCHARTS: line; omit when there are none)
    charts/<name> <old-ver> -> <new-ver>   condition: <path>
    CHANGED DEFAULT: <key>.auth.enabled: False -> True  [BREAKING (boolean flip)]
    REMOVED BY UPGRADE: <key>.<setting>

--- Dependency Changes ---
  <sub-chart> (alias <key>): <old-ver> -> <new-ver>

--- Image Changes ---            (omit only when Step 4's preconditions were unmet)
  Rendered with chart defaults — not the tags this environment pins.
  Every row names the COMPONENT that rendered it, in brackets: the parent chart for the
  application's own image, the subchart's name for a dependency service (redis, postgres,
  dex). Keep that prefix — it is the only thing distinguishing the app's image from a
  dependency's, and two components pulling one repository at different tags are two rows.

  ADDED:
    - [<component>] <registry>/<repo>:<tag>
  REMOVED:
    - [<component>] <registry>/<repo>:<tag>
  CHANGED:
    - [<component>] <registry>/<repo>: <old-tag> -> <new-tag>
  FLAGS:
    - BREAKING: registry/repository moved [<component>]: <old-path> -> <new-path>
    - ADDITIVE: N new image(s)

  Summary: N added, N removed, N changed, N unchanged

--- Breaking Changes Summary ---
  1. CRD changes detected (cluster-scoped impact): N not applied by helm upgrade, N deleted by it
  2. Key '<key>' removed
  3. <sub-chart> dependency major version bump
  4. Image registry/repository moved: <old-path> -> <new-path>
  5. Image '<path>' has no explicit tag
```

### Change Categories

| Category     | Meaning                                                   | Action Required          |
| ------------ | --------------------------------------------------------- | ------------------------ |
| **BREAKING** | Removed keys, CRD changes, dependency major version bumps, image registry/repository moves, `latest` or untagged images, **and a changed default the operator does not override when it flips a boolean or fills an empty container** | Must review before upgrade |
| **ADDITIVE** | New components, new keys, new template files, new container images, **and any other changed default** (a timeout, a tag, a replica count) | Review; add config if needed |
| **COSMETIC** | Comment changes, whitespace, ordering                     | No action needed           |

A changed default had no home in this taxonomy at all until now, which is why one could reach a
cluster with nothing recording the decision: it is not a removed key, and it is not a new one.
The split is by SHAPE, and it is the same rule the platform's write-back uses to decide what to
freeze — a boolean flipping is the chart turning something on or off in a deployment that never
asked, and an empty container becoming populated is the same event expressed as a constraint.
Both create or destroy Kubernetes objects. A moved scalar does not.

Image **tag** bumps are informational, not a category of their own — but a major app-version jump
inside a tag bump deserves an explicit call-out in the report.

## Error Handling

| Situation                              | Action                                                              |
| -------------------------------------- | ------------------------------------------------------------------- |
| Extracted chart directory not found    | Stop and instruct user to run `helm-chart-extract` first            |
| Deployed chart directory not found     | Skip that environment; report it was skipped and why                |
| Custom values file not found           | Skip silent no-op detection; note in report. With `[DECLARED VALUES FILES]` in the prompt the composition is always built, so its absence is a workspace fault: report it as one, never as a single-file release |
| Values impact seed named in the prompt | The file is the answer; run no fallback no-op script                |
| diff command returns non-zero          | Expected (means differences exist); only report actual errors        |
| Step 4: `helm` CLI not available       | Script prints `IMAGE DIFF SKIPPED` and exits 0; note the skip in the report |
| Step 4: `helm template` fails on one side | Script prints a one-sided image listing plus a warning and exits 0. Report it |
| Step 4: `helm template` fails on BOTH sides | Script prints `IMAGE DIFF UNAVAILABLE` plus a per-side warning and exits 0. Report that no image comparison was possible — there is no listing to fall back on. If the cause is a required value with no chart default, re-run with `--fallback-values <the environment's current values file>`; if the output already says the values file was tried and failed too, the comparison genuinely cannot be made |
| Step 4: why a render failed | The script **checks** rather than guesses: it reports the missing-dependencies case only when that dir actually declares dependencies and vendors no `charts/`, and otherwise says so explicitly. Either way it prints helm's own error. Quote what it printed — do not substitute a cause of your own, and **never** run `helm dependency build` on a deployed chart dir to "fix" it (it mutates a guarded directory) |
