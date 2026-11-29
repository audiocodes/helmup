# Helm Upgrade Configuration — Claude Code Agents

A **Claude Code customization package** for safe, offline Helm chart upgrades.
It ships an orchestrator plus nine specialist agents and eleven skills that automate the full upgrade lifecycle — version
discovery → change analysis → values migration → validation → replacing deployed chart directories —
without running `helm install`, `helm upgrade`, or `kubectl` against a live cluster.

All output is GitOps-ready: chart directories and generated values files that your CD tooling
(ArgoCD, Flux, etc.) can pick up and apply.

**Usage**: run `/helm-upgrade <what you want>` (e.g. `/helm-upgrade upgrade langfuse to latest`),
or with no arguments for a status report across all managed charts. The command delegates to the
`helm-upgrade` orchestrator agent below.

`/helm-watch [chart]` is a notify-only companion: it checks managed charts for newer upstream
versions, stays silent when there is nothing new, and never advances the pipeline. Pair it with
`/loop 12h /helm-watch` to be told about upstream releases instead of going to look.

---

## Agent Pipeline

```
                              ┌─────────────────────────────┐
            User request      │        helm-upgrade          │
          ─────────────────►  │        (Orchestrator)        │
                              └──────────────┬──────────────┘
                                             │
              ┌──────────────────────────────┼──────────────────────────────┐
              │ profile missing?             │ find versions                │ review / prepare / apply
              ▼                             ▼                              ▼
  ┌─────────────────────┐      ┌─────────────────────┐      ┌──────────────────────────────┐
  │    helm-profile      │      │    helm-scout        │      │       helm-analyzer          │
  │  Create profile     │      │  Version discovery   │      │  Read-only diff & impact     │
  │  (once per chart)   │      │  helm search / tags  │      │  BREAKING/ADDITIVE/COSMETIC  │
  └──────────┬──────────┘      └──────────┬───────────┘      └──────────────┬───────────────┘
             │ profile created            │                                 │
             └───────────────────────────►│                                 │
                                          │ version chosen                  │ changes reviewed
                                          │◄────────────────────────────────┘
                                          │ (or skip analysis)
                                          ▼
                              ┌─────────────────────────────────────────────────┐
                              │                  helm-prepare                    │
                              │  Extract → Diff → Migrate → Cross-check → Validate │
                              │  Writes to upgrade/ dir and generated values only │
                              └──────────────────────────┬──────────────────────┘
                                                         │ prep complete
                                                         ▼
                              ┌─────────────────────────────────────────────────┐
                              │        helm-feature-review  (optional)           │
                              │  Analyze ADDITIVE changes + release notes        │
                              │  Score relevance → user picks → apply to values  │
                              └────────────┬─────────────────────┬──────────────┘
                                           │                     │
                         features adopted  │                     │ no features (skip)
                                           │                     │
                                           ▼                     │
                              ┌──────────────────────────┐       │
                              │  Re-run helm-prepare     │       │
                              │  (tail: migrate →        │       │
                              │   cross-check → validate)│       │
                              └────────────┬─────────────┘       │
                                           │ re-validated        │
                                           ▼                     ▼
                              ┌─────────────────────────────────────────────────┐
                              │              helm-update-config                  │
                              │  Standard:  backup-rename + copy chart           │
                              │  Git-repo:  rsync in-place, user commits         │
                              │  Requires explicit "yes" per environment         │
                              └─────────────────────────────────────────────────┘
```

---

## Agent Responsibilities

| Agent | Role | Writes? |
|-------|------|---------|
| `helm-upgrade` | Routes the user to the right specialist; inspects workspace state to determine pipeline progress and suggest the next step; supports multi-chart batch upgrades | No |
| `helm-profile` | Creates `.claude/profiles/<chart>.yaml` — the single source of truth for all pipeline config | One profile file |
| `helm-scout` | Enumerates every upstream version from the deployed one to latest (`discover.sh --list-span`; git tags as fallback) | No |
| `helm-analyzer` | Diffs two chart versions using `helm show values` and git; categorizes BREAKING / ADDITIVE / COSMETIC changes | No |
| `helm-prepare` | Extracts chart, diffs templates, migrates values, cross-checks breaking changes, validates | `upgrade/` dir + generated values only |
| `helm-feature-review` | Analyzes ADDITIVE changes + release notes; scores relevance; applies approved features to migrated values (optional step) | Migrated values only (`upgrade/` draft: no ledger pair; chartDir-resident values file: `feature-apply` pair) |
| `helm-k8s-compat` | Static Kubernetes compatibility survey: resolves the target chart's `kubeVersion` floor across chart + subcharts, and classifies each rendered `apiVersion`/`kind` as current / deprecated / removed. Never contacts a cluster (optional step) | No |
| `helm-crd-analyzer` | Static CRD requirements survey: one row per CRD group/version the target chart ships or uses, whether it rendered, and who is meant to provide it (this chart, a subchart, an external operator named by a cited source, or `unknown`). Never contacts a cluster (optional step) | No |
| `helm-update-config` | **Standard mode**: backup-rename current chart dir, copy in extracted chart and new values. **Git-repo mode**: rsync files in-place when `chartDir` contains `.git/` — user commits the diff | Deployed chart dirs (highest risk) |

