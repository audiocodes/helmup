---
name: helm-crd-sources
description: Survey which CustomResourceDefinition group/versions a target Helm chart needs and who is meant to provide each one — this chart's crds/, a subchart, or an external operator named by a cited source (cert-manager, prometheus-operator, Gateway API, external-snapshotter, KEDA, Istio, Argo). Shipped-CRD inventory, render with --include-crds, built-in group filter, gated usage, provider attribution with citations, and one row per group/version. Static; never contacts a cluster. Works with any Helm chart.
---

# Skill: helm-crd-sources

## Purpose

Answer **"which CRDs does this chart need, and who is meant to provide each one"** from the target
chart's own files and the upstream sources they cite. The output is one requirement per distinct
`(group, version)` — the unit a reader joins against a cluster's installed CRD inventory. This
skill never answers "is it installed": nothing it runs can reach an API server.

Used by `helm-crd-analyzer`. The result shape is `crd-requirements.json`'s `data`.

## Inputs

- `<targetChartDir>` — the TARGET chart tree: `upgrade/<chart>-<targetVersion>/`, or on a platform
  run the exact path the `[TARGET CHART]` prompt block names.
- `<release>` — any release name; it only affects rendered names, not which CRDs appear.
- `<valuesFile>` — the migrated values file when one exists, else none (chart defaults).

## Step 1 — Shipped-CRD inventory

Reuse helm-chart-diff's script with an EMPTY deployed side:

```bash
bash .claude/skills/helm-chart-diff/scripts/crd-delivery.sh "<targetChartDir>" ""
```

- With an empty second argument every row's `change` column reads `added`. That column means
  nothing in this mode; `file`, `delivery`, `applies_on_helm_upgrade` and `group` are the inventory.
- The stderr line `deployed chart dir not found` is expected here, not an error.
- A `file` under `charts/<sub>/…` is shipped by a subchart: provider `subchart`,
  `provider_name` `<sub>`. Anything else is provider `this-chart`.
- An empty `group` means a templated or JSON manifest: read the file, or take `spec.group` from the
  render in Step 2.
- Copy `delivery` and `applies_on_helm_upgrade` verbatim into the row. `crds-dir` is always `no`:
  Helm installs `crds/` once and never upgrades it. Both are **required** on every `this-chart` and
  `subchart` row; the schema refuses such a row without either.

## Step 2 — Render

Follow `helm-validate` for the render itself. Always pass `--include-crds`, and read the output
from the pipe — never write it to a file:

```bash
helm template <release> "<targetChartDir>" -f "<valuesFile>" --include-crds \
  | grep -E '^# Source:|^apiVersion:|^kind:|^  name:|^[[:space:]]+group:|^[[:space:]]+plural:|^[[:space:]]+(- )?name: v[0-9]|^[[:space:]]+(- )?(served|storage): (true|false)'
```

- Drop `-f "<valuesFile>"` when there is no values file; the render is then chart defaults.
- The version patterns are indent-agnostic on purpose. controller-gen CRDs that carry
  `additionalPrinterColumns` put `name: v1` on its own line under `- additionalPrinterColumns:`,
  and cert-manager indents the `versions:` list by 4 (`    - name: v1`). Both layouts must match.
- Collect the `# Source:` + `apiVersion` + `kind` triples. Each object's `apiVersion` is one
  `(group, version)` it USES.
- For each rendered `CustomResourceDefinition`, collect `spec.group`, `spec.names.plural` and
  every `spec.versions[].name`, each followed by its `served:` and `storage:` lines. The version
  whose `storage: true` follows it is the storage version.
- `metadata.name` (the `  name:` line right after `kind: CustomResourceDefinition`) is the
  `crd_name`. If that line is missing, use `<plural>.<group>`.
- The render is the completeness authority. A subchart archive `crd-delivery.sh` skips with a
  warning, such as one nested inside another archive, is invisible to it but not to the render; a
  CRD seen only here still counts as shipped. Take its
  `delivery` from the `# Source:` path by `crd-delivery.sh`'s rules, which anchor on a path segment,
  never a substring: strip the leading `<chart>/`, then each `charts/<sub>/`, and classify on the
  first segment left. `crds/` is `crds-dir` with `applies_on_helm_upgrade: no`. `templates/`,
  `templates/crds/` included, is `template` with `yes`, or `hook` when the object carries
  `helm.sh/hook` (`yes` for a `pre-upgrade` / `post-upgrade` phase, else `no`, and `unknown` when
  the phase cannot be read). So `parent/charts/sub/templates/crds/a.yaml` is `template`, not
  `crds-dir`.
