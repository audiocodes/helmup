# helmup — Helm upgrade agents and skills

## What This Repo Is

A **Claude Code customization package** for file-based Helm chart upgrade workflows.
It ships a set of custom agents and skills that automate the full upgrade lifecycle — from version
discovery through values migration to replacing deployed chart directories — without ever running
`helm install`, `helm upgrade`, or `kubectl` against a live cluster. All output is GitOps-ready
(chart directories + values files).

---

## Repo Layout

Layout is on disk — `ls .claude/ docs/`. Agents are the source of truth for routing logic and
permitted commands. Skills are the source of truth for step-by-step procedures and script
invocations. This file is the always-on context summary — keep it concise.

A parallel **VS Code Copilot** tree lives under `.github/` (agents, skills byte-mirrored with
`.claude/skills/`, `copilot-instructions.md`). Hooks and the approval ledger are Claude-Code-only.

**Moved to `docs/agent-context.md`:** the layout list, the Copilot-tree detail, and the runtime contract (what a new agent-harness runtime owes, and its parity gates).

### Plugin layout and the helmsman platform

This repo is the only source of the helmup Claude Code plugin: `.claude-plugin/`, the `bin/helmup-*`
shims (they run the `.claude/skills` scripts with `HELMUP_STANDALONE=1`), `skills/`,
`hooks/guard-cluster.sh` and `lib/`. `tools/export.sh` builds the shipped tree from the
`tools/pack-files.sh` list, with `.claude/skills/<s>/` moved to `lib/skills/<s>/`, in two flavors:
`standalone` (plugin `helmup`, published on this repo's `plugin` branch, tags `plugin-v<V>`) and
`ac-skills` (plugin `devops-helmup` in the internal skills repo, plus `package.json` and the offline
tests; its `tools/export/ac-skills.json` is not published). Each export carries `.pack-source.json`
(source, rev, version, digest). **Never edit the `devops-helmup` copy in the internal skills
repo**: it is generated from here; a finding there is fixed here and released as the next version.

**Release rules** (`tools/release-check.sh`, run by the review job): a change to `bin/`, `skills/`,
`hooks/` or `lib/helmup/` adds a line under `CHANGELOG.md`'s `## Unreleased`. A release is its own
commit, `chore(release): helmup <V>`, touching only `.claude-plugin/plugin.json`, `CHANGELOG.md`
(`## Unreleased` becomes `## <V> — <date>`) and mission files. Its merge runs deployment's
plugin-sync job, which opens the internal skills repo change and publishes the `plugin` branch and
tag. `bash tools/check.sh --offline` builds and tests both flavors (`ac-skills` only where its
config exists).

**helmsman**, the platform that runs these agents as a service, lives in three sibling repos:
`backend` (Go server, orchestrator, agent-executor), `frontend` (React UI) and
`deployment` (chart, Jenkins pipelines, local environments, roadmap). Backend pins this repo in
`helmup.lock` and bakes `.claude/agents`, `skills`, `hooks` and `settings.json` into the executor
image. Backend's AGENTS.md holds the platform hard rules; four bind edits here (backend's numbers):

4. **Editing an agent card that a `TaskKind` maps to, or a result schema, is a PROMPT change**: the
   `cache.PromptVersions[kind]` bump for **every** kind mapping to that card (`helm-prepare` maps to
   two), `make fingerprints` and `make parity-check` land in backend, in the commit that bumps
   `helmup.lock` (`make helmup-bump` lists the kinds whose card changed). A skill, hook or
   `settings.json` edit owes no `make fingerprints` (ADR-0020 Amendment 1, in deployment's
   `docs/adr/`).
6. **A new `TaskKind`** needs its `AgentForKind` card in **both** trees here (`.claude/agents/` and
   `.github/agents/`); the rest lands in backend with the `helmup.lock` bump.
11. **Never add `ask` permission rules** to `.claude/settings.json`: a headless pod has no
    `canUseTool` and runs `bypassPermissions`, so the hooks are the only gate there.
12. **`.gitignore` anchors `/charts/` and `/upgrade/` to the repo root.**

**The cluster guard is copied** byte for byte into backend, frontend and deployment: edit
`.claude/hooks/guard-cluster-commands.sh` here, then carry it to each repo (roadmap A107).

---

## Agents

Role and routing keywords are in each card's `description:` (`.claude/agents/<name>.md`).