### Profile-First Gate

Every agent except `helm-profile` checks for `.claude/profiles/<chart-name>.yaml` before doing
anything. If the profile is missing it stops immediately and routes the user to `helm-profile`.

### State Detection & Resume

`helm-upgrade` inspects workspace state on every invocation — profiles, extracted chart dirs,
generated values files, and report files — to determine how far the pipeline has already progressed
and suggest the **next logical step** rather than restarting from the beginning. This means a
partially completed upgrade can be resumed at the correct stage without manual bookkeeping.

### Multi-Chart Support

When multiple profiles exist under `.claude/profiles/`, `helm-upgrade` can list all managed
charts with their per-chart pipeline status and run batch upgrades sequentially — one chart
completed fully before the next begins.

### Report Export

Every agent that produces a report (`helm-scout`, `helm-analyzer`, `helm-prepare`,
`helm-feature-review`, `helm-k8s-compat`, `helm-crd-analyzer`, `helm-update-config`) offers to save it to:

```
upgrade/reports/<chart>-<stage>-<version>-<date>.md
```

Export is **never automatic by default** — it requires explicit user confirmation, or a
pre-authorization (`[EXPORT-ALL]`, or the conductor's ask-once at the start of a multi-stage
run) which then covers report file writes for the whole run. It never authorizes a mutation.

---

## Skill Connection Map

Each agent delegates detailed procedures to one or more skills:

| Skill | Used By | What It Does |
|-------|---------|--------------|
| `helm-profile-create` | `helm-profile` | Auto-inspects upstream chart; generates profile YAML |
| `helm-version-check` | `helm-scout` | Zero-config scan of wrapper `Chart.yaml` dependencies |
| `helm-chart-discover` | `helm-scout` | Enumerates the deployed→latest version span, and resolves an appVersion to the chart version(s) carrying it — including stating when none does |
| `helm-chart-extract` | `helm-prepare` | `helm pull --untar` into `upgrade/<chart>-<version>/` |
| `helm-chart-diff` | `helm-analyzer`, `helm-prepare` | Template, values, Chart.yaml, and CRD diffs + rendered container image diff |
| `helm-values-migrate` | `helm-prepare` | Applies declarative rules (set / remove / preserve / add-upstream-stubs) |
| `helm-migration-crosscheck` | `helm-prepare`, `helm-feature-review` | Verifies every breaking-change action was addressed |
| `helm-validate` | `helm-prepare`, `helm-feature-review`, `helm-k8s-compat`, `helm-crd-analyzer`, `helm-update-config` | `helm lint` + `helm template` + secrets / domain / image checks |
| `helm-crd-sources` | `helm-crd-analyzer` | Shipped-CRD inventory (`crd-delivery.sh`) + render + built-in group filter + gated usage + cited provider attribution, one row per CRD group/version |
| `helm-feature-analyze` | `helm-feature-review` | Collects ADDITIVE changes; scores relevance; fetches release notes |
| `helm-feature-apply` | `helm-feature-review` | Inserts approved features into migrated values; validates + cross-checks |
| `helm-chart-update` | `helm-update-config` | Backup-via-rename, copy chart, copy values |

Shared helpers live in `.claude/skills/shared/`:
- `config-schema.yaml` — canonical profile YAML schema
- `helm-repo.sh` — idempotent `helm repo add/update` helper sourced by all scripts

---

## Safety Rules

- **Helm CLI first** — `helm pull / show / search` preferred; git is fallback only
- **No cluster mutations** — `kubectl` and `helm install/upgrade/delete` are prohibited everywhere
- **Scoped writes** — `helm-prepare` only writes to `upgrade/`; deployed dirs are untouched until `helm-update-config`
- **Explicit confirmation** — `helm-update-config` requires a "yes" per environment before any mutation
- **No deletes** — current chart dirs are renamed to a backup, never removed
- **Git-repo dirs never moved** — if `chartDir` contains `.git/`, `helm-update-config` syncs files in-place via rsync (excluding `.git*` and `values-*.yaml`) instead of backup+replace; the user is responsible for committing the changes
- **Atomic script writes** — all shell scripts write to a temp file first then `mv` into place; `trap` handlers remove temp files on interruption

---

## File Layout

```
CLAUDE.md                     ← always-on Claude Code project context (repo root)
.claude/
  agents/                    ← *.md  (one per specialist)
  commands/                  ← *.md  (slash commands: /helm-upgrade, /helm-watch)
  skills/
    <skill-name>/SKILL.md    ← procedure + script references
    <skill-name>/scripts/    ← shell scripts
    shared/
      config-schema.yaml
      helm-repo.sh
  profiles/                  ← runtime: <chart-name>.yaml per managed chart
  README.md                  ← this file
```