- Record `data.render`: `source` (`extracted` or `repo-chart`), `values_file` (the `-f` path, or
  `chart-defaults` when no `-f` was passed), `include_crds: true`.
- A render that fails goes in `unresolved` with the error's own words. Keep going with the
  Step 1 inventory: a failed render does not make the survey empty.

## Step 2b — Hook delivery (ADR-0035)

Some charts deliver CRDs through an object that is not itself a CRD: a hook Job that applies
manifests from a ConfigMap, a hook Job whose image carries them, or an operator that creates them
at runtime. `docs/adr/0035-hook-delivered-crds.md` names these patterns. Classify them from the
same render as Step 2, never from files. Skip this step when the render failed.

**Collect three things from the render.** First, every ClusterRoleBinding, and the ClusterRoles that
name `customresourcedefinitions` or carry an `aggregationRule`. A role whose only grant is
`resources: ['*']` is left out on purpose, because it never counts, and so are Roles and
RoleBindings, which are namespace-scoped and cannot authorize a write to a cluster-scoped CRD:

```bash
helm template <release> "<targetChartDir>" -f "<valuesFile>" --include-crds \
  | awk 'function flush() { if (bind || (role && hit)) printf "%s---\n", buf; buf = ""; role = 0; bind = 0; hit = 0 } /^---/ { flush(); next } { buf = buf $0 "\n" } /^kind: ClusterRole$/ { role = 1 } /^kind: ClusterRoleBinding$/ { bind = 1 } /customresourcedefinitions|aggregationRule:/ { hit = 1 } END { flush() }'
```

Second, every Job, Deployment, DaemonSet and StatefulSet: its hook annotation, ServiceAccount,
images, mounted ConfigMaps and any CRD-shaped command line:

```bash
helm template <release> "<targetChartDir>" -f "<valuesFile>" --include-crds \
  | awk '/^---/ { kind = ""; src = "" } /^# Source:/ { src = $0 } /^kind:/ { kind = $2; if (kind ~ /^(Job|Deployment|DaemonSet|StatefulSet)$/ && src != "") print src } kind ~ /^(Job|Deployment|DaemonSet|StatefulSet)$/ && /^kind:|helm[.]sh.hook:|serviceAccountName:|image:|configMap:|^[[:space:]]+(- )?name:|[Cc][Rr][Dd]|apply/ { print NR ": " $0 }'
```

Third, every ConfigMap payload key, without its colon, with the first 8 characters of its value.
This only sniffs the encoding and decodes nothing:

```bash
helm template <release> "<targetChartDir>" -f "<valuesFile>" --include-crds \
  | awk '/^---/ { kind = ""; name = ""; inData = 0 } /^kind:/ { kind = $2 } kind == "ConfigMap" && name == "" && /^[[:space:]]+name:/ { name = $2 } /^(binaryData|data):/ { inData = 1; keyIndent = 0; next } /^[^ ]/ { inData = 0 } inData && kind == "ConfigMap" && /^[[:space:]]+[^ ]+:/ { match($0, /^[[:space:]]+/); if (keyIndent == 0) keyIndent = RLENGTH; if (RLENGTH == keyIndent) print "ConfigMap/" name, substr($1, 1, length($1) - 1), substr($2, 1, 8) }'
```

- A value starting `Qlpo` is base64 of bzip2 (`BZh`), at any block size. `H4sI` is base64 of gzip.
- `|` or `|-` is a plain-text block: the manifests are already in the render, indented under the
  key. Read them there and decode nothing.
- Anything else is plain base64, which `base64 -d` alone decodes, or not a CRD payload at all.

