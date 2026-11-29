# Helm Upgrade Configuration

## What This Repo Is

A **VS Code Copilot customization package** for file-based Helm chart upgrade workflows.
It ships a set of custom agents and skills that automate the full upgrade lifecycle — from version
discovery through values migration to replacing deployed chart directories — without ever running
`helm install`, `helm upgrade`, or `kubectl` against a live cluster. All output is GitOps-ready
(chart directories + values files).

---

## Repo Layout

```
.github/
  agents/                  ← *.agent.md — one file per specialist agent
  skills/
    <skill-name>/SKILL.md  ← skill knowledge + procedure
    <skill-name>/scripts/  ← shell scripts invoked by agents
    shared/
      config-schema.yaml   ← canonical profile YAML schema
      helm-repo.sh         ← shared idempotent helm repo helper (sourced by scripts)
      state-scan.sh        ← single-call read-only pipeline-state report
      smoke-check.sh       ← portability lint + mirror-drift gate
  profiles/                ← created at runtime: <chart-name>.yaml per managed chart
  copilot-instructions.md  ← this file (always-on context summary — keep it concise)
```

Agents are the source of truth for routing logic and permitted commands.
Skills are the source of truth for step-by-step procedures and script invocations.

---

## Agents

| Agent                   | File                                   | Role                                                                             | Read/Write                                       |
| ----------------------- | -------------------------------------- | -------------------------------------------------------------------------------- | ------------------------------------------------ |
| `@helm-upgrade`        | `agents/helm-upgrade.agent.md`        | Orchestrator — routes to all others; never does work itself                     | Read-only                                        |
| `@helm-profile`        | `agents/helm-profile.agent.md`        | Creates/updates `.github/profiles/<chart>.yaml`                                | Write (one profile file)                         |
| `@helm-scout`          | `agents/helm-scout.agent.md`          | Discovers available upstream chart versions                                      | Read-only                                        |
| `@helm-analyzer`       | `agents/helm-analyzer.agent.md`       | Diffs two chart versions; categorizes BREAKING/ADDITIVE/COSMETIC changes         | Read-only                                        |
| `@helm-prepare`        | `agents/helm-prepare.agent.md`        | Full prep pipeline: extract → diff → migrate values → cross-check → validate | Write (`upgrade/` dir + generated values only) |
| `@helm-feature-review` | `agents/helm-feature-review.agent.md` | Identifies new features in target version; scores relevance; applies approved features to migrated values | Write (migrated values only — optional step) |
| `@helm-k8s-compat`     | `agents/helm-k8s-compat.agent.md`     | Static Kubernetes compatibility survey of the target chart: resolves the `kubeVersion` floor/ceiling across chart + subcharts, and classifies each rendered `apiVersion`/`kind` pair as current/deprecated/removed. Never contacts a cluster — the user makes the comparison | Read-only |
| `@helm-crd-analyzer`   | `agents/helm-crd-analyzer.agent.md`   | Static CRD requirements survey of the target chart: one row per CRD group/version it ships or uses, whether it rendered, and who is meant to provide it (`this-chart` / `subchart` / `external` with a citation / `unknown`). Never contacts a cluster | Read-only |
| `@helm-update-config`  | `agents/helm-update-config.agent.md`  | Applies the prepared upgrade to deployed chart dirs (backup-replace / sibling-dir / git-sync); repoints profile chartDir + stamps upgradeState after an end-of-run recheck | Write (deployed chart dirs + approved profile fields — highest risk) |
| `@helm-tf`             | `agents/helm-tf.agent.md`             | Terraform/OpenTofu `helm_release` upgrades: tfvars inventory + values-file sharing map → fork the values file per chart version → migrate/validate → `git apply` patch bumping ONE env. Off-pipeline; needs an IaC profile (`kind: terraform-iac`) | Write (`upgrade/tf/` only — the IaC checkout is read-only; the user applies the patch) |

---

## Pipeline Order

```
@helm-profile  →  @helm-scout  →  @helm-analyzer (optional)  →  @helm-prepare  →  @helm-feature-review (optional)  →  @helm-update-config
    (once)          (check)           (review changes)            (prep work)           (enrich values)                         (apply)
```

**Feature-adoption loop**: If `@helm-feature-review` applies new features to the migrated values
file, it hands back to `@helm-prepare` for a **verify-only re-run** (rule-conformance check →
cross-check → validate). **Never re-run Migrate** — regenerating values from the previous file
would erase the applied features. If no features are adopted, the pipeline continues directly to
`@helm-update-config`.