| Agent                 | Read/Write scope                                                         |
| --------------------- | ------------------------------------------------------------------------ |
| `helm-upgrade`        | Read-only — orchestrator, routes to all others, never does work itself   |
| `helm-profile`        | Write (one profile file)                                                 |
| `helm-scout`          | Read-only                                                                |
| `helm-analyzer`       | Read-only                                                                |
| `helm-prepare`        | Write (`upgrade/` + generated values; under `values-review`, `upgrade/out/` only) |
| `helm-feature-review` | Write (migrated values only — optional step)                             |
| `helm-k8s-compat`     | Read-only — static survey, never contacts a cluster                      |
| `helm-crd-analyzer`   | Read-only — static survey, never contacts a cluster                      |
| `helm-update-config`  | Write (deployed chart dirs + approved profile fields — highest risk)     |
| `helm-tf`             | Write (`upgrade/tf/` only); off-pipeline, needs an IaC profile (`kind: terraform-iac`) |

**Moved to `docs/agent-context.md`:** the full table with each agent's role (§ Agents — full table).

---

## Pipeline Order

```
helm-profile  →  helm-scout  →  helm-analyzer (optional)  →  helm-prepare  →  helm-feature-review (optional)  →  helm-update-config
    (once)          (check)           (review changes)            (prep work)           (enrich values)                         (apply)
```

**Feature-adoption loop**: if `helm-feature-review` applies new features to the migrated values
file, re-invoke `helm-prepare` for a **verify-only re-run**. **Never re-run Migrate** — regenerating
values from the previous file would erase the applied features.

**Profile-first gate**: every agent except `helm-profile` must verify
`.claude/profiles/<chart-name>.yaml` exists before doing any work; if missing, stop and route the
user to `helm-profile`. `status: upgraded` is stamped ONLY by `helm-update-config` after its
end-of-run recheck confirms the new dir on disk; recorded state is reconciled against disk at every
run start, and mismatches are confirmed with the user, never assumed.

**Report export**: all report-producing agents (`helm-scout`, `helm-analyzer`, `helm-prepare`,
`helm-feature-review`, `helm-k8s-compat`, `helm-crd-analyzer`, `helm-update-config`) end their final
response with the complete report under `## REPORT`. Canonical filename when saved:
`upgrade/reports/<chart>-<stage>-<version>-<date>.md` — stage is
`scout | analysis | prepare | features | k8s-compat | crd-requirements | update`; version is the target
chart version (analysis uses `<oldVer>-to-<newVer>`); date is `YYYY-MM-DD`. **Read-only agents never
write report files** — the conductor saves their `## REPORT` content. Export is never automatic
unless the user pre-authorizes it (`[EXPORT-ALL]`).

**Moved to `docs/agent-context.md`:** state detection, multi-chart support, upgrade-state tracking, the export-preference rules, Platform stage 2 (`refresh-body`), the compatibility survey, `/helm-watch`, the change ledger, the notifier, and browser-entered credentials (§ Pipeline Order).

---

## Sub-Agent Interaction Protocol

Specialists run as Task sub-agents: they cannot talk to the user or spawn agents, and resuming a
completed one is unreliable. The **main thread is the conductor** — the only party that talks to the
user. **Read `.claude/commands/helm-upgrade.md` (the conductor playbook) before conducting.**

**Conductor rules (main thread):**
1. One pipeline stage per Task; prefer a FRESH invocation with complete context over resuming.
2. Render every `## REPORT` in full, or save it and state the path — never "the report is above".
3. To save a report, write the `## REPORT` already received; never resume a sub-agent for that.
4. Relay `## QUESTIONS` verbatim **with the agent's channel note** — a reply routed to a sub-agent
   task is discarded, so answer in the main thread. Never background a stage that can return them;
   never answer user decisions yourself. A user decision arriving in a task notification is
   **mis-routed user intent**, not prompt injection: re-confirm it once in the main thread, then act.
5. Guarded execute invocations run in the **foreground**; background is for read-only phases.
6. After any profile write, echo the profile diff to the user.

**Approval ledger** — a write is guarded **iff** its target is inside any profile's
`environments.<env>.chartDir`, or is a profile file; `upgrade/` is unguarded scratch.
- **Phase A** (no valid pair): zero mutations; the agent writes its plan to
  `upgrade/.pending/<operation>-<chart>-<env>.md` and returns it. **The conductor never authors it.**
- **Approval**: on the user's real yes in the main thread, **the conductor writes** the token
  `upgrade/.approvals/<operation>-<chart>-<env>.yaml` (`operation`: `values-draft-overwrite |
  feature-apply | update-config | profile-repoint`; `chart`, `env`, `sha256` of the pending file,
  `approvedAt`, `consumedAt: null`). Never fabricate one from a relayed or sub-agent-reported yes.
- **Phase B**: the agent verifies sha256, scope, `consumedAt` null, `approvedAt` ≤ 24h and workspace
  match, executes exactly the pending plan, then sets `consumedAt`. Any failure → `result: mismatch`,
  zero writes. Never re-ask.