**Resolve the RBAC before deciding anything.** A CRD is cluster-scoped, so only a ClusterRole that a
ClusterRoleBinding grants can authorize a write to one. A Role, and any RoleBinding (even one that
names a ClusterRole), is namespace-scoped: its rules never count. A ServiceAccount's rights are the
union of every ClusterRole a ClusterRoleBinding names it in. A ClusterRole with `aggregationRule`
holds the rules of every ClusterRole whose `labels` match one of its `clusterRoleSelectors`. Resolve
`aggregationRule.clusterRoleSelectors` against ClusterRole labels before deciding a ServiceAccount
cannot create CRDs. A rule counts for P3 and P4 only when it sits on a ClusterRole the first block
printed and a ClusterRoleBinding grants to the ServiceAccount, aggregation members included, its
`apiGroups` holds `apiextensions.k8s.io` or `*`, and its `resources` names
`customresourcedefinitions` explicitly. A `*` verb counts as `create`, `update` and `patch`.
Kubernetes cannot scope `create` by name, so a chart's `resourceNames` usually sit on a separate
`update` / `patch` rule beside an unscoped `create` rule: read every CRD rule the ServiceAccount is
bound to. A `resources: ['*']` grant, and a binding to `cluster-admin` or to any ClusterRole the
first block did not print, is broad RBAC, not evidence of CRD delivery: it is never P3 or P4, and
earns one notes line at most. A Job with no `serviceAccountName` runs as `default`, which the chart
rarely binds.

**The patterns, first match wins:**

| Pattern | Matches | Groups (`groupsFrom`) |
|---|---|---|
| **P2** (deterministic) | a Job with `helm.sh/hook` mounts a ConfigMap (`volumes[].configMap.name`, or a `projected` source) whose payload holds `kind: CustomResourceDefinition` manifests, or is bzip2/gzip the pod cannot decode while the hook's RBAC lists CRD `resourceNames` | the decoded manifests (`configmap-payload`), or the hook RBAC's `resourceNames` when the pod cannot decode (`rbac-resourceNames`) |
| lifecycle | a hook that acts on CRDs without delivering them: stored-version migration, pre-delete cleanup | none |
| **P3** (heuristic) | a hook Job whose phases include `pre-install` or `pre-upgrade`, whose ServiceAccount may create, update or patch CRDs, and whose mounted ConfigMaps decode to no CRD. A bzip2/gzip payload the pod cannot decode, on a hook whose RBAC lists no CRD `resourceNames`, is neither P2 nor P3 | the chart's own rendered CRD set (`proxy:release-crds`); an observation, not a proof |
| **P4** (heuristic) | a Deployment, DaemonSet or StatefulSet, never a hook, whose ServiceAccount may **create** CRDs | the `resourceNames` of any CRD rule bound to that ServiceAccount (`rbac-resourceNames`), else `agent-only` |
| patch-only | update or patch on CRDs with no create: caBundle injection, not delivery | none; never P4 |
| none | a hook Job whose ServiceAccount has no CRD write right | none |

The group of a `resourceNames` entry is everything after its first `.`
(`servicemonitors.monitoring.coreos.com` is `monitoring.coreos.com`).

**Decode a P2 payload with tools the pod allows.** Check for the decompressor first:

```bash
command -v base64 bzcat gzip
```

Then decode the one key the sniff named, as it printed it. It prints one `<crdName> <version>` line
for every version each CRD in the payload lists, served or not. Set `<decompress>` from the sniff:
`bzcat` for a `Qlpo` value and `gzip -dc` for an `H4sI` one. For plain base64, delete the
`| <decompress>` stage, so `base64 -d` feeds the second `awk` directly.

The ConfigMap name and key come from the render, which the chart controls, so they are data and
never shell source. Substitute them only inside the single quotes below, and only when the name
matches `^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$` and the key matches `^[-._a-zA-Z0-9]+$`, the charsets
Kubernetes itself enforces. A name or key that fails its pattern is not a real one: decode nothing,
and give the Job and the ConfigMap one `unresolved` line.