**Compatibility survey (off-pipeline)**: `@helm-k8s-compat` sits beside the chain rather than in it.
It runs any time the target version is known — after `@helm-scout` picks one, or after
`@helm-prepare` has extracted the chart, which is the higher-fidelity moment because the migrated
values are then available to render with. It is never a prerequisite for another agent, and skipping
it never invalidates the pipeline. It is **static**: it reads `Chart.yaml` and rendered manifests,
never a live cluster, so its output is "this chart requires `>= X` and uses N APIs removed as of Y",
never a verdict on the cluster the user runs.

**CRD requirements survey (off-pipeline)**: `@helm-crd-analyzer` sits beside the chain the same way.
It lists the CRD group/versions the target chart ships or uses and who is meant to provide each —
the chart itself, a subchart, or an external operator named by a cited source — and marks the rest
`unknown` rather than guessing. It is static: it never says whether a CRD is installed.

**Profile-first gate**: Every agent except `@helm-profile` must verify
`.github/profiles/<chart-name>.yaml` exists before doing any work. If the profile is missing, stop
and route the user to `@helm-profile`.

**State detection**: `@helm-upgrade` inspects workspace state with a single call to
`bash .github/skills/shared/state-scan.sh <chart>` (profiles, per-env chartDir versions, sibling
dirs, recorded `upgradeState`, extracted charts, generated values, reports) to determine pipeline
progress and suggest the **next logical step** rather than always restarting from the beginning.

**Multi-chart support**: When multiple profiles exist, `@helm-upgrade` can list managed charts,
report per-chart pipeline status, and process batch upgrades sequentially (one chart completed fully
before the next begins).

**Upgrade-state tracking**: Profiles carry an `upgradeState` block (schema in `config-schema.yaml`)
— per-env deployed `version`, `status` (pending/prepared/upgraded), `upgradedAt`, `adoptedFeatures`,
`liveValidated`. `status: upgraded` is stamped ONLY by `@helm-update-config` after its end-of-run
recheck confirms the new dir on disk. At every run start `@helm-upgrade` reconciles recorded state
against disk (state-scan shows both side by side) — mismatches are confirmed with the user, never
assumed. Multi-env upgrades continue from the lowest pending env, reusing the completed lower env's
`targetVersion` and `adoptedFeatures`; a higher env requires the lower env's `liveValidated`
user attestation (or an explicit override). Missing `upgradeState` / new schema fields are
backfilled automatically with disk-derived values during agent runs — agents never ask whether to
add them (content mismatches still ask).

---

## Agent Interaction & Confirmation

Copilot agents converse with the user directly and hand off to one another via their `handoffs:`
frontmatter — `@helm-upgrade` routes; each specialist does one stage and hands back. Confirmation is
therefore **native and conversational** (this stack has no hidden sub-agents and no PreToolUse hook,
so there is no approval-ledger or response-envelope machinery — that lives only on the Claude Code
side):

1. **Present-plan-then-yes for every mutation.** `@helm-update-config` (and `@helm-feature-review`
   when applying features) must present the full plan/diff and receive an explicit user "yes"
   before each environment's mutation — one confirmation per environment, in `deploymentOrder`.
2. **Render reports in full.** Report-producing agents return their COMPLETE report inline; never
   "see above" or an in-memory-only summary. Any count stated in a report must be derivable from an
   enumerated list in the same report.
3. **Read-only agents never write files** (`@helm-upgrade`, `@helm-scout`, `@helm-analyzer`,
   `@helm-k8s-compat`, `@helm-crd-analyzer`): they return the full report and the primary offers to save it — the save is
   a report-file write, not a self-write by the read-only agent.

### Report Export

Report-producing agents (`@helm-scout`, `@helm-analyzer`, `@helm-prepare`, `@helm-feature-review`,
`@helm-k8s-compat`, `@helm-crd-analyzer`, `@helm-update-config`) return their complete report. Canonical filename when
saved: `upgrade/reports/<chart>-<stage>-<version>-<date>.md` — stage is
`scout | analysis | prepare | features | k8s-compat | crd-requirements | update` (plus `version-report`, written by the
upstream-watch flow); version is the target chart version (analysis uses
`<oldVer>-to-<newVer>`); date is `YYYY-MM-DD`. Export is **never automatic by default**. When the
user pre-authorizes ("export all reports" or equivalent), an `[EXPORT-ALL]` marker lets
write-capable agents auto-save without re-asking (report files only — never mutations). If a
multi-stage run starts with no stated export preference, ask ONCE before the first report-producing
stage ("save automatically / ask per report / none") and apply the answer for the whole run.