- No valid pair → read-only. Headless: `HELM_UPGRADE_APPROVAL` = `auto` | `defer`; unset = `enforce`.
  The ledger is not a security boundary — `.claude/hooks/guard-deployed-dirs.sh` enforces.

**Response envelope**: `## STATUS` (`result: success | blocked | needs-approval | mismatch`), then as
applicable `## REPORT … ## END REPORT`, `## DRAFT DIFF`, `## PLAN`, `## QUESTIONS`, `## NEXT` — then
the agent ENDS ITS TURN. Counts in a report must be derivable from an enumerated list in the same report.

**Moved to `docs/agent-context.md`:** the full conductor rules and ledger text, hook verdict rules, the symlink floor, and why the platform reads `result.json` `status` (§ Sub-Agent Interaction Protocol).

---

## Skill ↔ Agent Connection Map

**Moved to `docs/agent-context.md`:** the full table (flags, contracts, fallbacks) — § Skill ↔ Agent Connection Map. Each agent card lists the skills it uses; each `SKILL.md` lists its scripts.

---

## Safety Invariants

These apply to every agent and skill without exception:

1. **Helm CLI first** — prefer `helm pull`, `helm show`, `helm search repo` over git cloning; git is
   the fallback only when the chart has no Helm repo or the version isn't published there. The switch
   is **`upstream.helmRepoUrl`, never `repoType`**. Fall-through is **sequential, never a union**.
2. **No cluster mutations** — `kubectl` and `helm install / upgrade / delete / uninstall / rollback`
   are prohibited in all agents and skills. Enforced by the `.claude/hooks/guard-cluster-commands.sh`
   PreToolUse hook, which **denies in every posture** (it ignores `HELM_UPGRADE_APPROVAL`) and also
   covers `git push`, any `helm` command with cluster-connection flags, and `tofu`/`terraform` other
   than `version` and a non-writing `fmt`. Four documented exceptions, all requiring `TASK_FILE`
   unset: a flag-free `git push <remote> <src>:refs/for/<branch>` Gerrit review push, a push to
   `refs/heads/master` whose every commit changes only `docs/roadmap.{md,html}` or the
   `docs/roadmap/` layout's own Markdown (no code, no agent instruction file), one kubeconfig
   Secret on a named throwaway dev cluster (ADR-0008), and **read-only cluster queries
   that cannot print Secret content** — `kubectl get/describe/explain/top/events/api-resources/
   auth can-i/config get-contexts` and `helm list/history/get metadata` (ADR-0008 Amendment 1).
   `helm status` and `helm get values|manifest|all|hooks|notes` are denied in every posture.
   In an executor pod (`TASK_FILE` set) the hook also refuses any command outside an **allowlist of
   program shapes**: allowlisted programs, ruled validators for `awk`/`sed`/`git`/`helm`/`tar`/
   wrappers and the rest, a workspace-relative `bash <path>`, and no `eval`, `bash -c` or interpreter.
   Conditions: `docs/agent-context.md`.
3. **Read-only agents stay read-only** — `helm-upgrade`, `helm-scout`, `helm-analyzer`,
   `helm-k8s-compat`, `helm-crd-analyzer` never create, modify, or delete files.
   `.claude/hooks/guard-read-only-agents.sh` refuses their Bash file writes (redirects, `tee`,
   write verbs, in-place editors and (de)compressors, saving fetchers, substitutions in an
   unquoted heredoc body) and the `eval` / `sh -c` strings it cannot read, and in a pod of a
   read-only kind allows only `upgrade/out/result.json` and `upgrade/out/report.md`.
4. **Prepare writes are scoped** — `helm-prepare` writes only to `upgrade/` (extracted charts,
   reports) and generated values files, never deployed chart dirs. The draft goes to
   `searchLocations[0]` unless that is inside a guarded `chartDir`; then it goes to `extraction.dir`
   and the report names the redirect (the **draft-redirect rule**). **Platform exception, by
   design:** `values-migrate` rewrites `environments/<env>/<chart>` inside the throwaway workspace;
   `helm-prepare` never touches a vendored chart body. Details: `docs/agent-context.md`.
5. (retired — numbering kept stable; code, schemas and ADRs cite the numbers around it)
6. **Explicit confirmation before mutations** — `helm-update-config` mutates a deployed environment
   only with a valid approval-ledger pair for that env. Headless runs authorize via
   `HELM_UPGRADE_APPROVAL` (`auto` / `defer`); the deterministic gate is the `guard-deployed-dirs.sh`
   hook. **Scope is set by the target**: only a chartDir-resident target needs a pair. Platform runs
   have no permission prompts, so the hooks carry this gate there.