```bash
helm template <release> "<targetChartDir>" -f "<valuesFile>" --include-crds \
  | awk -v cm='<configMapName>' -v key='<payloadKey>' '/^---/ { kind = ""; name = "" } /^kind:/ { kind = $2 } kind == "ConfigMap" && name == "" && /^[[:space:]]+name:/ { name = $2 } kind == "ConfigMap" && name == cm && $1 == key ":" { print $2 }' \
  | base64 -d | <decompress> \
  | awk '
      function ind() { match($0, /^ */); return RLENGTH }
      function emit(s) { gsub(/["\047]/, "", s); if (s ~ /^[a-z]([-a-z0-9]*[a-z0-9])?$/) v[++nv] = s }
      function flush(  i) { if (crd && nm ~ /[.]/) for (i = 1; i <= nv; i++) print nm, v[i]; crd = 0; nm = ""; nv = 0; vi = -1 }
      BEGIN { flush() }
      /^---/ { flush(); next }
      /^[[:space:]]*$/ || /^[[:space:]]*#/ { next }
      /^[^[:space:]-]/ { top = $1; ci = -1; vi = -1; if ($0 ~ /^kind:[[:space:]]+CustomResourceDefinition[[:space:]]*$/) crd = 1; next }
      ci < 0 { ci = ind() }
      top == "metadata:" && ind() == ci && $1 == "name:" { nm = $2; next }
      top == "spec:" && ind() == ci && $1 == "versions:" { vi = ci; di = -1; next }
      vi < 0 { next }
      ind() < vi || (ind() == vi && $1 != "-") { vi = -1; next }
      di < 0 && $1 == "-" { di = ind() }
      ind() == di && $1 == "-" { match($0, /^ *- */); ki = RLENGTH; if ($2 == "name:") emit($3); next }
      ind() == ki && $1 == "name:" { emit($2) }
      END { flush() }'
```

The second `awk` reads a version only from `spec.versions[].name`, at the key column of a
`versions` list item: a `name: v2` under `additionalPrinterColumns` or the schema is not a
version. It prints a CRD only when its `metadata.name` holds a `.` and only versions that are
DNS-1035 labels, so a payload it cannot parse prints nothing rather than a guessed requirement.

- A payload CRD's group is the suffix of its `metadata.name` after the first `.`, which is
  `<plural>.<group>`. Never count `group:` lines: a payload's schemas carry deeper `group:` keys
  that are not CRD groups.
- When `command -v` finds no `bzcat` (or no `gzip` for a gzip value), do not try another
  decompressor. Take the groups from the hook's ClusterRole `resourceNames`. When the hook's
  rules list no `resourceNames` either, the payload is unreadable: the Job is neither P2 nor P3,
  no row's `reason` changes, and the only output is one `unresolved` line naming the Job and the
  ConfigMap.
- Never write the payload to a file, and never reach for an interpreter to decode it.

**What each pattern does to the output.** Heuristic findings **never** change `delivery` or
`applies_on_helm_upgrade`. Those stay what Step 1 and the Step 2 render rule give, which is file
truth.

| Pattern | Row effect | `unresolved` |
|---|---|---|
| P2 | On each decoded group/version that is already a row, add a `chart-file` evidence entry whose `ref` is the ConfigMap's `# Source:` path. Append to `reason`: `P2 (deterministic): hook Job <name> (<phases>) re-applies this CRD from ConfigMap <cm> (<encoding>; groups from configmap-payload)`, or `rbac-resourceNames` when the pod could not decode. | One line per decoded group/version that is **not** a row: Job, ConfigMap, group, versions. |
| P3 | On each release-CRD row of the proxy set, append to `reason`: `P3 (heuristic): hook Job <name> (<phases>) may <when> this CRD from its image; groups are proxy:release-crds, not proven`. `<phases>` is the Job's `helm.sh/hook` value. `<when>` is `re-apply on upgrade` only when the phases include `pre-upgrade`, else `apply at install, not on upgrade`: a `pre-install`-only Job never runs on `helm upgrade`. | One line per P3 Job: Job, image, command, `heuristic`, and the groups the Step 5 upstream lookup named that are not rows. A Job whose named groups are all rows gets no line; Hook delivery still lists it. |
| P4 with `resourceNames` | A group that is already a row: append `P4 (heuristic)` and the workload name to `reason`. Attribution stays what Step 5 gives the row, `this-chart` included when a file ships the CRD: P4 never changes it. | One line per P4 workload naming its `rbac-resourceNames` groups that are not rows. |
| P4 `agent-only` | none | One line per workload, `groupsFrom agent-only`, plus the groups the Step 5 upstream lookup named that are not rows. Name groups only when a fetched page names them. A workload whose named groups are all rows gets no line; Hook delivery still lists it. |
| patch-only, lifecycle, none | none | none; a notes line at most |

A hook, init container or script that applies CRDs and matches none of the patterns stays in
`unresolved`, as before.

## Step 3 — Filter the built-in groups

