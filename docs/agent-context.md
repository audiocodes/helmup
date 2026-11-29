# Agent context — long form

Moved out of the repo-root `CLAUDE.md` to cut per-request context. Text is verbatim. Code
comments and `helmsman-maintenance-rules` rows that cite "CLAUDE.md's … paragraph" resolve here.
Not baked into the executor image, so editing it moves no `BakedAssetDigest`.

## Repo Layout — the runtime contract

Layout is on disk — `ls .claude/ docs/`. `.claude/` holds `agents/`, `commands/`, `hooks/`,
`skills/<name>/SKILL.md` + `scripts/`, `skills/shared/` (`config-schema.yaml`, `helm-repo.sh`),
`profiles/` (created at runtime, gitignored), `settings.json`, `settings.local.json` (gitignored),
`README.md`; `docs/` holds `platform.md` and `adr/`.

A parallel **VS Code Copilot** tree lives under `.github/`: `agents/*.agent.md` (same 9
specialists, adapted to Copilot's native ask/handoff model — deliberately *not* byte-mirrored),
`skills/` (byte-mirrored with `.claude/skills/`, gated by `smoke-check.sh`), and
`copilot-instructions.md` (that side's always-on context). Hooks and the approval ledger are
Claude-Code-only — `copilot-instructions.md` documents their absence. ("Claude-Code-only" means
*not on the Copilot side*; the hooks **are** shipped into the helmsman executor image, which runs
the Claude Agent SDK.)

**helmsman**, a Kubernetes platform that runs these agents as a service, lives in the sibling
`backend`, `frontend` and `deployment` repositories (see `AGENTS.md`); its chart, pipelines and
deploy scripts are there, not in this repo.

**The runtime contract.** A runtime tree is what an agent harness reads to get this same pipeline,
and any new one owes four things, each under a deliberately different parity relation: an
always-on **context file**; **agent cards** for every `v1.AgentForKind` entry, matched
*semantically*, never byte-for-byte (`.claude/contract-tests/helmup.test.mjs` asserts only that both
exist); a **skills tree byte-mirrored** with `.claude/skills/` (`smoke-check.sh` check 4); and — if
it has **no hook layer** — a **prose restatement of every `.claude/hooks/` floor** in its context
file, naming the hook and saying the burden is on the reader, because a hook only binds the
runtime that runs it. That last one is gated by
`.claude/contract-tests/hookparity.test.mjs`, which enumerates the hooks from
disk: a new guard fails it until its prose twin exists.

## Platform hard rules — full text

Resident in compressed form in `CLAUDE.md`; numbering is cited from code, schemas and ADRs, so it is stable.

1. **Safety Invariant #2 is mechanically enforced**: every connection `kube.Registry` builds is
   wrapped in `readOnlyTransport` — `in_cluster` and `kubeconfig` included, not only `remote`. The
   host plane (`ClaudeAgentEngine.HostClientset`, executor Jobs in its own namespace) is the one
   unwrapped client and is never registry-managed. Never add a path-scoped hole for a POST.
2. **Three images, `linux/amd64` only** (`helmsman-server` from the root `Dockerfile`,
   `helmsman-agent-executor` from `agent-executor/Dockerfile`, `helmsman-ui` from `ui/Dockerfile`
   with build context `ui/`). A plain `docker build` / `make
   images` on an arm64 Mac produces images AKS cannot run. **Jenkins is the only CI/CD** — there is
   no GitHub Actions workflow. The chart's `values.yaml` still defaults to GHCR, which nothing
   publishes to: deploy with the `values-devops-infra.yaml` overlay.
3. **Migrations are append-only.** `0001_init.sql` is history once it has run anywhere; `Migrate`
   tracks applied files by **filename**, so a schema change goes in a NEW file. Check the directory
   for the highest number rather than trusting any note — two branches have claimed one number
   three times already, and `0035_` is currently occupied twice.
4. **Editing an agent card that a `TaskKind` maps to is a PROMPT change**: bump
   `cache.PromptVersions[kind]` for **every** kind mapping to that card (`helm-prepare` maps to
   two), run `make fingerprints`, then `make parity-check`. Same for editing a result schema in
   `internal/orchestrator/schemas/`. `AgentAssetVersion` does not cover this, and the reason is no
   longer that it is a build label: it is now a **content digest of the whole baked `.claude` tree**
   (`cache.BakedAssetDigest`, computed at image build time by `cmd/assetdigest`), so it moves on any
   asset edit — including a cosmetic one — and does not move for a `runner.ts` prompt edit that
   changes what an agent decides. It answers "are these the same assets"; `PromptVersions` records
   the judgement "is a stored artifact still a correct answer". Nothing about the digest is
   checked in, so a skill, hook or `settings.json` edit owes **no** `make fingerprints` — only a
   card or schema edit does (ADR-0020 Amendment 1).
5. **The agent-asset cache component is content-derived, and the chart must not set it.**
   `HELMSMAN_AGENT_ASSET_VERSION` is an **override**, rendered only when `agents.assetVersion` is
   set; empty means the server uses the digest of the `.claude` tree its own build carries. Never
   re-bind it to `executor.image.tag` — CD rewrites that on every release, which orphaned every
   stored artifact on every install several times a day and is why "Saved by cache" read $0.00. The
   executor image carries a receipt of its own digest (`/app/asset-digest`) and `Ingest` flags a
   mismatch `suspect`, so a deliberate executor-tag override is refused from the cache rather than
   silently mis-keyed.
6. **Adding a `TaskKind` needs six things in one commit** — result schema, a planning entry point
   in `orchestrator.PlannedKinds`, an `AgentForKind` mapping to an agent file present in **both**
   trees, a `cache.PromptVersions` entry, a registered creation route with its `kindRoutes` entry,
   and an injective `export.Stage` token — plus the kind in `v1.AllKinds()`. `make parity-check`
   is the gate, and `make contract-check` checks the agent file exists in both trees. A **direct-plane** kind (`v1.PlaneForKind` → `PlaneDirect`, today only `summary`)
   substitutes two of them: it has **no** `AgentForKind` entry and no agent file, because no agent
   runs it — its prompt is `internal/orchestrator/prompts/<kind>.md`, embedded in the server binary
   and hashed into the fingerprint file's `agentSHA256` column — and it needs a `v1.PlaneForKind`
   entry, which is complete over `AllKinds()` with no default.
7. **`values-migrate` and `feature-apply` are structurally uncacheable.** A cache hit creates no
   `agent_runs` row (so no output tree can exist) and never reaches `Ingest` (so `checkChartBody`
   and `checkPatchCarryForward` — the gates that verify the pushed tree byte-for-byte — would not
   run). Caching them silently disables the push safety gates.
8. **An unattended (`auto_push`) push is refused** for: a truncated run; a `cluster` or
   `cluster-git-unavailable` source basis; a fat chart whose body was not refreshed; any
   `refresh-body` migration, however clean; a migration whose `chain_next` still has steps; a plan
   that would invent a safety pin, apply a companion pin, bump a sibling dependency, or replace a
   vendored subchart; a plan that would fail the chart dependency preflight where the base branch
   does not fail — a base that could not be checked counts as not failed (`ErrChartPreflightFailed`);
   or a plan that rewrites values the operator wrote — the migration's own carried edits or schema
   repairs (ADR-0036) — unless the push's `helm lint` RAN with a verdict and introduced no failure
   (`ErrCarriedEditsNeedLint`, checked after the introduced-failure refusal).
   An adoption is never auto-pushed at all.
9. **Two opposite fail conventions, and neither may be "made consistent".** `bodycheck.go` fails
   **open** on inconclusive input — an absent finding there authorises nothing extra — while
   `decidePromotion` and `BodyUnrefreshed` fail **closed**, because there an absent finding
   authorises the unexamined path or releases a push.
10. **Never add a retention job for `upgrade_events`.** `dedupe_key` is the memory that makes
   silence possible; deleting a row resurrects its finding as news.
11. **Never add `ask` permission rules** to `.claude/settings.json` — they fall through to
    `canUseTool`, which a headless executor pod does not have. The executor bakes `.claude/agents`,
    `.claude/skills`, `.claude/hooks` and `.claude/settings.json`, and runs
    `permissionMode: "bypassPermissions"`, so the hooks are the only gate there.
12. **`.gitignore` anchors `/charts/` and `/upgrade/` to the repo root** — an unanchored pattern
    would swallow platform directories.
13. **Before editing an existing subsystem, load the `helmsman-maintenance-rules` skill** — its
    row for that change names every file that must move with it.
14. **A new credential or auth method is not finished until Settings names it.** A new
    `store.AuthSource*` value (with the migration widening `users_auth_source_check`) needs an
    `AUTH_SOURCE_LABEL` entry in `ui/src/api.ts` in the same commit — Settings → Account's
    Credential row and Settings → Users' Source column both render from it, and
    the `auth sources are labelled` check (`make contract-check`) fails without it. A new principal `Kind` needs a
    case in `credentialLabel` in `ui/src/pages/Settings.tsx`; nothing checks that half.

## Agents — full table

| Agent                  | File                                  | Role                                                                             | Read/Write                                       |
| ----------------------- | -------------------------------------- | -------------------------------------------------------------------------------- | ------------------------------------------------ |
| `helm-upgrade`         | `.claude/agents/helm-upgrade.md`         | Orchestrator — routes to all others; never does work itself                     | Read-only                                        |
| `helm-profile`         | `.claude/agents/helm-profile.md`         | Creates/updates `.claude/profiles/<chart>.yaml`                                | Write (one profile file)                         |
| `helm-scout`           | `.claude/agents/helm-scout.md`           | Discovers available upstream chart versions                                      | Read-only                                        |
| `helm-analyzer`        | `.claude/agents/helm-analyzer.md`        | Diffs two chart versions; categorizes BREAKING/ADDITIVE/COSMETIC changes         | Read-only                                        |
| `helm-prepare`         | `.claude/agents/helm-prepare.md`         | Full prep pipeline: extract → diff → migrate values → cross-check → validate. Also drives the read-only `values-review` kind — the same pipeline stopped after the diff, planning the migration without writing it | Write (`upgrade/` dir + generated values only; under `values-review`, `upgrade/out/` only — no values file, no chart dir) |
| `helm-feature-review`  | `.claude/agents/helm-feature-review.md`  | Identifies new features in target version; scores relevance; applies approved features to migrated values | Write (migrated values only — optional step) |
| `helm-k8s-compat`      | `.claude/agents/helm-k8s-compat.md`      | Static Kubernetes compatibility survey of the target chart: resolves the `kubeVersion` floor/ceiling across chart + subcharts, and classifies each rendered `apiVersion`/`kind` pair as current/deprecated/removed. Never contacts a cluster — the operator makes the comparison | Read-only |
| `helm-crd-analyzer`    | `.claude/agents/helm-crd-analyzer.md`    | Static CRD requirements survey of the target chart: one row per CRD group/version it ships or uses, whether it rendered, and who is meant to provide it (`this-chart` / `subchart` / `external` with a citation / `unknown`). Never contacts a cluster — the Clusters page shows what is installed | Read-only |
| `helm-update-config`   | `.claude/agents/helm-update-config.md`   | Applies the prepared upgrade to deployed chart dirs (backup-replace / sibling-dir / git-sync); repoints profile chartDir + stamps upgradeState after recheck | Write (deployed chart dirs + approved profile fields — highest risk) |
| `helm-tf`              | `.claude/agents/helm-tf.md`              | Terraform/OpenTofu `helm_release` upgrades: tfvars inventory + values-file sharing map → fork the values file per chart version → migrate/validate → `git apply` patch bumping ONE env. Off-pipeline; needs an IaC profile (`kind: terraform-iac`) | Write (`upgrade/tf/` only — the IaC checkout is read-only; the operator applies the patch) |

## Pipeline Order — platform and off-pipeline notes

**Feature-adoption loop**: If `helm-feature-review` applies new features to the migrated values
file, re-invoke `helm-prepare` for a **verify-only re-run** (rule-conformance check → cross-check
→ validate). **Never re-run Migrate** — regenerating values from the previous file would erase
the applied features. If no features are adopted, the pipeline continues directly to
`helm-update-config`.

**Profile-first gate**: Every agent except `helm-profile` must verify
`.claude/profiles/<chart-name>.yaml` exists before doing any work. If the profile is missing, stop
and route the user to `helm-profile`.

**State detection**: `helm-upgrade` inspects workspace state (profiles, extracted charts, generated
values, reports) to determine pipeline progress and suggest the **next logical step** rather than
always restarting from the beginning.

**Multi-chart support**: When multiple profiles exist, `helm-upgrade` can list managed charts,
report per-chart pipeline status, and process batch upgrades sequentially (one chart completed fully
before the next begins).

**Upgrade-state tracking**: Profiles carry an `upgradeState` block (schema in
`config-schema.yaml`) — per-env deployed `version`, `status` (pending/prepared/upgraded),
`upgradedAt`, `adoptedFeatures`, `liveValidated`. `status: upgraded` is stamped ONLY by
`helm-update-config` after its end-of-run recheck confirms the new dir on disk. At every run
start the conductor reconciles recorded state against disk (state-scan shows both side by
side) — mismatches are confirmed with the user, never assumed. Multi-env upgrades continue from
the lowest pending env, reusing the completed lower env's `targetVersion` and
`adoptedFeatures`; a higher env requires the lower env's `liveValidated` user attestation (or
an explicit override). Missing `upgradeState` / new schema fields are backfilled automatically
with disk-derived values during agent runs — agents never ask whether to add them (content
mismatches still ask).

**Report export**: All report-producing agents (`helm-scout`, `helm-analyzer`, `helm-prepare`,
`helm-feature-review`, `helm-k8s-compat`, `helm-crd-analyzer`, `helm-update-config`) end their final
response with the complete report under `## REPORT`. Canonical filename when saved:
`upgrade/reports/<chart>-<stage>-<version>-<date>.md` — stage is
`scout | analysis | prepare | features | k8s-compat | crd-requirements | update`; version is the target chart version
(analysis uses `<oldVer>-to-<newVer>`); date is `YYYY-MM-DD`. **Read-only agents (`helm-scout`,
`helm-analyzer`, `helm-k8s-compat`, `helm-crd-analyzer`) never write report files** — the conductor saves their
`## REPORT` content.
Export is never automatic by default. When the user pre-authorizes ("export all reports" or
equivalent), the conductor forwards an `[EXPORT-ALL]` marker: write-capable agents then auto-save
without re-asking (report file writes only — never mutations). If a multi-stage run starts with
no stated export preference, the conductor asks ONCE before the first report-producing stage
("save automatically / ask per report / none") and applies the answer for the whole run.

**Platform stage 2 (`refresh-body`)**: off-pipeline for the CLI (`helm-update-config` is already the
pipeline's own next stage there), this label names what the **platform** does that the CLI does not
need a name for. A platform `values-migrate` of a **fat** chart whose vendored body the server could
verify against pristine upstream chains a second Task — `helm-update-config`, headless, git-sync — in
the same executor run, right after `helm-prepare` finishes stage 1. See the fat-chart paragraph under
Safety Invariant #4 and the Sub-Agent Interaction Protocol's headless-posture note for what makes that
safe with no human answering a prompt.

**Compatibility survey (off-pipeline)**: `helm-k8s-compat` sits beside the chain rather than in it.
It runs any time the target version is known — after `helm-scout` picks one, or after `helm-prepare`
has extracted the chart, which is the higher-fidelity moment because the migrated values are then
available to render with. It is never a prerequisite for another agent, and skipping it never
invalidates the pipeline. It is **static**: it reads `Chart.yaml` and rendered manifests, never a
live cluster, so its output is "this chart requires `>= X` and uses N APIs removed as of Y", never a
verdict on the cluster the operator runs.

**CRD requirements survey (off-pipeline)**: `helm-crd-analyzer` sits beside the chain the same way
and follows `helm-crd-sources`. It emits one row per CRD group/version the target chart ships or
uses, whether the render produced it or a values gate hid it, and who is meant to provide it:
`this-chart` / `subchart` when a CRD file in the chart's own tree ships it (always with its
`delivery` and `applies_on_helm_upgrade`), `external` only when a cited source (Chart.yaml, README, values comments, NOTES.txt, upstream docs) names the provider, and
`unknown` otherwise — the skill's anchor list only ever fills `suggested_provider`. It is
**static**: it never says whether a CRD is installed; the cluster CRD inventory is the other half of
that comparison.

**Values directory (ADR-0033 Amendment 4)**: for a Terraform/OpenTofu-deployed release the values
directory is derived from the module's `.tf` files (`tfhelm.Deriver`); `iac.valuesDir` / `values_dir`
is only an optional fallback, and a derived directory wins.

**Terraform/OpenTofu-deployed releases (off-pipeline)**: `helm-tf` owns a release that an IaC repo
deploys through `helm_release` for-each over a tfvars app list. Its profile is an **IaC profile**
(`kind: terraform-iac`, one per repo, no `chartDir`), because the tfvars inventory is the source
of truth for chart, version and values file. The IaC checkout is **read-only**. `helm-tf` writes
only under `upgrade/tf/<profile>/` and hands back a `git apply` patch that the operator applies,
reviews and pushes. It never needs `helm-update-config` or an approval pair. That is deliberate:
`guard-deployed-dirs.sh` decides on the first profile tuple whose `chartDir` matches, and it sees
only `rm`/`mv`/`cp`/`rsync`/`mkdir`/`tee` in Bash. Declaring the checkout as every env's `chartDir`
would have made one env's token decide for all of them, and it would have left
`helmsman-tfcheck set-app` unguarded. A values file named in tfvars is shared by every env that
names it, so the offline agent always gets a **forked** file (`<stem>-<version>.yaml`), or reuses
the fork another env already made. The file every other env reads is never edited by the agent. The
platform's IaC write-back is the exception: it edits the file in place (ADR-0033 Amendment 5).

**Upstream watch (`/helm-watch`)**: a notify-only check the main thread runs itself — no agents, no
`upgradeState` writes, no ledger activity. It reads each profile, calls `version-check.sh` once per
chart, and stays silent (`no upstream changes`) unless a genuinely newer version exists; findings
are written to `upgrade/reports/<chart>-version-report-<date>.md`. That **`version-report` is a
further stage token** beyond the canonical pipeline stages above — `state-scan.sh` already globs
for it, so do not "correct" the filename. Suppressed when `upgradeState.targetVersion` already
equals the latest version, or when a version-report already records it. Built for
`/loop 12h /helm-watch`. Claude-Code-only: `.claude/commands/` is not baked into the executor image.

**Detection, change tracking and notification are three different things.** Coverage is equal:
both runtimes resolve **helm first with a git-tag fallback** (Safety Invariant #1). *Change
tracking* is now equal too — the platform has a **change ledger** (ADR-0006) appended only when a
finding genuinely moves, so an empty feed means nothing happened, which is `/helm-watch`'s
silence expressed as data. The **push** now exists as well: `internal/notify.StartNotifier` is a
fourth server-side loop that drains the outbox to **every configured channel** (ADR-0027) — the
original generic JSON webhook (`{text, events[]}`), chat services via `nicholas-fedor/shoutrrr`
(Slack, Teams via a Power Automate workflow URL, Discord, …), and email via `wneessen/go-mail` —
off unless `notifications.enabled` is set in the chart, which then requires at least one channel.
With it disabled the platform still speaks only once you open the UI.

**One version, one row.** `chart_versions` is keyed `unique (upstream_id, chart_version)` on
TEXT, so `0.34.1` (helm index) and `v0.34.1` (git tags) are two rows for one version — an
upstream keeps its id across a `repoType` change, and a git upstream with a `helmRepoUrl`
falls back to tags on any single failing tick. `syncUpstream` collapses them after each
persist pass (`supersededSpellings` + `store.DeleteChartVersions`), and **the survivor is the
spelling the CURRENT listing source produced** — the stored string is the extraction key
(`tagPrefix + version`, `ref:version`), so canonicalising globally would make the chart body
unfetchable for one source or the other. It deletes only a losing spelling of a version that
listing carries: an unlisted version is **history**, which `promote.go`'s `publishedVersions`
still reads, and an unparseable row is never touched. **Every loser is deleted only while its
survivor still exists**, under a per-upstream advisory lock: two syncs of one upstream overlap
routinely and can list opposite spellings, so unguarded deletes cancel out into a version with
NO row at all — worse than the duplicate, since the stored string is the extraction key. The
lock and the `exists` revalidation are BOTH required (the lock only orders them; the decision
was made from a pre-lock snapshot) and are pinned at source level in `internal/parity`, because
the behavioural tests are DB-gated. Consequently `chart_versions` is no
longer upsert-only and the rescan's `added` is a real set difference (`countAddedVersions`).
Relatedly, `allFromGit` passes `inferPrefix=false`: listing under an *inferred* tag prefix
stored a spelling extraction could not rebuild into a tag, so the refusal now names the
prefix and the field to set, while detection keeps inferring.

**Change ledger** (`upgrade_events`, `0009_upgrade_events.sql`, ADR-0006): a change is detected by
**diffing the candidate row** (`store.RecordCandidate`'s `prev` CTE; `is distinct from` not `<>`,
because `target_app_version` is nullable) — *not* by looking for a missing ledger row, which
would announce every behind-release at once on the first cycle after deploy. The
`unique (dedupe_key)` index is the second layer, for concurrency only: candidate computation runs
from six paths (discovery ticker, server startup goroutine, cluster refresh, post-upstream-upsert,
lazy `SyncUpstream`, and the release page's **Rescan** button —
`POST /releases/{id}/versions/refresh`), so two callers can classify one finding at the same instant. Candidate +
event share **one transaction** — a diverged write loses the change permanently, not temporarily.
Dedupe keys on the **natural identity** (cluster/namespace/release/chart) with
`release_id … on delete set null`, **never cascade**, so release churn cannot re-announce the
backlog. `computed_at` still means "we looked"; `changed_at` is new and means "the finding moved".
Four kinds — `upgrade-available` (first-seen, target-moved and severity-raised collapse into one,
which is what makes detection a boolean), `upgrade-resolved` (guarded: only when the deployed
version actually *reached* the reported target, or an upstream re-tag would emit a false
resolution and then permanently silence the real finding), `chart-deprecated` (chart-level —
`computeCandidate` returns before reading the deprecation flag for an already-current release),
`chart-retired` (chart-level — a definitive upstream resolution failure that has outlived
`discovery.upstreamGoneGrace`, flag flip and ledger row in one transaction; distinct from
`chart-deprecated` because both can be true of one chart).
`summary` is rendered at detection time and **frozen**. **Never add a retention job**:
`dedupe_key` is the memory that makes silence possible, so deleting a row resurrects its finding
as news. `notified_at`/`notify_attempts`/`notify_error` are the outbox columns, now written by
`internal/notify` — `select … for update skip locked` plus an `update`, no migration, exactly as
0009 shaped them.

**Notifier** (`internal/notify`, `HELMSMAN_NOTIFY_*`, chart `notifications.*`, ADR-0027): server
only (ADR-0001 — discovery produces most events but must never hold the outbound credential).
**Three kinds of channel**: the original generic JSON webhook (byte-identical to P2·4 and the
default), chat services via `nicholas-fedor/shoutrrr` — the maintained fork, because upstream's
Teams service still targets the **retired** Office 365 connectors, so Teams is
`teams://?host=<percent-encoded Power Automate workflow URL>` — and email via
`wneessen/go-mail`, multipart with the frozen text as the plain part. **One channel per shoutrrr
service URL** (`shoutrrr:slack#0`), never one router holding several: `ServiceRouter.Send` fires
every URL it was built with and cannot skip the ones that already took the batch. That fork
requires **Go 1.27**, which is why `go.mod`, both Dockerfiles and the Jenkins `GO_IMAGE` moved
together. The
claim **commits its attempt bump before the sends**, and the sends are made **outside any
transaction**: holding `for update skip locked` across a 15s HTTP call would pin a pool
connection and a row lock on the hot path. That makes delivery **at-least-once, not
exactly-once** — a crash between a successful send and `MarkEventOutcomes` re-sends, and a
duplicate Slack message is deliberately the accepted failure, because the opposite bias
(mark-then-send) loses the change permanently. **One send per channel per batch**, never per row.
**Every address is the credential** — a webhook URL, a Slack/Discord token inside the service
URL, the signature in a Teams `host=`, an SMTP password — so none is logged (the host is) and
none may reach `notify_error`: shoutrrr's `*types.TargetError` formats as *the whole service
URL*, so `redactServiceError` unwraps it and rewrites any `scheme://…` to `scheme://host`.
**Delivery is per channel** (`notify_channels` jsonb, 0054): `notified_at` is stamped only when
every **configured** channel has delivered, and a channel is owed an event only while it has no
`deliveredAt` for it — so a failing SMTP cannot re-send Slack. Adding a channel delivers pending
rows and never re-announces notified ones (the claim's predicate never returns them); removing
one unblocks rows stuck only on it, because "all delivered" reads the **configured** set, not the
document's keys. `notify_attempts` stays **per event**, so one broken channel spends the budget
for all of them and `notify_error` names it — the accepted cost of not touching the claim's
predicate. On first enable the pre-existing backlog
is **adopted, not sent** (`AdoptExistingBacklog`), which is ADR-0006's anti-burst rule one layer
up; `HELMSMAN_NOTIFY_BACKFILL=true` opts into the burst. Its guard is
`not exists (… notified_at is not null or notify_attempts > 0)`: it adopts only a backlog nothing
has ever *tried* to send, which is normally once per installation. **Checking `notified_at` alone
would be a data-loss bug** — a channel broken from day one delivers nothing, so that guard stays
open and every pod restart would stamp the accumulated rows delivered and overwrite their real
`notify_error` with the suppression string. It writes **nothing** into `notify_channels`: a batch
that was never sent has no per-channel delivery to record. **No backoff**:
that needs a `notify_after` column, i.e. a migration, so a broken channel retries every tick to
`maxAttempts` and then the rows sit undelivered with their `notify_error` — bounded and visible,
but not resilient to a long outage. Also assumes `server.replicas: 1` (the chart's default): once
the claim commits, a second replica can claim the same rows mid-send, and `MarkEventOutcomes`
replaces the whole per-channel document on the assumption that the notifier is its only writer.
**Channels are configurable in Settings too** (ADR-0029, `notification_channels`, `0055`), beside
the chart ones, which stay read-only there. A row holds the channel's SHAPE only; its secret (webhook
URL, service URL, SMTP password) is in the **runtime credential store** under `notify/<id>`, so the
routes answer 409 on an install with no store. Its delivery name is `ui:<id>` — an edit, secret
included, re-sends nothing. Three rules, each load-bearing. The notifier resolves the channel set
**before** `ClaimUnnotifiedEvents` (`drainOnce` → `drainWith`, pinned in `internal/parity`), so a
Vault outage skips the tick without spending `notify_attempts`. A channel whose secret is
definitively missing becomes a `BrokenChannel` that fails with a named reason, **never** drops out of
the set — `settle` reads the configured set, so a vanished channel would stamp events delivered that
it never received. And backlog adoption is **lazy** for a UI-only install: once per process, on the
first tick that resolves a channel, which is that install's "first enable". Still no delivery-state
view: that is its own row.

**Browser-entered credentials live in Vault, not Postgres** (ADR-0029, P4·8). `internal/credstore`
is a hand-rolled KV v2 client (Kubernetes-auth login re-reading the projected token, check-and-set
puts, `{op, name, class}` errors that carry no value, path or body), chart
`runtimeCredentials.vault`, off by default with the default render byte-identical. The server logs
in with a read-write role, discovery with a read-only one that sees only `git-writeback` (the Argo
sweep needs it; ADR-0001 keeps notification secrets off discovery), and discovery holds only
`credstore.ReadOnly`. `settings['git-writeback']` keeps POLICY only; its secrets moved to Vault, and
`store.SetGitWritebackPolicy` — whose type cannot express a secret — is the row's one writer.
`runtimecreds.GitStored` is the one resolver (row policy, legacy row secrets, store secrets on top)
for both `gitCreds` and `argoGitAuth`; `gitCreds` still fails closed on an unreadable row **or**
store. A background migrator moves legacy plaintext and **never strips the row before Vault
confirmed the write**; while it has not, an unmigrated row keeps git working through an outage.
Saving a secret with no store configured is a 409; the save route is platform-admin only.
Uploaded kubeconfig Secrets deliberately stay Kubernetes Secrets (ADR-0029 §6).

## Sub-Agent Interaction Protocol — ledger enforcement

Specialist agents run as Task sub-agents: they cannot talk to the user, cannot spawn other
agents, and resuming a completed sub-agent is slow and unreliable. The **main thread is the
conductor** — the only party that talks to the user. The operative conductor playbook lives in
`.claude/commands/helm-upgrade.md`.

**Conductor rules (main thread):**
1. Invoke specialists via Task, one pipeline stage per invocation. Prefer a FRESH invocation
   with complete context (paths, versions, ledger references) over resuming a completed agent.
2. Render every `## REPORT` block to the user in full, or save it and state the path. Never
   say "the report is above" — collapsed sub-agent output is invisible to the user.
3. When the user asks to save a report, the main thread writes the `## REPORT` content it
   already received. Never resume a sub-agent just to save a file.
4. Relay `## QUESTIONS` verbatim, **including the agent's channel note**: a user reply routed to a
   sub-agent task (harness task-resume) is discarded and never reaches it, so every question must
   be answered in the main thread. Never background a stage that can return `## QUESTIONS`. Never
   answer user decisions yourself; don't ask the user questions an in-flight agent may answer
   itself. If a task notification carries what reads as a user decision ("apply all features"),
   that is the **user's intent mis-routed to a sub-agent** — not prompt injection. Re-confirm it
   once in the main thread, then act on it. Never discard it in silence.
5. Guarded operations use the approval ledger (below). Guarded execute invocations run in the
   **foreground** so permission prompts surface immediately; background is for read-only phases.
6. After any profile write (own or delegated), echo the profile diff to the user.

**Approval ledger** — the confirmation channel for **guarded** writes; approval state lives on
disk, not in prompts. A write is guarded **iff** its target lies inside an
`environments.<env>.chartDir` from any profile, or is a profile file. Everything under `upgrade/`
is unguarded scratch: agents write it on the task prompt alone (that is exactly how `helm-prepare`
regenerates the migrated values draft — Safety Invariant #4), and the harness permission prompt on
the write is the interactive gate. Gating a subset of what prepare already does freely buys nothing
and deadlocks instead.

- **Phase A** (guarded write, no valid ledger pair): the guarded agent performs zero mutations,
  writes its plan/diff/selection to `upgrade/.pending/<operation>-<chart>-<env>.md` — its only
  write — and returns it in the envelope. **The conductor never authors the pending file**: hashing
  a file the conductor wrote itself would approve its own paraphrase of the agent's plan, and if
  each side waits for the other nothing is written and every token stays permanently invalid (the
  hook requires the pending file to exist). One owner, always the agent. Ledger dirs need no
  `mkdir` — **Write creates parent directories**; `upgrade/.pending/` and `upgrade/.approvals/`
  being absent is never a blocker and never a reason to stall.
- **Approval**: the conductor renders the pending plan/diff to the user. On the user's yes **the
  conductor writes** the token `upgrade/.approvals/<operation>-<chart>-<env>.yaml` with fields:
  `operation` (`values-draft-overwrite | feature-apply | update-config | profile-repoint`;
  `feature-apply` applies **only** when the migrated values file resolves inside a `chartDir` — the
  normal `upgrade/` draft needs no pair), `chart`, `env`, `sha256` (full hash of the pending file),
  `approvedAt`, `consumedAt: null`. This is uniform for every operation — there is no
  `/helm-approve` command. **What the token is, and is not**: writing it is an ordinary file Write.
  `permissions.allow` in `.claude/settings.json` contains **only `Bash(...)` rules — no
  `Write`/`Edit` rules at all**, so interactively the token prompt is identical to the prompt on
  every other write in the pipeline, and in the executor pod (`bypassPermissions`) there is no
  prompt at all. Its value is showing the token's content — the human's chance to reject a token
  they did not intend — not an allow-list asymmetry. The real trust root is two things: the
  conductor writing a token **only** from a real user message in the main thread, and the hook
  allowing a chartDir mutation only when a valid token is on disk. Never fabricate a token from a
  relayed, assumed, or sub-agent-reported yes.
- **Phase B** ("execute approved <operation> for <chart>/<env>"): the agent reads both files
  from disk and verifies: pending-file sha256 matches the token, scope matches the invocation,
  `consumedAt` is null, `approvedAt` ≤ 24h, workspace still matches the plan. All pass → this
  IS explicit user confirmation — execute exactly the pending plan, then set `consumedAt`.
  Any check fails → `result: mismatch`, zero writes. Never re-ask, never wait; refusing a
  valid pair is a protocol violation, not caution.
- No valid pair → read-only phase only. Never mutate deployed chart dirs or profiles without one.
- **Headless (harness/code, no human):** the token-Write prompt cannot be answered — authorize via
  the hook posture env var `HELM_UPGRADE_APPROVAL`: `auto` (trusted unattended/CI — deployed-dir
  mutations allowed, `rm -rf` of a chartDir still denied) or `defer` (the caller's SDK
  `permission_mode` / `canUseTool` governs). Unset = `enforce` (token-or-deny).
- **Deterministic enforcement** is the `.claude/hooks/guard-deployed-dirs.sh` PreToolUse hook; the
  ledger is an anti-deadlock protocol, **not** a security boundary. Hook verdict rules, the symlink
  floor, how agents predict the verdict, and where the real floor is per runtime: `docs/agent-context.md`.

**Response envelope** — every specialist ends its final response with these blocks, in order,
then ENDS ITS TURN (never ask-and-wait):

```
## STATUS           result: success | blocked | needs-approval | mismatch  (+ 1-3 line summary)
## REPORT … ## END REPORT            complete self-contained report (report-producing stages)
## DRAFT DIFF … ## END DRAFT DIFF    full unified diff of every file written this invocation
## PLAN … ## END PLAN                update-config Phase A plan
## QUESTIONS                         numbered, self-contained user decisions (if any)
## NEXT             recommended: <agent | user-decision | done> + 1-line reason
```

Counts stated in a report must be derivable from an enumerated list in the same report.

- The ledger is an anti-deadlock protocol, **not** a security boundary. Deterministic enforcement
  is the `.claude/hooks/guard-deployed-dirs.sh` PreToolUse hook: in `enforce` posture it `allow`s a
  deployed-chart-dir mutation only when a valid ledger token authorizes it — `update-config` for any
  mutation; `feature-apply` **additionally** for a values-YAML file write, never for a `Bash`
  mutation and never for a template; `values-draft-overwrite` never (it authorizes replacing a draft
  under `upgrade/`, which this hook does not guard, so honouring it here would widen it into an
  `update-config`) — and `deny`s otherwise (so approved runs execute silently, unapproved ones are
  blocked); it denies `rm -r*` of a chartDir in every posture — **not** `mv`, which sits in the
  posture-*decided* list because backup-replace's `mv`-to-backup is a legitimate gated operation.
  It also denies, in every posture and ahead of any token, a mutation whose `chartDir`, target, or
  any component between them is a **symbolic link**: the prefix comparison is lexical, so a path
  can be inside the guarded dir by name and outside it on disk (git stores symlinks), and a token
  would then authorize a write outside the scope it names. **The walk's base and its target must be
  in the SAME path form**, and that is where it broke: the caller's `case` matches a `file_path`
  against *both* the relative chartDir and the absolute one, so a relative target reached
  `symlink_between` beside an absolute base — the prefix strip no-opped, the walk tested
  `<absdir>/<the whole relative path>` (a doubled, non-existent path where nothing is a link), and
  leaf plus every intermediate component went unchecked, allowed under `auto`. The target is now
  normalized exactly as `absdir` is, a leading `./` is stripped so a relative target still matches
  the relative patterns, and a target the walk **cannot relate** to its base reports a symlink
  rather than "none found" — that arm is what turns this whole class of defect from a silent allow
  into a visible over-deny. `.claude/hooks/guard-deployed-dirs-test.sh`
  is the behavioural suite. Targets under
  `upgrade/` fall through to the hook's fail-open exit, which is why an `upgrade/` draft needs no
  pair. `upgrade/.pending/` and `upgrade/.approvals/` are themselves unguarded by design.
  Agents predict the hook's verdict with the same `^    chartDir:` scrape and the same lexical
  prefix comparison **plus the same `[ -L … ]` symlink test** — never `realpath`/`readlink -f`,
  which would resolve what the hook only compares and desync the two. On drift the dangerous
  direction fails safe (agent thinks unguarded → hook denies → a visible deny, never a silent
  write into a deployed dir), and that still holds for the symlink floor: the hook is the stricter
  side. The cost of leaving a card unchanged is not a silent escape but a card that calls a correct
  deny a protocol violation, which is why every prediction site carries the clause.
- **Where the real floor is, per runtime.** Interactive CLI sessions additionally get a harness
  permission prompt on every write. Platform executor runs get **none** — the pod sets
  `permissionMode: "bypassPermissions"` because nothing there can answer a prompt, so *the hooks
  are the only gate*. That is why they are shipped: `agent-executor/Dockerfile` bakes
  `.claude/hooks` **and** `.claude/settings.json`, and the SDK loads them via
  `settingSources: ["project"]`. A PreToolUse `deny` is evaluated **before** the permission mode,
  so it holds under bypass. Both engines set `HELM_UPGRADE_APPROVAL=auto` (a values-migrate run is
  supposed to rewrite its chart dir; `enforce` would deny it, and tokens cannot exist in a pod).
  `runner.ts` also declares `disallowedTools` deny rules as a second floor that survives even if
  the asset overlay fails, and warns on the event stream when `settings.json` is missing — a lost
  floor must not degrade silently. Note the profile's **two-space YAML indent is a contract**:
  `guard-deployed-dirs.sh` scrapes chart dirs by exact indentation, and its file-path branch
  compares both relative and `$CLAUDE_PROJECT_DIR`-absolute forms because generated profiles are
  relative while tool `file_path`s are absolute.

**The envelope is the CLI conductor's channel; the platform reads `result.json`.** Nothing
server-side parses `## STATUS` — and nothing should try: the SDK result message's text is never
captured, and streamed assistant text is truncated from the front, which is exactly where the
envelope's trailing blocks live. So `v1.Result` carries an optional **`status`** field with the same
vocabulary (`success | blocked | needs-approval | mismatch`), declared in both result schemas.
A write-capable agent should set **both**. Empty means success, so every pre-existing artifact stays
valid. A non-success status ends the analysis as **`partial`** (a terminal status the store, SSE
layer and UI already understood but nothing ever wrote) with the agent's first warning as the
error — the artifact is still stored, because a blocked agent's report is what a human needs to
unblock it — and, critically, **`auto_push` is skipped**: an unattended push of a migration the
agent said it could not finish used to be the default outcome.

## Skill ↔ Agent Connection Map

| Skill                         | Used By                                    | Key Script                   |
| ----------------------------- | ------------------------------------------ | ----------------------------- |
| `helm-profile-create`       | `helm-profile`                           | `scripts/inspect-chart.sh` |
| `helm-version-check`        | `helm-scout`                             | `scripts/version-check.sh` |
| `helm-chart-discover`       | `helm-scout`                             | `scripts/discover.sh` (`--list-span` = the complete deployed→latest enumeration; `--list-recent` is capped and declares it); `scripts/listing-contract-test.sh` gates the trailer |
| `helm-chart-extract`        | `helm-prepare`                           | `scripts/extract.sh`       |
| `helm-chart-diff`           | `helm-analyzer`, `helm-prepare`        | `scripts/image-diff.sh` (Step 4, rendered image diff; defaults-first with a `--fallback-values` retry, since a chart with a required no-default value cannot render at defaults at all and had no image diff on any run; its degradation contract is gated by `make image-diff-check`); `scripts/crd-delivery.sh` (CRD Detection); `scripts/silent-noop.sh` and `scripts/changed-defaults.sh` (Step 2 values walks); the rest of Steps 1-3 inline bash |
| `helm-values-migrate`       | `helm-prepare`                           | inline agent logic           |
| `helm-migration-crosscheck` | `helm-prepare`, `helm-feature-review`  | inline agent logic           |
| `helm-validate`             | `helm-prepare`, `helm-feature-review`, `helm-k8s-compat`, `helm-crd-analyzer`, `helm-update-config` | `scripts/validate.sh`. `--deps-build` builds dependencies with `helmsman-chartcheck build` — the CLI over `internal/chartcheck` behind `discovery.EgressGuard`, so private ranges are refused. Resolves `$HELMSMAN_CHARTCHECK`, then PATH (`/usr/local/bin` in the executor image; `make install-tools` on a desktop), and never builds it; unavailable or not run is a WARN, never exit 6, and it never falls back to `helm dependency build` |
| `helm-crd-sources`          | `helm-crd-analyzer`                      | `helm-chart-diff/scripts/crd-delivery.sh` (inventory mode, empty deployed side) + inline bash + web |
| `helm-feature-analyze`      | `helm-feature-review`                    | inline agent logic + web     |
| `helm-feature-apply`        | `helm-feature-review`                    | inline agent logic           |
| `helm-chart-update`         | `helm-update-config`                     | inline bash                  |
| `shared/helm-repo.sh`       | all scripts needing helm repo access       | sourced helper (10-min TTL index cache; `--force-refresh` bypass) |
| `shared/check-comments.sh`  | `helm-values-migrate` (Step 6), `helm-feature-apply` (Step 5) | wrapper over `helmsman-commentcheck` — the CLI for `writeback.CheckCommentPolicy`, so the agent and the platform grade Safety Invariant #10 with one implementation. Forwards the binary's exit code **unchanged**: 0 clean, 3 disclose/advisory, 4 blocking, 2 the check did not run. Forwards flags unchanged too, `--advisory-only` included, which never exits 4 and withholds `key-dropped` (printing the withheld count). Resolves `$HELMSMAN_COMMENTCHECK`, then PATH (`/usr/local/bin` in the executor image; `make install-tools` on a desktop), and never builds it. The other half of the contract: `--json` prints the verdict as an object, and both callers must transcribe it into `result.json` `data.comment_check` — the two result schemas REQUIRE that member and `runner.ts`'s `commentVerdictError` refuses a result that omits it, says the check did not run (exit 2), or reports exit 4 over a `success` status. That makes a skipped check fail closed; it does not make the verdict forgery-proof, since it is still self-reported |
| `shared/state-scan.sh`      | `helm-upgrade` (single-call state detection), `/helm-watch` | read-only facts: profile, env versions, siblings, values, reports, ledger |
| `shared/smoke-check.sh`     | maintenance (run after editing any **file** under `.claude/skills/`) | bash-3.2/BSD portability lint (scripts **and** runnable ```bash blocks inside SKILL.md) + `grep -c \|\| echo` and unfiltered-`helm search repo` rules + mirror-drift gate |
| `tf-helm-inventory`         | `helm-tf`, `helm-profile` (IaC profile check) | `shared/tfcheck.sh inventory` over `helmsman-tfcheck` (`internal/tfhelm`, hcl/v2 `hclsyntax`): the app list and the named identity attributes only, nothing else read — real IaC repos keep credentials beside them. Exit 0 ok, 3 a tfvars file did not parse (reported, never dropped), 2 did not run |
| `tf-helm-values`            | `helm-tf`                                | `shared/tfcheck.sh fork-name` / `fork-values` (O_EXCL: never overwrites); reuses an existing fork for the same version; migration and validation by reference to `helm-chart-diff`, `helm-values-migrate`, `helm-validate`, `check-comments.sh` |
| `tf-helm-bump`              | `helm-tf`                                | `shared/tfcheck.sh set-app` on a copy under `upgrade/tf/` (byte splice of the literal's own range, re-parsed and refused if any other field moved); `scripts/fmt-guard.sh` formats before/after through `tofu fmt -` and requires exactly N moved lines, because real tfvars are often not fmt-clean; `git apply --check` on the patch |
| `shared/tfcheck.sh`         | the three `tf-helm-*` skills             | wrapper over `helmsman-tfcheck` (`internal/tfhelm`); exit 0 ok, 2 usage/did not run, 3 partial inventory, 4 refused |
| `kustomize-crd-inspect`     | none yet (A18's `helm-crd-analyzer`); operator ad hoc | `scripts/kustomize-pins.sh` — pinned CRD versions + `file:line` in a kustomize/directory checkout: remote `?ref=`, `releases/download/<tag>/` URLs, `helmCharts[].version`, and the `discovery.crdBundleVersionKeys` annotations on local CRD manifests; never clones, reads a checkout the caller provides at the provider row's `syncRevision` (`GET /api/v1/clusters/{id}/crds` → `providers[]`), nothing outside the root. Only a `bundle-annotation` row ties a version to a CRD group mechanically. Exit 0 ok, 2 did not run, 3 partial; `scripts/kustomize-pins-contract-test.sh` gates it in `make parity-check` |

---

## Safety Invariants

These apply to every agent and skill without exception:

1. **Helm CLI first** — always prefer `helm pull`, `helm show`, `helm search repo` over git cloning.
   Git is fallback only when the chart has no Helm repo or the version isn't published there.
   The switch is **`upstream.helmRepoUrl`, never `repoType`**: a `repoType: git` chart that also
   publishes to a Helm repo declares it and gets the helm path (only the index carries `appVersion`
   and the deprecation flag). Fall-through is **sequential, never a union** — a chart published both
   ways must not be listed twice. Both runtimes implement this: agent-side in `extract.sh` /
   `discover.sh` / `version-check.sh --git-url`, platform-side in `discovery.listVersions` and
   `workspace.fillSubchartsFromUpstream`, backed by the `chart_upstreams.helm_repo_url` column.
2. **No cluster mutations** — `kubectl` and `helm install / upgrade / delete / uninstall / rollback`
   are prohibited in all agents and skills. Enforced deterministically, not just in prose, by the
   `.claude/hooks/guard-cluster-commands.sh` PreToolUse hook, which **denies in every posture**
   (it ignores `HELM_UPGRADE_APPROVAL` entirely) and also covers `git push` and any `helm` command
   carrying cluster-connection flags, and `tofu`/`terraform` other than `version` and a non-writing
   `fmt` (an allow-list where the binary runs, wrapper prefixes included; elsewhere a deny-list
   of state verbs and a writing `fmt`). The executor declares the same set as `disallowedTools` deny
   rules. Hyphens survive the hook's normalization on purpose, so the repo path
   `helm-upgrade-configuration` can never look like the pair `helm upgrade`. The hook also reads a
   name the shell joins (`he'l'm`, `h\elm`, `g'i't`) as the joined name, judges a command with a
   backslash-newline continuation as each of its joined and unjoined readings (denying if any is
   denied, never allowing), and in every posture denies a program named by a variable or
   substitution (`$X`, `${X}`, `$(…)`, a backtick, or `eval`/`env`/`sudo`/`xargs`/`bash -c` given
   one); a variable as an argument stays allowed. A hook that outlives its `timeout` lets the
   command run, so in a pod (`TASK_FILE` set) the hook refuses a command over 64 KiB unread and
   one it has not finished judging after 30 s; `settings.json` gives the three Bash guards an
   explicit 120 s `timeout`. Write a longer report in parts with `cat >>`. The helm verb and
   `helm status` / `helm get` rules also hold for helm behind a wrapper (`env`, `sudo`, `doas`,
   `timeout`, `xargs`, `watch`,
   `nice`, `nohup`, `time`, `exec`, `command`, `stdbuf`, `setsid`, `ionice`, `coproc`, `builtin`,
   `busybox`/`toybox`), after `VAR=value`, `find -exec`, `eval`, `env -S` or `bash -c`, and inside
   a subshell, brace group, `$(…)` or a `$(…)` inside `${…}`, and with the name split by quotes
   inside a string `eval` or `-c` reparses (`bash -c "he'l'm uninstall x"`). The hook also
   refuses an ANSI-C word (`$'…'`) in a git, helm, kubectl, oc, tofu or terraform command other
   than a commit message (`$'un\151nstall'` spells a verb it would not see), `find -exec {}` as
   the program (quoted or escaped too), and a git or helm subcommand (helm `get`'s too) holding
   a variable, substitution or glob (`helm $V foo`, `git pu?h …`), and a program named by a glob
   that could match a name it keys on (`/usr/local/bin/[h]elm`, `k?bectl`), and reads
   `function f {` like `f() {`; `ash`, `yash`, `posh`, `rbash` and `lksh`
   count as shells. `trap`'s action and `watch`'s command are reparsed like `eval`; xargs's
   replace string (`-I`, `-J`, `-i`, `--replace`) is refused as the program, after a nested
   wrapper (`xargs -I{} env {} …`) or inside a shell, `eval`, `watch` or `trap` string; an
   unquoted heredoc body is lexed as bash reads it, so a quoted `)` cannot end a `$(` early; and
   in a pod `source`/`.` given a process substitution, a variable or stdin, or a shell given
   `<(…)` or stdin as its script, is refused. Still not seen outside a pod: a wrapper the hook does
   not know (`ssh`, `su -c`, `flock`, `chroot`, …) and a program or shell fed on stdin
   (`echo … | bash`); in every posture, a script file written first and run later (`bash x.sh`).

   **In an executor pod (`TASK_FILE` set) the hook is also an allowlist of program shapes**, its
   last pass, so a lexer misreading of which program runs becomes a refusal, not a capability.
   Each simple command, including those inside `$(…)`, `<(…)`, `if`/`while`/`for`/`case` bodies,
   functions and `[[ ]]`, must run an allowlisted data program (`ls`, `grep`, `jq`, `yq`, `cat`,
   `cp`, `diff`, `sort`, `mktemp`, the `helmsman-*` checkers, …), a bash builtin, a function
   defined in the same command, or one of the ruled programs. The builtins exclude `eval`, `exec`
   given a program, `trap` with an action other than a function so defined, `alias`, `enable`,
   `hash -p`, `coproc`, `select`, `set -k`/`-o keyword`, `set -a`, `-H` and `-o posix`, `shopt -s`
   of anything but `dotglob`, `globstar`, `failglob`, `nocaseglob`, `nocasematch`, `lastpipe`,
   `inherit_errexit` and `globasciiranges` (`nullglob` drops a word and shifts the next into its
   place), `unset` of a refused name (with `PATH` unset bash runs `./name`), and `export -f`. The
   ruled programs are: `awk` and `sed` with a literal program and no `system`/`getline`/pipe/`e` or
   program file (sed `w` and awk `>` file writes are admitted), `git` without `-c`, `--exec-path`,
   hook-running options or `difftool`/`submodule foreach`/`rebase --exec`, `helm` without plugins,
   `--post-renderer` or `push`, `tar` without `--to-command`/`-I`/`--checkpoint-action` or a remote
   archive (in an operand or a `-f`/`--file` value), `rsync` without `-e`/`--rsh`, a remote path or
   a remote `--files-from`, `sort` without `--compress-program`, `find` without `-ok`,
   `-files0-from` or a non-allowlisted `-exec`, `yq` without `--security-enable-*`, `tofu` and
   `terraform` with literal words only (no variable, glob, `find {}` or xargs replace string) and
   then only `version` or a `fmt` that writes no file, `curl` as a download only (an option
   allowlist: `-sSLfoOIikvwAHCr`, `--retry*`, `--max-time` and the like; headers only `Accept*`,
   `User-Agent`, `Range`, `If-*` and `Cache-Control`, written literally), the wrappers
   `env`, `timeout`, `xargs` (with a literal replace string) and `command` around an allowlisted
   program, and `bash`/`source` only on a workspace-relative path with a `/` in it (a bare name is
   looked up on PATH) and without `..`, a `dev`, `proc`, `fd`, `self` or `std*` part or an all-digit
   name, and with no `cd`, `pushd` or `popd` anywhere in the same command. GNU long-option
   abbreviations (`--to-c=`) count as the option they abbreviate. It refuses everything else:
   `sudo`, `flock`, `ssh`, `python3 -c`, `eval`, `bash -c`, a shell on stdin, `./script.sh`, a
   path-named program, an unquoted brace list after a ruled program or after `set`, `shopt`,
   `unset`, `wait`, `getopts` or `test`, a `{NAME}` redirection word, `${!x:=…}`, an assignment to
   `PATH`, `BASH_ENV`, `LD_*`, `GIT_*`, `BASH_CMDS`, `BASH_ALIASES`, `HELM_PLUGINS`,
   `HELM_DATA_HOME`, `XDG_DATA_HOME`, `PS4`, `GREP` (`zgrep` evals it), `PERL*` (`shasum` is a Perl
   script), `PYTHON*`, `KUBECONFIG` and `HELM_KUBE*` (an exec plugin), `TAPE`, `LESS*`, `OPENSSL_*`,
   `RSYNC_*`, `TF_CLI_*`, `POSIXLY_CORRECT`, `BASH_COMPAT` or another variable that changes which
   program runs or what it loads (other `HELM_*` names are admitted), an array subscript holding
   `$(…)` that bash would evaluate, a value written as `'a[$(…)]'`, `'($(…))'` or a numeric
   `$'\x…'`, an ANSI-C word that can spell an option or a subscript (`printf $'-v' PATH`,
   `wait $'-p'`, `[[ $'a[$(…)]' -eq 1 ]]`), a word arithmetic can read (a value, a `[[ ]]`
   operand, a subscript, a `${…}` body, a `for` list or a here-string) holding one of those
   names beside `=`, `++` or `--` (`x=PATH=1; (( x ))`), arithmetic that assigns through an
   expansion (`(( $v=1 ))`), a literal value that starts with `-`
   (`X=--config=…`), a `printf` format with `%n` (any length modifier), a glob or brace list, or
   built at run time, and input the lexer cannot
   close or reads differently
   from bash (an unterminated quote, an odd heredoc delimiter, `$[…]`, `${x@P}`, a quote inside
   `$((…))`, a comment or nested escape inside backticks, a `#` or `<<` inside `[[ ]]`, where an
   extglob pattern reads them as text, a quoted `[[` such as `[[""`, which bash runs as a command,
   and an extglob `@(` outside `[[ ]]`). The refusal names the shape and what to run instead.
   **Accepted gaps**: a file's content (`bash <relative script>`, `source <file>`, a git hook,
   `~/.gitconfig`, a kubeconfig exec plugin in `~/.kube/config`, and a symlink to `/dev/stdin` made
   by `cp -s`/`-P`/`-d`/`-a`/`-r`, `mv` or `rsync -a`, which `bash ./link` reads like any file
   written before it), helm downloader and getter plugins already installed, an allowlisted program
   replaced on disk by a pod user who can write a PATH directory, data bash re-evaluates as code at
   run time (`$((x))` or `${s:x}` on a variable holding `a[$(…)]`: only a value written whole in one
   word is refused, so one assembled from several words or variables, `x=a[; x+='$(…)]'; (( x ))`,
   or arriving by `read`, `printf -v`, `for` or a program's output is not), a variable or glob that
   expands to an option (`sort *` beside a file named `--compress-program=…`), and the hook file
   itself, which the pod user can overwrite (`backend:pod-guard-immutable`).

   **A second documented
   exception, for `git push` only**: `git push <remote> <src>:refs/for/<branch>[%metadata]` is
   `allow`ed, because `refs/for/*` is Gerrit's review ref and updates **no** branch — it opens a
   change, or adds a patchset to one, that a human still reviews and submits. Asking for review was
   the one thing the blanket deny made impossible while the shape that actually lands code (a write
   to `refs/heads/*`) was indistinguishable from it. Five conditions, and each is load-bearing:
   `TASK_FILE` unset (so it provably cannot fire in a pod, where nobody reviews anything, the
   server owns pushing, and `runner.ts` keeps its own `Bash(git push:*)` rule — the two floors
   agree rather than diverge); **one simple command** (no `;`/`&`/`|`/newline/`$(`/redirection, since
   this hook reads only visible text); **no flags at all** (`--force`, `--delete`, `--mirror`,
   `--tags`, `-o` — refusing every `-` token needs no allowlist and so stays complete as git grows
   options); a remote **name**, never a URL (a review ref says nothing about which host receives
   it); and push options restricted to a **metadata allowlist** — `%submit` LANDS the change, which
   is exactly the operator decision this preserves, and `%l=`/`%label=` vote in the pusher's name.
   An unknown option denies, naming it. The seven specialist agent cards still list `git push` as
   prohibited **for them**, which stays true: producing files is their job and committing is the
   user's. **A roadmap-only push to master** is the review push's sibling (authorised 21 Oct
   2026, since no review job can verify a roadmap change): `git push <remote> <src>:refs/heads/master`
   is `allow`ed when, read from git in the payload's `cwd`, every commit in
   `<remote>/master..<src>` changes only `docs/roadmap.md`, `docs/roadmap.html` or a file of the
   `docs/roadmap/` layout: `README.md`, `history.md`, the archived v1 pair, or a slug-named
   Markdown file directly in `missions/` or `items/` (widened 22 Oct 2026 for the per-repo
   mission files). Anything else there is denied, a source file because CI would run it and an
   agent instruction file (`CLAUDE.md`, `agents.md`) because sessions would load it. Same
   `TASK_FILE`, one-command, no-flag and remote-name conditions; no push option; the range must
   sit on the tracking master, hold no merge (a merge lists no files) and be read with
   `--no-renames` (a rename lists only its new name). A missing `cwd` or a stale tracking ref
   denies. Both exceptions need a flag-free `git push`, so a **git global option** ahead of a
   push (`git -C dir`, `--git-dir`, `--work-tree`, `-c k=v`, `--no-pager`) denies in every
   posture, as does an inline alias (`-c alias.*`, `--config-env alias.*`); the literal
   "git push" match used to let those through. Past the first option the hook fails closed:
   any later word `push` in that segment denies, because quoted option values normalize into
   extra words. Run the push from inside the repository instead. Because the Bash tool resets
   its cwd every call, both exceptions also accept exactly `cd <dir> && <push>` — `<dir>`
   absolute, plain text and an existing directory — and the roadmap check then reads git in
   `<dir>`. Never route a push through a wrapper script: the hook sees only the script's name,
   so its checks never run. **One documented
   exception** (ADR-0008): the same hook explicitly `allow`s creating/overriding a single kubeconfig
   Secret in a single namespace of a named throwaway dev cluster — gated on five conditions
   including `TASK_FILE` being unset (which every executor run sets, so the exception provably
   cannot fire in a pod) and `HELMSMAN_DEV_CONTEXTS` naming that cluster; unset, the hook denies
   exactly as before this exception existed. **A third exception** (ADR-0008 Amendment 1): outside
   a pod (`TASK_FILE` unset), the hook `allow`s cluster READS that cannot print Secret content.
   kubectl may `get`, `describe`, `explain`, `top`, `events`, `api-resources`, `api-versions`,
   `version`, `auth can-i|whoami`, `config current-context|get-contexts|get-clusters|view` and
   bare `cluster-info`; helm may `list`, `history` and `get metadata`, with `--kube-context` /
   `--kubeconfig` / `-n`. Refused on those verbs: a Secret named as the type, `--raw`, `--flatten`,
   impersonation (`--as*`), credentials (`--token`, `--server`, …), `-f`/`-k`, helm
   `--kube-token`/`--kube-as-*`/`--kube-apiserver`, any `$VAR`/`$(…)`/backtick, and kubectl behind
   a wrapper. The explicit allow covers a command only when every segment is such a read or a stdin
   filter (`jq`, `grep`, `head`, `tail`, `wc`, `cut`, `column`, `tr`, `sort` without `-o`) and nothing
   redirects to a file; otherwise the read is merely not denied and the CLI still prompts. `helm
   status` and `helm get values|manifest|all|hooks|notes` print chart-rendered content, so they are
   denied in **every** posture. Inside a pod kubectl stays denied in every form and `denyRulesFor()`
   keeps `Bash(kubectl:*)`. The agent cards that list kubectl as prohibited **for them** stay true:
   the pipeline reads the materialized workspace, never a live cluster.
3. **Read-only agents stay read-only** — `helm-upgrade`, `helm-scout`, `helm-analyzer`,
   `helm-k8s-compat`, `helm-crd-analyzer` never create, modify, or delete files.
   `.claude/hooks/guard-read-only-agents.sh` refuses their Bash file writes (redirects, `tee`,
   write verbs, in-place editors and (de)compressors, saving fetchers, substitutions in an
   unquoted heredoc body) and the `eval` / `sh -c` strings it cannot read, and in a pod of a
   read-only kind allows only `upgrade/out/result.json` and `upgrade/out/report.md`.
4. **Prepare writes are scoped** — `helm-prepare` may only write to `upgrade/` (extracted charts,
   reports) and generated values files. It never touches deployed chart directories.
   `valuesFile.searchLocations` is a **READ** list (where to find the previous values file — that
   base legitimately lives in the deployed dir for `git-sync` repos). The draft's **write**
   directory is `searchLocations[0]` **unless** that resolves inside a guarded `chartDir`, in which
   case the draft goes to `extraction.dir` (`upgrade/`) and the report names the redirect. This
   **draft-redirect rule** is documented behavior, not an improvisation: without it a profile that
   keeps `values-<env>.yaml` beside the chart would need an `update-config` token that cannot
   legitimately exist at prepare time, making its own declared target permanently unwritable.
   **Platform
   exception, by design:** the `values-migrate` kind exists precisely to produce an appliable tree,
   so the executor prompt directs `helm-prepare` to rewrite `environments/<env>/<chart>` inside the
   throwaway workspace — never a real deployment, and the server (not the agent) pushes it. This is
   why the pod's posture is `auto`. **The agent's values file is still discarded on the push path** —
   `applyTree` derives every values edit server-side — so a feature adoption's chosen values reach a
   repository as STRUCTURED EDITS gated at the orchestrator seam, never as that file (ADR-0023). **`helm-prepare` itself never touches the vendored chart body,
   `refresh-body` included**: a fat chart's Chart.yaml/templates/charts stay exactly as extracted
   through stage 1, byte-identical to the values-only prompt — the body edit is `helm-update-config`'s
   stage 2, a second Task the executor's main thread chains after stage 1 reports success (see the
   fat-chart `refresh-body` paragraph below and the Sub-Agent Interaction Protocol's headless-posture
   note). Teaching `helm-prepare` to sync the body itself was rejected: it would blur this invariant
   and cost two `PromptVersions` bumps (it maps to both `chart-diff` and `values-migrate`) for a step
   that already has its own agent and its own card.
5. (retired — numbering kept stable; code, schemas and ADRs cite the numbers around it)
6. **Explicit confirmation before mutations** — `helm-update-config` mutates a deployed
   environment only with a valid approval-ledger pair for that env (pending plan + hash-bound
   token the conductor writes on the user's real yes — see Sub-Agent Interaction Protocol). The
   token Write is an ordinary write — there are no `Write` allow-rules, so interactive sessions
   prompt on it exactly as on every other write; it is a review opportunity, not a unique gate.
   Headless runs authorize via the `HELM_UPGRADE_APPROVAL` posture (`auto` / `defer`). The
   deterministic gate is the `guard-deployed-dirs.sh` hook (token → allow, no token → deny in
   `enforce`). **Scope is set by the target, not by the agent**: a `feature-apply` into an
   `upgrade/` draft is an ordinary write — the same file `helm-prepare` regenerates freely under
   #4 — and only a chartDir-resident target needs a pair. Harness permission prompts are an **additional** interactive-only
   gate — platform runs have none (see the per-runtime note in the Sub-Agent Interaction Protocol),
   so the hooks carry it there. The platform's own analogue of this invariant is the
   `writeback_approvals` table: a hash-bound preview a push must match before it commits.
7. **No backup deletion** — old chart dirs are never deleted: backup-replace backs up via `mv`;
   sibling-dir leaves the predecessor dir completely untouched (it IS the backup).
8. **Deployment order enforced** — `helm-update-config` always follows `profile.deploymentOrder`
   (typically lower environments first) and asks before proceeding to each next environment.
9. **Git-repo chart dirs are never moved/renamed** — if `environments.<env>.chartDir` contains a
   `.git/` directory, it is a user-managed git repository. `helm-update-config` must sync files
   in-place (rsync, excluding `.git*` and `values-*.yaml`) instead of backup+replace. The user
   commits the changes themselves. **A locally patched vendored file is carried forward, never
   silently overwritten**: before the sync, `helm-chart-update` SKILL.md's Step 3a-patches
   three-way-merges (`git merge-file --diff3`) each such file against pristine upstream at both the
   deployed and target versions, and every declared values file plus the merge target is on a
   **preserve list** the sync excludes outright (anchored, so a same-named file elsewhere in the
   chart is not caught) — every one EXCEPT the chart's own `values.yaml`, which is vendored body
   and is preserved only when it IS the merge target. A patch that merges cleanly is restored over the fresh tree in Step
   3b-restore; one that cannot — removed upstream, conflicting, or already upstreamed — is **dropped
   and reported by name**, never silently discarded. This closes a gap the CLI itself always had (a
   plain rsync overwrote local template edits with no warning); on the platform a dropped or
   unverifiable patch downgrades the analysis to `suspect` rather than reporting a clean success (see
   the fat-chart `refresh-body` paragraph below).
10. **Comment handling** — when writing or modifying values files:
   - **Preserve** existing user and provider comments unless a new version's logic makes them
     irrelevant (e.g., comment describes a workaround the new version fixes natively). Note
     removals in dry-run review.
   - **Add** new comments only when they originate from the upstream chart's `values.yaml` or
     explain a major breaking change. Keep ≤60 chars. No verbose attribution on routine additions.
   - **Chart annotations are generator input, not documentation** — upstream `# @schema` lines
     (single-line and the block between two bare `# @schema` markers) and helm-docs tags
     (`# @default`, `@notationType`, `@ignored`, `@section`, `@raw`) are never copied into an operator
     values file; the `# --` description beside them is. The chart's own `values.yaml` keeps them
     (it is pristine upstream). When the target chart ships `values.schema.json`, the operator file
     gets a two-line header pointing at it, once, below its leading comment block; the write-back
     writes it (`PlanResult.SchemaPointer`, hashed). Implementation: `internal/writeback/annotations.go`.
   - **No own comment where nothing changed** — an adopted feature whose value equals the target
     chart default is not written at all (`equals-chart-default`), so it carries no
     `helmsman: adopted feature` comment; the merge brings a new key in with upstream's description.
   - **Deprecation markers** (`# deprecated <version>`) only when a `remove` rule fires on a key
     with a custom user value AND removal won't break chart logic. If it would break, suggest a
     migration instead.
   - **File structure stability** — never reorder sections, reformat indentation, or shift existing
     lines. Change only the specific value/key being acted upon. Minimize diff noise for reviewers.
   - **Stale comment detection** — flag comments referencing old versions or deprecated behavior
     in dry-run review; remove/update only with user consent.

   These five bullets are **graded, not merely asserted**. `helmsman-commentcheck` — the CLI over
   `writeback.CheckCommentPolicy` and `writeback.CheckValueEdits`, reached from a skill through
   `.claude/skills/shared/check-comments.sh` — decides them, and its exit code is the split: it
   **refuses** on `keys-reordered`, `reindented` and `value-restyled` (exit 4; file structure stability
   is stated absolutely above and is decidable from the base and the produced document alone —
   `value-restyled` is a key whose value still decodes to what it decoded to before while its line was
   rewritten, which is what regenerating the document instead of mutating it looks like from outside;
   it is withheld where another key on that same line was itself added, dropped or given a new value,
   because the line then had to be rewritten and the churn is not the untouched key's finding),
   **discloses** `comment-dropped` and `key-dropped` (exit 3 — this invariant *permits* dropping a
   comment a new version makes irrelevant, and a `remove` rule legitimately deletes a key, so neither
   may ever block), and merely **advises** on the two heuristics `comment-too-long` and `comment-stale`
   (also exit 3). Exit 2 means the check did not run, which is never the same as passing. The refusal
   lands on the agent's **report**, never on the write: `helm-values-migrate` leaves its draft on disk
   (refusing the write leaves the operator with no values file at all) and `helm-feature-apply` restores
   its own `$BACKUP_FILE` instead.

   The two value-edit rules run from the **CLI only**. The platform's own two call sites pass the
   upstream chart defaults as the base, where a key the operator never overrode is absent by design and
   an upstream line is nobody's to preserve, so `CheckCommentPolicy` does not call `CheckValueEdits` and
   must not be made to. `--advisory-only` withholds `key-dropped` for the same reason and prints the
   withheld count rather than swallowing it. All four structure rules walk **mappings only**, so a key
   nested inside a sequence item (`env`, `tolerations`, `volumes`, `ingress.hosts`) is graded by none of
   them; that is a documented limit, not an oversight, and widening the walker is a change to all four.

## Shell Command Style — why `deploy/` is in scope

For read-only workspace checks (state detection, profile-existence checks, file lookups):
- Run each check as its **own separate Bash tool call** — do not bundle multiple checks into one
  `cmd1; cmd2; cmd3` or newline-chained string. Permission allow-rules match the **literal prefix**
  of the whole command string; a chained block that starts with `echo "label"` will never match a
  rule for the real command that follows, no matter how many rules exist for it.
- Do **not** prefix trivial read-only commands (`ls`, `find`, `cat`, `grep`, `git status`, etc.)
  with `rtk` or any other wrapper unless the user's own instructions require it. These commands are
  already free (auto-allowed) in their plain form — wrapping them converts a free call into one
  that needs an explicit allow-rule, and gains no benefit for output this small.
- Do **not** add `echo "--- label ---"` separators before a check purely for readability — it adds
  a permission-prompt without adding value the user can't get from the command's own output.

**Script portability policy**: every script under `.claude/skills/`, `.claude/hooks/` **and
`deploy/`** must run on macOS `/bin/bash` 3.2 **and** modern bash, with BSD userland — no
`declare -A`, no `mapfile`/`readarray`, no `grep -P`, no `\s` in sed/grep/awk, `local` only
inside functions, **and no heredoc inside a command substitution**; `set -euo pipefail` stays.
After editing a script run `bash .claude/skills/shared/smoke-check.sh` for `.claude/` — it also
fails on `.claude/skills` ↔ `.github/skills` mirror drift — or `bash deploy/lib/portability-check.sh`
for `deploy/`.
Why `deploy/` is in scope and why a heredoc inside `$(...)` breaks bash 3.2: `docs/agent-context.md`.

`deploy/` is in scope because `deploy/kind`, `deploy/kina` and `deploy/local` exist to be run on
a dev Mac, i.e. on bash 3.2 — and it was out of scope until a heredoc inside `$(...)` killed
both `cluster.sh` files on master. That is the newest rule and the least obvious: bash 3.2 reads
an apostrophe in such a heredoc body as an **opening quote**, never finds a closing one, and
swallows the rest of the **file**, so the script dies with `unexpected end of file` at its last
line — hundreds of lines from the text responsible, and only on Macs. Quoting the delimiter
(`<<'EOF'`) does **not** help; the command-substitution scanner runs first. Capture is the
problem, so redirect instead (`if [ "$rc" -eq 0 ]; then exec 3>&1; else exec 3>&2; fi;
cat >&3 <<EOF`) or emit the body from a function and pipe it (`_sql_x | psql -f -`, as
`clone-remote.sh` does). The gate rejects the **shape**, not an odd apostrophe count: the count
flips on an unrelated comment edit, so `bash -n` alone only ever catches it after it has already
shipped.

## Profile Schema

The profile YAML schema is fully documented in `.claude/skills/shared/config-schema.yaml`.
Key top-level sections: `chart`, `upstream`, `extraction`, `valuesFile`, `backup`, `environments`,
`deploymentOrder`, `migration.rules`.

Template variables available in rules and patterns: `{chartVersion}`, `{appVersion}`, `{env}`,
`{env.domain}`, `{env.overrides.*}`.

## Maintenance trigger index

Each entry has a row in the `helmsman-maintenance-rules` skill. Adding a row means adding its trigger here too.

**Keep agent/skill `description:` frontmatter keyword-rich** — the description is how Claude Code
discovers which agent or skill to load. Vague descriptions cause silent routing failures.
`helm-scout` is the worked example: its description listed "find appVersion" but nothing matching
"which chart version has appVersion X" or "all versions between", which is the question users
actually arrive with.

- Add a new agent
- Rename an agent
- Add a new skill
- Change a skill's script path
- Add a new migration rule action
- Change pipeline order or gates
- Change comment handling policy
- Change report export behavior
- Change sub-agent protocol (ledger / envelope / markers)
- Change which ledger `operation`s authorize a chartDir write
- Change a `valuesFile` / `searchLocations` constraint
- Change what a chart-version bump requires
- Change what a fat chart's values-only migration REPORTS
- Change how the body strategy is decided or verified
- Change where the DEPLOYED chart tree comes from
- Change what happens when the values merge cannot run
- Change what the push carries from the agent's values file
- Change what a `refresh-body` migration does or reports
- Edit any **file** under `.claude/skills/` (SKILL.md and `config-schema.yaml` included, not just scripts), `.claude/hooks/` or **`deploy/`**
- Change how the rendered image diff is produced
- Change the span-honesty gate
- Change what a version listing enumerates, or how a report presents it
- Add or remove a platform `TaskKind`
- Add or remove a **direct-plane** `TaskKind` (`v1.PlaneDirect`)
- Change what a reports bundle contains or how it names members
- Change what an instant panel shows, or its AI twin
- Add a global (cross-release) listing endpoint, or a UI nav section
- Add a project-scoped read
- Add a route under `/api/v1` carrying a resource id in its path
- Add a route under `/api/v1` carrying a resource id in its **body**
- Add or change a route's minimum role
- Change which kinds the AI Analyze panel offers
- Touch the AI Analyze preflight panel or its chain
- Change how the AI Analyze chain is sequenced
- Change what a feature adoption applies
- Change how an adopted feature value reaches the repository
- Add or change an artifact quality tier
- Change how a quality VERDICT is explained
- Change what the workspace bundle materializes
- Change how the migration output tree is seeded
- Change which prior analysis a chained step consumes
- Dial a NEW third-party host from the server
- Change how a principal is authenticated
- Add a directory auth provider
- Change what the local clone copies or rewrites
- Change what CD pins, how the release version is computed, or which release MODES exist
- Change how the UI is served, or which path the public route sends where
- Change a per-component CI Jenkinsfile or the shared Jenkins library
- Edit `.claude/settings.json` or add a hook (a new hook also needs its floor as prose in every hookless runtime's context file — `.claude/contract-tests/hookparity.test.mjs`)
- Edit a result schema in `internal/orchestrator/schemas/`
- Change a Go fact another tree is checked against (`contracts/`: a label vocabulary, a config env name, `v1.AgentForKind`, `READ_ONLY_KINDS`, the go directive, a result schema)
- Add a `cache.Inputs` component
- Edit an agent card that a `TaskKind` maps to (`v1.AgentForKind`)
- Edit a direct-plane prompt (`internal/orchestrator/prompts/*.md`)
- Change how the agent-asset cache component is derived
- Add a value to a result-schema enum
- Add a chart upstream `repoType`
- Change what a scope change DOES to a release
- Change what a cluster's scope can express
- Add a cluster connection kind
- Add a list-valued `cluster.*` chart value
- Add a column to `clusters`
- Add a column to `chart_upstreams`
- Add or change an upstream-detection signal
- Add a `HELMSMAN_*` env var
- Add or remove a chart credential, or change how one is sourced from Vault
- Give the SERVER pod a new third-party credential, or change the direct-LLM plane's readiness
- Change where a browser-entered credential is stored (`internal/credstore`, `runtimecreds`)
- Change what a UI-configured notification channel is, or how the notifier resolves channels
- Change what the version table lists
- Change what deletes `chart_versions` rows
- Change where per-version chart metadata comes from
- Change how appVersions are ordered or matched
- Add a path that computes upgrade candidates
- Change discovery scope or prune semantics
- Add a discovery source
- Change how Argo CRD provider candidates are recorded
- Change how a git upstream's chart directory is located
- Change what a kubeconfig mount implies (chart)
- Change what registration checks
- Change cluster identity or the duplicate rule
- Change how uploaded kubeconfig credentials are stored
- Change which artifact qualities a promotion accepts as a SOURCE
- Add a promotion tier
- Change what an instant panel reads for an ARGO-sourced release, or how out-of-sync is explained
- Change what promotion reads for an ARGO-sourced release
- Change what the promotion gate checks
- Add an input that RELAXES a promotion refusal
- Change how a chart source is identified across releases
- Change what an ARGO-sourced analysis reads
- Change what the deployment-repo row must MATCH on an argo release
- Change what an analysis READS (its source basis)
- Change what a vendored subchart re-vendor does
- Change what an UNMANAGED pin reports, or how a researched companion pin is applied
- Change how an edit is ROUTED across a release's declared values files
- Change how the merge-target values file is chosen or classified
- Change how an image-tag pin is MAINTAINED
- Change what a DEPENDENCY image pin or a sibling chart dependency does
- Change what the chart dependency preflight checks or when it runs
- Change which changed defaults are PINNED, or how a pin is written
- Change where chart-default documents come from
- Change what the chart-body gate compares
- Change what an output EXCLUSION means, or what the mirror may delete
- Change what an upgrade records next to the chart
- Change what a promotion writes to a repo
- Change what the **deployed-dir** guard allows (`guard-deployed-dirs.sh`) — a new absolute floor needs its prose twin too
- Change how a repo path becomes a filesystem path
- Change what the cluster guard allows (`guard-cluster-commands.sh`) — a new absolute floor needs its prose twin too
- Change what the read-only guard refuses (`guard-read-only-agents.sh`) — a new floor needs its prose twin too
- Change how the run budget is enforced or recorded
- Change how a project quota is charged or admitted (`plan()` admission, `project_charges`, `quotaRefusal`, `project_alerts`)

- Change how a Terraform/OpenTofu-deployed release is read or edited (`internal/tfhelm`, `helm-tf`)