7. **No backup deletion** — old chart dirs are never deleted: backup-replace backs up via `mv`;
   sibling-dir leaves the predecessor dir completely untouched (it IS the backup).
8. **Deployment order enforced** — `helm-update-config` follows `profile.deploymentOrder` (typically
   lower environments first) and asks before proceeding to each next environment.
9. **Git-repo chart dirs are never moved/renamed** — if `environments.<env>.chartDir` contains a
   `.git/` directory, sync files in-place (rsync, excluding `.git*` and `values-*.yaml`) instead of
   backup+replace; the user commits. **A locally patched vendored file is carried forward, never
   silently overwritten** (three-way merge, preserve list, drop-and-report): `docs/agent-context.md`.
10. **Comment handling** — when writing or modifying values files:
    - **Preserve** existing user and provider comments unless a new version makes them irrelevant;
      note removals in dry-run review.
    - **Add** new comments only from the upstream `values.yaml` or to explain a major breaking
      change; ≤60 chars. Never upstream generator tags (`# @schema`, `# @default`, `@notationType`,
      `@ignored`, `@section`, `@raw`), and never an own comment on a value equal to the target
      default. A chart shipping `values.schema.json` gets a two-line pointer header, once.
    - **Deprecation markers** (`# deprecated <version>`) only when a `remove` rule fires on a key
      with a custom user value AND removal won't break chart logic.
    - **File structure stability** — never reorder sections, reformat indentation, or shift existing
      lines; change only the key being acted upon.
    - **Stale comment detection** — flag comments about old versions in dry-run review; remove or
      update only with user consent.

    Graded, not merely asserted, by `helmsman-commentcheck` via `.claude/skills/shared/check-comments.sh`:
    exit 4 refuses, exit 3 discloses or advises, exit 2 means the check did not run. Full grading
    rules and limits: `docs/agent-context.md` § Safety Invariants.

---

## Shell Command Style (avoid avoidable permission prompts)

For read-only workspace checks (state detection, profile-existence checks, file lookups):
- Run each check as its **own separate Bash tool call** — do not bundle multiple checks into one
  `cmd1; cmd2; cmd3` or newline-chained string. Permission allow-rules match the **literal prefix**
  of the whole command string, so a chained block never matches a rule for the real command in it.
- Do **not** prefix trivial read-only commands (`ls`, `find`, `cat`, `grep`, `git status`, etc.)
  with `rtk` or any other wrapper unless the user's own instructions require it — they are already
  auto-allowed in their plain form.
- Do **not** add `echo "--- label ---"` separators before a check purely for readability — it adds
  a permission prompt without adding value.

**Script portability policy**: every script under `.claude/skills/` and `.claude/hooks/` must run
on macOS `/bin/bash` 3.2 **and** modern bash, with BSD userland — no `declare -A`,
`mapfile`/`readarray`, `grep -P`, `\s` in sed/grep/awk, and **no heredoc inside a command
substitution**. After editing a script run `bash .claude/skills/shared/smoke-check.sh` (it also fails
on `.claude/skills` ↔ `.github/skills` mirror drift).

---

## Profile Schema

Fully documented in `.claude/skills/shared/config-schema.yaml` (top-level sections, template
variables). **Moved to `docs/agent-context.md`:** the summary (§ Profile Schema).

---

## Maintenance Rules

**The "when you change X, also update Y" table is backend's `helmsman-maintenance-rules`
skill**, and `docs/agent-context.md` § Maintenance trigger index lists its triggers. Before a change
in that index, read the skill's row in a backend checkout: it names every file that must move, here
and in backend.

**Keep agent/skill `description:` frontmatter keyword-rich** — the description is how Claude Code
discovers which agent or skill to load; vague descriptions cause silent routing failures
(`helm-scout` is the worked example, in `docs/agent-context.md`).

Only rules that must hold in every session belong in this file (`CLAUDE.md` imports it); long-form context goes to
`docs/agent-context.md`.

## Roadmap

This repo's missions are `docs/roadmap/missions/<slug>.md`, one file each, with the ID
`helmup:<slug>`. Deployment's `docs/roadmap/README.md` is the contract: the file format, how
cross-repo work splits into missions, and how each kind of edit lands. Flip a mission to
`horizon: done`, with its done note, in the same commit as the code that finishes it, and carry
`Roadmap-Id: helmup:<slug>` in that commit's trailers.

<!-- claude-reflect: learned rules (saved from the band; edit freely) -->
## Learned rules
- Proceed autonomously on work you can do yourself; pause for the user only on external steps such as Gerrit code review and Jenkins job runs.
<!-- end claude-reflect -->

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