---

## Skill ↔ Agent Connection Map

| Skill                         | Used By                                    | Key Script                   |
| ----------------------------- | ------------------------------------------ | ----------------------------- |
| `helm-profile-create`       | `@helm-profile`                          | `scripts/inspect-chart.sh` |
| `helm-version-check`        | `@helm-scout`                            | `scripts/version-check.sh` |
| `helm-chart-discover`       | `@helm-scout`                            | `scripts/discover.sh` (`--list-span` = the complete deployed→latest enumeration; `--list-recent` is capped and says so in its trailer); `scripts/listing-contract-test.sh` gates that trailer |
| `helm-chart-extract`        | `@helm-prepare`                          | `scripts/extract.sh`       |
| `helm-chart-diff`           | `@helm-analyzer`, `@helm-prepare`      | `scripts/image-diff.sh` (Step 4, rendered image diff — **both** agents; the analyzer's Allowed Commands grant it too); `scripts/silent-noop.sh` and `scripts/changed-defaults.sh` (Step 2 values walks); the rest of Steps 1-3 inline bash |
| `helm-values-migrate`       | `@helm-prepare`                          | inline agent logic           |
| `helm-migration-crosscheck` | `@helm-prepare`, `@helm-feature-review` | inline agent logic           |
| `helm-validate`             | `@helm-prepare`, `@helm-feature-review`, `@helm-k8s-compat`, `@helm-crd-analyzer`, `@helm-update-config` | `scripts/validate.sh` |
| `helm-crd-sources`          | `@helm-crd-analyzer`                     | `helm-chart-diff/scripts/crd-delivery.sh` (inventory mode) + inline bash + web |
| `helm-feature-analyze`      | `@helm-feature-review`                   | inline agent logic + web     |
| `helm-feature-apply`        | `@helm-feature-review`                   | inline agent logic           |
| `helm-chart-update`         | `@helm-update-config`                    | inline bash                  |
| `shared/helm-repo.sh`       | all scripts needing helm repo access       | sourced helper (10-min TTL index cache; `--force-refresh` bypass) |
| `shared/state-scan.sh`      | `@helm-upgrade` (single-call state detection) | read-only facts: profile, env versions, siblings, values, reports |
| `tf-helm-inventory`         | `@helm-tf`, `@helm-profile` (IaC profile check) | `shared/tfcheck.sh inventory` |
| `tf-helm-values`            | `@helm-tf`                               | `shared/tfcheck.sh fork-name\|fork-values` |
| `tf-helm-bump`              | `@helm-tf`                               | `shared/tfcheck.sh set-app`, `scripts/fmt-guard.sh` |
| `kustomize-crd-inspect`     | none yet (A18's `@helm-crd-analyzer`); operator ad hoc | `scripts/kustomize-pins.sh` — pinned CRD versions + file:line in a kustomize/directory checkout; exit 0 ok, 2 did not run, 3 partial |
| `shared/smoke-check.sh`     | maintenance (run after editing any **file** under `.github/skills/`) | bash-3.2/BSD portability lint (scripts **and** runnable ```bash blocks inside SKILL.md) + `grep -c \|\| echo` and unfiltered-`helm search repo` rules + mirror-drift gate |

---

## Safety Invariants

These apply to every agent and skill without exception:

1. **Helm CLI first** — always prefer `helm pull`, `helm show`, `helm search repo` over git cloning.
   Git is fallback only when the chart has no Helm repo or the version isn't published there.
2. **No cluster mutations** — `kubectl` and `helm install / upgrade / delete / uninstall / rollback`
   are prohibited in all agents and skills, as is `git push` — with one exception, which this
   stack has no hook to enforce and therefore states as a rule you must keep yourself:
   `git push <remote> <src>:refs/for/<branch>` is permitted. `refs/for/*` is Gerrit's review ref
   and updates no branch — it opens a change, or adds a patchset to one, that a human still
   reviews and submits. Everything that lands code stays prohibited: a branch push, a force push,
   a delete, a tag push, `--mirror`, and the `%submit` push option. Do not vote either (`%l=`).
   Never put a git global option before the push (`git -C dir push`, `-c`, `--git-dir`) or
   define an inline alias (`-c alias.*`); run the push from inside the repository.
   On the Claude Code side `.claude/hooks/guard-cluster-commands.sh` enforces exactly this; here
   it is prose, so the burden is on you — see the hook-absence note further down.
   That hook also lets the Claude Code session push a roadmap-only commit straight to master;
   that is not granted here.
   The one kubectl/helm exception is a **read that cannot print Secret content**, for a human's
   interactive session only — never an agent of the pipeline, which reads the materialized
   workspace: `kubectl get | describe | explain | top | events | api-resources | api-versions |
   version | auth can-i | config get-contexts | config current-context` and `helm list | history |
   get metadata`. Never name a Secret as the type, never pass `--raw`, `--flatten`, `--as`,
   `--token`, `--server` or `-f`/`-k`, never run kubectl behind `sudo`/`xargs`/`watch`/`bash -c`
   or with a `$VAR`/`$(…)`. `helm status` and `helm get values | manifest | all | hooks | notes`
   stay prohibited: they print rendered Secrets, user-supplied values or NOTES that may echo one.
   The helm prohibitions above hold however helm is reached: never run it behind a wrapper
   (`env`, `sudo`, `timeout`, `xargs`, `watch`, `nice`, `nohup`, `ssh`, `su -c`, `find -exec`,
   `eval`, `bash -c`), after a `VAR=value` prefix, inside `$(…)` (also within `${…}`) or a
   subshell, or fed to a shell on stdin. Never spell a git, helm, kubectl, tofu or terraform word
   with ANSI-C quoting (`$'…'`, except a commit message), never name a git or helm subcommand
   with a variable, substitution or glob (`helm $V`, `git pu?h`), never name a program with a
   glob (`/usr/local/bin/[h]elm`), and never make find's `{}`
   (quoted or not) the program of `-exec`, nor xargs's replace string (`xargs -I{} {}`,
   `xargs -I{} env {}`) the program or part of a shell string. Never put a `$VAR` in a `trap`
   or `watch` string, and never `source` or `.` a process substitution, a variable or stdin.
   Never run any program named by a `$VAR`, `${VAR}`, `$(…)` or backtick (nor pass one to `eval`,
   `env`, `sudo`, `xargs` or `bash -c`), never split a program name with quotes or a backslash
   (`he'l'm`), and never break a command name or its verb across a backslash-newline.
   `tofu` / `terraform` are prohibited on the same grounds, with two exceptions: `version`, and a
   `fmt` that writes no file (`fmt -`, `fmt -check`, `fmt -write=false`). `plan`, `refresh`,
   `init` and `state` read the live cloud and the state's secrets, `output` and `show` print
   state, and `apply`, `destroy` and `import` mutate. The rule holds behind a prefix (`env`,
   `sudo`, `timeout`, `xargs`, `$(…)`) and for the binary named by any path. Never pass a
   `$VAR` or `$(…)` to tofu, never bind it to a name (`cmd=tofu`), and give `fmt -` as the only
   input. `@helm-tf` edits
   tfvars only through `helmsman-tfcheck set-app` on a copy under `upgrade/`.
3. **Read-only agents stay read-only** — `@helm-upgrade`, `@helm-scout`, `@helm-analyzer`,
   `@helm-k8s-compat`, `@helm-crd-analyzer` never create, modify, or delete files (they return reports; the primary
   saves them). Same five the Agent Interaction section names — these two lists must not drift.
   That means no redirect to a file (`> f`, `>> f`, `2> f`; `/dev/null` and fd dups are fine), no
   `tee` to a file, no `cp`/`mv`/`rm`/`mkdir`/`touch`/`mktemp` or other write verb, no `sed -i`,
   no `gunzip`/`bunzip2`/`bzip2`/`gzexe`/`znew`/`zforce`/`bzip2recover`, and no `gzip` without a
   literal `-c` or with `GZIP` set (decode to stdout: `gzip -dc`, `bzcat`), no fetcher that
   saves files (`helm pull`, `curl -o`), and no `eval` or `bash -c`/`sh -c` string; a `$( )` or
   backtick inside an unquoted heredoc (`<<EOF`) runs, so quote the delimiter (`<<'EOF'`).
   Compare renders in memory with
   `diff <(helm template …) <(helm template …)`; if a check cannot run, report it as not run. On
   the Claude Code side `.claude/hooks/guard-read-only-agents.sh` refuses these; this stack has
   no hook, so here it is prose and the burden is on you.
4. **Prepare writes are scoped** — `@helm-prepare` may only write to `upgrade/` (extracted charts,
   reports) and generated values files. It never touches deployed chart directories.
5. **Explicit confirmation before mutations** — `@helm-update-config` presents the full plan and
   receives an explicit user "yes" before each environment's mutation. One confirmation per
   environment, following `deploymentOrder`.
6. **No backup deletion** — old chart dirs are never deleted: backup-replace backs up via `mv`;
   sibling-dir leaves the predecessor dir completely untouched (it IS the backup). The **deployed**
   `chartDir` is covered by the same invariant: `rm -rf` / `rm -r` / `rm -fr` of one is never
   permitted, under any circumstance or confirmation, and neither is mutating a `chartDir` that is
   a symbolic link — the path check that would authorize such a write cannot see where the link
   points. The same holds one level down: a write whose target is, or lies under, a symbolic link
   *inside* the deployed `chartDir` — `<chartDir>/templates/<link>/x.yaml` — is refused as well,
   because such a path is inside the guarded dir by name and may be anywhere on disk. On the
   Claude Code side `.claude/hooks/guard-deployed-dirs.sh` denies all three as an absolute floor
   in *every* posture, `auto` included; this stack has no hook, so here it is prose and the burden
   is on you.
7. **Deployment order enforced** — `@helm-update-config` always follows `profile.deploymentOrder`
   (typically lower environments first) and asks before proceeding to each next environment.
8. **Git-repo chart dirs are never moved/renamed** — if `environments.<env>.chartDir` contains a
   `.git/` directory, it is a user-managed git repository. `@helm-update-config` must sync files
   in-place (rsync, excluding `.git*` and `values-*.yaml`) instead of backup+replace. The user
   commits the changes themselves.
9. **Comment handling** — when writing or modifying values files:
   - **Preserve** existing user and provider comments unless a new version's logic makes them
     irrelevant (e.g., comment describes a workaround the new version fixes natively). Note
     removals in dry-run review.
   - **Add** new comments only when they originate from the upstream chart's `values.yaml` or
     explain a major breaking change. Keep ≤60 chars. No verbose attribution on routine additions.
   - **Deprecation markers** (`# deprecated <version>`) only when a `remove` rule fires on a key
     with a custom user value AND removal won't break chart logic. If it would break, suggest a
     migration instead.
   - **File structure stability** — never reorder sections, reformat indentation, or shift existing
     lines. Change only the specific value/key being acted upon. Minimize diff noise for reviewers.
   - **Stale comment detection** — flag comments referencing old versions or deprecated behavior
     in dry-run review; remove/update only with user consent.

**Script portability policy**: every script under `.github/skills/` must run on macOS `/bin/bash`
3.2 **and** modern bash, with BSD userland — no `declare -A`, no `mapfile`/`readarray`, no
`grep -P`, no `\s` in sed/grep/awk, `local` only inside functions; `set -euo pipefail` stays. Run
`bash .github/skills/shared/smoke-check.sh` after editing any **file** under the skills tree — the gate is `diff -rq` over the whole tree and also lints runnable ```bash blocks inside SKILL.md, so a prose-only edit is in scope too.

---

## Profile Schema

The profile YAML schema is fully documented in `.github/skills/shared/config-schema.yaml`.
Key top-level sections: `chart`, `upstream`, `extraction`, `valuesFile`, `backup`, `environments`,
`deploymentOrder`, `migration.rules`, `upgradeState`. Notable fields: `backup.strategy`
(`backup-replace | sibling-dir | git-sync`), `backup.dirPattern` (sibling-dir), `valuesFile.deployedName`
(filename generated values are copied to in the deployed dir).

Template variables available in rules and patterns: `{chart}`, `{chartVersion}`, `{appVersion}`,
`{env}`, `{env.domain}`, `{env.overrides.*}`.

---

## Maintenance Rules

> **Update this file whenever you change an agent or skill.**

| Change                          | What to update                                                                 |
| ------------------------------- | ------------------------------------------------------------------------------ |
| Add a new agent                 | Add a row to the Agents table; update `@helm-upgrade` handoffs               |
| Rename an agent                 | Update the filename, the Agents table, and all `handoffs:` that reference it |
| Add a new skill                 | Add a row to the Skill ↔ Agent map; update the agent that uses it             |
| Change a skill's script path    | Update the agent's Allowed Commands list and the map above                     |
| Add a new migration rule action | Update `config-schema.yaml` and `helm-values-migrate` SKILL.md             |
| Change pipeline order or gates  | Update Pipeline Order section above and `@helm-upgrade` agent                |
| Change comment handling policy  | Update Safety Invariant #9 above, `helm-values-migrate` SKILL.md, and `helm-feature-apply` SKILL.md |
| Change report export behavior   | Update the Report Export paragraph above and each report-producing agent's Report Export section |
| Change the update strategies    | Update `helm-chart-update` SKILL.md, `config-schema.yaml` (`backup.strategy`), and the `@helm-update-config` row above |
| Change upgrade-state tracking   | Update the Upgrade-state paragraph above, `config-schema.yaml` (`upgradeState`), `@helm-upgrade`, and `@helm-update-config` |
| Change a `valuesFile` / `searchLocations` constraint | Update `config-schema.yaml` (byte-mirrored with `.claude/skills/`), `helm-profile-create` SKILL.md, `helm-values-migrate` SKILL.md, and `@helm-prepare`. `searchLocations` is a READ list; the draft's write dir follows the draft-redirect rule |
| Edit any script under `.github/skills/` | Apply the identical change to the `.claude/skills/` mirror, then run `bash .github/skills/shared/smoke-check.sh` |

**Agents are maintained in parallel with the `.claude/agents/*.md` twins but are NOT byte-mirrored**
— they deliberately diverge by runtime (Copilot `tools:`/`handoffs:` frontmatter, `.github/` paths,
native conversational confirmation; the Claude side adds an approval-ledger, response envelope, and
a PreToolUse hook that this stack has no equivalent for). **Skills, however, ARE byte-mirrored**
between `.github/skills/` and `.claude/skills/`; `smoke-check.sh` fails on drift.

**Keep agent/skill `description:` frontmatter keyword-rich** — the description is how Copilot
discovers which agent or skill to load. Vague descriptions cause silent routing failures.

## Roadmap

This repo's missions are `docs/roadmap/missions/<slug>.md`, one file each, with the ID
`helmup:<slug>`. Deployment's `docs/roadmap/README.md` is the contract: the file format, how
cross-repo work splits into missions, and how each kind of edit lands. Flip a mission to
`horizon: done`, with its done note, in the same commit as the code that finishes it, and carry
`Roadmap-Id: helmup:<slug>` in that commit's trailers.

<!-- graft:start -->
## Graft — repo context graph

This repo is indexed in `graft/`: small linked markdown nodes that explain each
system and carry exact file:line spans, kept in sync with the code through git.

For ANY task here — understanding how something works, finding where code lives,
or scoping a change — get context from the graph before grepping or opening
source files. Re-ask freely (it's cheap) and reuse literal identifiers you
already have (symbol, error string, file name) as the query. New to this repo?
Run `graft map` first — a token-budgeted orientation (dir clusters, hubs,
hotspots), no LLM, no key.

- Run `graft ask "<your question>" --source` → ranked nodes with the relevant
  code spans inlined (each hit's ≤8-line crux by default; `--full` for whole
  definitions when the crux isn't enough). Match the tool to the task shape:
  for understanding or editing, the top node IS the answer — cite its
  `covers:` file:line spans and edit straight from `--source`. For
  exhaustive tasks ("every occurrence / every caller of this pattern"), ranked
  results are top-N, not complete — run `graft grep "<literal>"` instead
  (exhaustive over indexed files, grouped by enclosing symbol), falling back
  to raw `grep -rn` only for unindexed files.
- `graft skeleton <file>` → every definition's signature + span, ~10× cheaper
  than reading the file; use it to skim an API surface.
- `graft callers <symbol>` gives precomputed, exact edges — who calls this.
  Add `--direction out` for what it calls, or `--depth N` to walk
  transitively for the full blast radius. For structural questions, skip
  ranking and use this directly.
- Or browse: `graft/INDEX.md` lists every node; follow the links.
- Monorepos and folders of multiple repos rank fairly across sub-projects —
  hits carry `[scope/]` labels naming which one they're from. Narrow with
  `graft ask "<task>" --in <scope>/` once you know where you're working.

If a returned span is truncated ("+N more lines"), open the file at that exact
range before finalizing. Only open source files when a node genuinely lacks a
needed detail, and then at the exact file:line the node points to — never
re-read whole files.

After big code changes, refresh the graph with `graft build` (deterministic,
no API key, $0).
<!-- graft:end -->
