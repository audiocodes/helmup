# <dependency> <current> → <target> (<chart-dir>)

- **Date**: YYYY-MM-DD
- **Result**: applied | applied (values only) | cancelled | not applied (non-interactive run)
- **Cluster**: `<context>` (read-only), Kubernetes <version> | offline
- **Versions in between**: <N> (from the span listing) — major jump: yes/no
- **Gap**: <GAP_LINE from helmup-gap, as printed>

## Breaking changes and how they were handled

| Finding | Where | Action |
| --- | --- | --- |
| `installCRDs` deprecated upstream | values.yaml | moved to `crds.enabled: true` |
| default `enableCertificateOwnerRef` false -> true (boolean flip, inherited) | chart default | counted in the summary line, listed under Changed defaults |

## Changes made

| File | Key | Old | New | Why |
| --- | --- | --- | --- | --- |
| Chart.yaml | dependencies[cert-manager].version | v1.14.5 | v1.21.2 | upgrade |

## Recorded in the chart

| File | Marker |
| --- | --- |
| values.yaml | summary line: <n> upstream defaults changed (<i> image tags, <f> boolean flips, <o> other) |
| values.yaml | <placed> inherited image lines, e.g. `dex.image.tag v2.45.1 -> v2.46.1 (inherited)` above `dex:` |
| values-prod.yaml | <pins> stale pins, e.g. `upstream default tag v1.0 -> v1.2, pin kept` above `image.tag` |
| values.yaml | tag bumped from v3.4.6, above `global.image.tag` |
| values.yaml | ignored key `installCRDs` |

## Changed defaults (inherited)

<Every DEFAULTS_CHANGED row of the staged-files values diff from SKILL.md Step 6, in full, one
per line, as printed: their count is the summary line's <n>. "none" when there are none.>

<The next three sections only with --interactive; leave them out of a minimum run's report.>

## Pinned values

| Key | File | Value | Source |
| --- | --- | --- | --- |
| `cert-manager.webhook.timeoutSeconds` | values.yaml | `10` | default changed 10 -> 30, old value from `<old>/values.yaml` |

## Adopted options

| Key | File | Value | Source |
| --- | --- | --- | --- |
| `cert-manager.webhook.serviceIPFamilyPolicy` | values-prod.yaml | `PreferDualStack` | F7 HIGH, comment in `<new>/values.yaml` |

## New options not adopted

| Key | File | Value | Source |
| --- | --- | --- | --- |
| `cert-manager.webhook.runtimeClassName` | values-prod.yaml | `""` (default) | F5 HIGH, default is fine |

## Validation

| Values file | Result | Warnings | Rendered resources added / removed |
| --- | --- | --- | --- |
| values-prod.yaml | pass | 1 | + Service/cert-manager-cainjector |

## Images

<CHANGED / ADDED / REMOVED lines from the image diff>

## CRDs

<CRD delivery rows, and whether Helm will upgrade them (crds/ is never upgraded by Helm)>
<every helmup-crd-delivery warning, verbatim: what it names was not compared>

## Cluster checks (read-only)

- Kubernetes version vs chart `kubeVersion`: …
- API versions in the new manifests not served by the cluster: none | …
- Release `<name>` in `<namespace>`: revision …, chart …
- Values drift between the cluster and the repo (redacted): none | …

## Worth a manual look

- …

## Notes

- Comments and key order were preserved under the helmup migration rules; `git diff` shows
  exactly what changed.
- Nothing was deployed. Review with `git diff`, commit, and let your GitOps flow roll it out.