Drop every `(group, version)` that the Kubernetes API itself serves. Use this **closed list** —
never a `*.k8s.io` suffix rule, because `gateway.networking.k8s.io` and `snapshot.storage.k8s.io`
are CRD groups:

| Built-in groups |
|---|
| core (`apiVersion: v1`, no group), `admissionregistration.k8s.io`, `apiextensions.k8s.io`, `apiregistration.k8s.io`, `apps`, `authentication.k8s.io`, `authorization.k8s.io` |
| `autoscaling`, `batch`, `certificates.k8s.io`, `coordination.k8s.io`, `discovery.k8s.io`, `events.k8s.io`, `extensions`, `flowcontrol.apiserver.k8s.io` |
| `internal.apiserver.k8s.io`, `networking.k8s.io`, `node.k8s.io`, `policy`, `rbac.authorization.k8s.io`, `resource.k8s.io`, `scheduling.k8s.io`, `storage.k8s.io`, `storagemigration.k8s.io` |

```bash
helm template <release> "<targetChartDir>" -f "<valuesFile>" --include-crds \
  | awk '/^apiVersion:/ { print $2 }' | sort -u
```

A remaining group that the chart itself serves through an `APIService` (`kind: APIService`,
`spec.group`) is an aggregated API, not a CRD. It goes in `unresolved`, not in `requirements`.

## Step 4 — Gated usage

The render only shows what chart defaults (or the given values) switch on. Find the non-built-in
`apiVersion:` lines that exist in templates but did not render:

```bash
grep -rn -E '^[[:space:]]*apiVersion:[[:space:]]*[a-z0-9.-]+[.][a-z]+/' "<targetChartDir>/templates" "<targetChartDir>/charts" 2>/dev/null
grep -rn -B3 -E '^[[:space:]]*apiVersion:' "<targetChartDir>/templates" | grep -E '[{][{]-?[[:space:]]*if'
```

- For each group/version found here but not in the Step 2 render: `rendered: false`, and
  `gated_by` = the values path of the enclosing `{{ if .Values.x }}` when it is literal (for
  example `.Values.metrics.serviceMonitor.enabled`).
- An `apiVersion:` whose value is itself a template expression (`{{ ... }}`) cannot be resolved
  statically: put it in `unresolved`.
- `.Capabilities.APIVersions.Has "<group>/<version>"` guards are gating too: record the row with
  `rendered: false` and name the guard in `reason`.

## Step 5 — Provider attribution, in order

1. **Shipped in the tree** (Step 1 or a rendered CRD): `this-chart` or `subchart`, with its
   `delivery` and `applies_on_helm_upgrade` (both required). Stop here.
2. **Otherwise, cite a source**, checking in this order and stopping at the first that names a
   provider:
   1. `Chart.yaml` annotations and `dependencies` (a `condition: crds.enabled`-style toggle, an
      `artifacthub.io/crds` or `…/prerequisites` annotation)
   2. the chart's `README.md` Prerequisites / Requirements section
   3. `values.yaml` comments at the gate found in Step 4
   4. `templates/NOTES.txt`
   5. upstream docs reached through `Chart.yaml` `home` / `sources` (WebFetch), or the
      provider's install docs. Find a provider page with WebSearch or from a URL a chart file
      names; never fetch a deep link you composed yourself. **This step is mandatory for every
      row 1–4 did not cite**, a row whose object comes from the operator's values file
      (`extraObjects` and similar) included: the provider's install docs are a valid citation
      for it even though no chart file is. Skipping it is not an option the schema offers.

   ```bash
   grep -n -E '^(home|sources|annotations):|^  - |crds|prerequisite|operator' "<targetChartDir>/Chart.yaml"
   grep -n -i -E 'prerequisite|requirement|crd|operator|cert-manager|prometheus' "<targetChartDir>/README.md"
   grep -n -i -E 'crd|operator|servicemonitor|podmonitor|certificate' "<targetChartDir>/values.yaml"
   ```

   A cited source gives provider `external` with `provider_name`, an `evidence` entry naming it
   (`chart-file`, `chart-readme`, `chart-values`, `upstream-docs` or `release-notes`, with the path
   or URL as `ref` and `names_provider: true`), and `min_provider_version` **only** if that source
   states one. Set `names_provider` only when the text at `ref` names `provider_name` as the
   provider; a template or rendered manifest that merely uses the CRD names nobody, so never set it
   on `rendered-manifest` or `anchor` (the schema refuses both).
