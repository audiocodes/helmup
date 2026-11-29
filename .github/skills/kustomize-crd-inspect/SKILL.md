---
name: kustomize-crd-inspect
description: Find which version of a CRD a non-Helm Argo CD Application pins, and which file pins it — kustomize CRD version, pinned CRD version, which file pins the CRD, argo kustomize app, gateway-api CRDs ref, releases/download CRD bundle, kustomize helmCharts version, CRD bundle-version annotation, CRD provider, non-Helm Argo Application (kustomize, directory, plugin). Read-only and offline — no clone, no fetch, no render, no network. Use when: which kustomize app provides this CRD, what version of the CRDs does this argo app install, where is the CRD version pinned.
---

# Skill: kustomize-crd-inspect

## Purpose

Answer "which version of these CRDs does this non-Helm Argo Application install, and which line
in which file decides it". The platform records such apps as **CRD provider candidates** — never
releases — and hands you where to look; this skill reads the pin out of a checkout. It never
resolves anything over the network and never renders kustomize.

## Inputs

All three come from one provider row: `GET /api/v1/clusters/{id}/crds` → `providers[]`.

| Input | From the row | Used as |
| --- | --- | --- |
| A local checkout of `repoUrl` at `syncRevision` | `repoUrl`, `syncRevision` | `<repo-root>` |
| The app's path inside it | `path` | `<app-path>` |
| The tracked ref | `targetRevision` | `--target-revision` |

**The skill never clones.** The caller provides the checkout. If there is none, say so and stop;
do not fetch one. A checkout at a different commit than `syncRevision` answers a different
question — state which commit you read.

## Step 1 — Run the script

```bash
bash .claude/skills/kustomize-crd-inspect/scripts/kustomize-pins.sh <repo-root> <app-path> --target-revision <targetRevision>
```

It walks `<app-path>`: a `kustomization.yaml` / `kustomization.yml` / `Kustomization` is parsed
for `resources:`, `bases:`, `components:`, `crds:` and `helmCharts:`, local entries are followed
(directories recursively, files scanned), and remote entries are reported. With no kustomization
the directory is read as argo's `directory` source: its own `*.yaml`, `*.yml` and `*.json`, not
recursive. Depth is capped at 10, and nothing outside `<repo-root>` is ever read, symlinks
included.

Output, tab-separated on stdout:

| Row | Fields |
| --- | --- |
| `PIN` | `<kind>` `<version>` `<file>:<line>` `<ref>` |
| `SKIP` | `<file>:<line>` `<entry>` `<reason>` — `missing`, `escapes-root` or `depth` |
| `PINS_COUNT=<n>` | always the last line; equals the number of `PIN` rows |

| Kind | Found at | `<ref>` |
| --- | --- | --- |
| `target-revision` | `Application:spec.source.targetRevision` — only when it is not a 40-hex SHA, `HEAD` or empty | `path=<app-path>` |
| `remote-ref` | a remote entry's `?ref=`; `unpinned` when it has none | the entry |
| `release-url` | a `/releases/download/<tag>/` URL | the entry |
| `helm-chart` | `helmCharts[].version`; `unpinned` when absent | `name=<chart> repo=<repo>` |
| `bundle-annotation` | an allowlisted annotation or label on a local CRD manifest | `group=<spec.group> key=<key>` |

The `bundle-annotation` allowlist is exactly `discovery.crdBundleVersionKeys`:
`gateway.networking.k8s.io/bundle-version`, `gateway.networking.k8s.io/channel`,
`operator.prometheus.io/version`, `app.kubernetes.io/version`, `helm.sh/chart`.
`controller-gen.kubebuilder.io/version` is deliberately absent — it versions the generator.

Exit codes: `0` ok (zero pins included), `2` did not run (bad arguments, root or path missing, path
outside the root), `3` partial (at least one `SKIP`). On `3`, report the SKIPs: a pin behind a
missing or escaping entry was not read.

## Step 2 — Report

One table, one row per `PIN`:

| CRD group | Pin kind | Version | File:line | Ref |
| --- | --- | --- | --- | --- |

**Attribution rule.** Only a `bundle-annotation` row ties a version to a CRD group mechanically,
because that file declares the CRD (`group=` is its `spec.group`). Every other kind is attributed
by URL or chart name, and must be written as `attributed by <reason>, not verified` in the CRD
group column — for example `gateway.networking.k8s.io (attributed by URL, not verified)`. Never
present a `remote-ref`, `release-url`, `helm-chart` or `target-revision` row as the CRD's
version without that qualifier.

An empty result is stated as `PINS_COUNT=0` — the app pins nothing this script can see — never as
silence and never as "no version".

## Rules

- **Do not `cat` whole manifests.** CRD files carry full OpenAPI schemas; quote only the
  `file:line` the script printed, with `sed -n '<line>p' <file>` when you need the line itself.
- **Read-only.** Nothing here writes, clones, fetches or renders.
- **No `SKIP` is silent.** Every one appears in the report with its reason.