3. **Otherwise the row is `unknown`.** Put the anchor below in `suggested_provider` when the group
   is on it, and add an evidence entry `{source: anchor, ref: <group>}` so the guess is visible as
   one. It is never promoted to `external`, and neither is a row whose only evidence is the render.

| Group | Suggested provider |
|---|---|
| `monitoring.coreos.com` | prometheus-operator |
| `cert-manager.io`, `acme.cert-manager.io` | cert-manager |
| `gateway.networking.k8s.io` | Gateway API (SIG-Network) |
| `snapshot.storage.k8s.io` | external-snapshotter |
| `external-secrets.io` | external-secrets |
| `keda.sh` | KEDA |
| `networking.istio.io`, `security.istio.io` | Istio |
| `argoproj.io` | Argo |

This list is prioritization only, and it is dated the day it was written. It tells you where to
look first; it is not a citation.

**Step 2b's heuristic findings owe an upstream lookup too.** For every P3 hook Job and every
`agent-only` P4 workload, look up which CRD groups its image or binary installs: the operator's
docs or source, found with WebSearch or from a URL a chart file names. This is mandatory, like
step 5 above. Name a group in the `unresolved` line only when a fetched page names it and it is
not a row; when the lookup named none, say so and list the URLs checked. It never creates or
re-attributes a row.

**Every `unknown` row records its lookup** in `upstream_lookup` (required on `unknown`, refused on
every other provider):

- `no-citation`: a page or a search answered and nothing it said names a provider — a 404 and a
  moved page included. Add one evidence entry per URL checked, `{source: upstream-docs, ref: <url>}`
  (or `release-notes`), **without** `names_provider`; the schema refuses `no-citation` with no
  such entry.
- `unreachable`: **no egress, no guess.** WebFetch / WebSearch failed on network, DNS, timeout or a
  sandbox refusal, so the step could not run; a warning names the unreachable source.

There is no value for a lookup you did not try. The platform counts the run's own WebFetch and
WebSearch calls and marks the artifact `suspect` when rows claim a lookup or cite upstream docs
while that count is zero.

## Step 6 — Assemble

- De-duplicate to **one row per `(group, version)`**, merging `kinds`. A CRD shipped by the chart
  and also used by its objects is one row, provider `this-chart`/`subchart`.
- `version` is the version the chart's objects use; for a shipped CRD no object uses, its storage
  version.
- Every row carries `evidence` (at least one) and a `reason`.
- Fill `counts` — `this_chart`, `subchart`, `external`, `unknown` — from the rows, and check that
  they sum to the number of rows.
- Write `unresolved`: only what a static read could not resolve — a templated `apiVersion`, a CRD
  applied by a hook Job, an init container or a `kubectl apply` inside a script that no Step 2b
  pattern explains, the Step 2b lines for P2/P3/P4 findings that are not rows, an unreadable P2
  payload, an aggregated API (`APIService`), a render failure, an unreadable packaged subchart.
  **Never** a group/version that is already a row (an `unknown` row is answered, not unresolved),
  and never a statement that something was NOT found ("no hook Job found") — that goes in the
  report's notes.
  A CRD file that carries `helm.sh/hook` is still a row (`delivery: hook`); say in its `reason` that
  its lifecycle follows the hook, not the release.
- `status`: `success` whenever the inventory or the render produced anything. `blocked` only when
  both produced nothing.
- `confidence` measures what the survey could establish. It never depends on how many rows stayed
  `unknown`, because `unknown` is a legitimate answer. The first rule that matches wins:
  - `low`: egress was unavailable, meaning **every** WebFetch / WebSearch failed on network, DNS,
    timeout or a sandbox refusal, and at least one row reached step 5 of the attribution order.
  - `medium`: the render failed so only the Step 1 inventory backs the rows, or a templated
    `apiVersion` stayed unresolved and could name a non-built-in group.
  - `high`: everything else.

  A fetch that got an answer, such as a 404, never lowers `confidence`. Neither does a row whose
  object comes from the operator's values file (`extraObjects` and similar), which no chart file
  can attribute. Nor does a P2 payload the pod could not decode whose groups came from the hook's
  `resourceNames`, or a heuristic P3/P4 finding. The platform flags a `low` artifact `suspect`, so
  `low` must mean that the survey itself is in doubt.
