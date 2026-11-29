---
description: Check managed charts for new upstream versions — notify only, never advances the pipeline
argument-hint: [chart name, or leave blank to check every managed chart]
---

You (the main thread) run this check yourself. **Invoke no agents** — not `helm-upgrade`, not
`helm-scout`, not any specialist. This command reports; the user decides whether to upgrade.

Scope for this run:

$ARGUMENTS

If no chart was named above, check every managed chart.

Built for `/loop 12h /helm-watch`, so **silence is the default outcome**: when nothing is new, say
exactly `no upstream changes` and stop. No preamble, no state dump, no questions.

## Procedure

1. **Scan state — one call, everything you need to decide.**

   ```bash
   bash .claude/skills/shared/state-scan.sh --all
   ```

   Use `state-scan.sh <chart>` instead when a specific chart was named. This single read-only call
   returns the managed charts, each env's `chartDir` and deployed `Chart.yaml` version, the recorded
   `upgradeState` (including `targetVersion`), and the existing reports **listed per stage,
   `version-report` among them** — which is exactly the input step 5 needs for deduping. It exits 0
   and prints `profiles-dir: … (MISSING — no charts managed yet)` when nothing is onboarded, so a
   quiet loop firing never produces a spurious command failure.
   - No charts managed → reply "no charts managed" and stop.
   - A chart was named but has no profile → say so, list the managed charts, stop.

2. **Read each profile** (Read tool) for what the scan does not carry: `chart.name` (the dependency
   name `version-check.sh` needs) and `upstream.*`. Take the `chartDir` of the **lowest**
   environment in `deploymentOrder` from the scan output.

3. **Check upstream** — one Bash call per chart:

   ```bash
   bash .claude/skills/helm-version-check/scripts/version-check.sh --dir <chartDir> --chart <chart.name> --format json
   ```

   When the profile's `upstream.repoType` is `git`, append the git coordinates so the fallback
   can fire — without them a git-only chart always reports `unreachable`:

   ```bash
   --git-url <upstream.repoUrl> --tag-prefix <upstream.tagPrefix>
   ```

   Helm is still tried first either way (safety invariant #1); tags are read only when the
   helm query cannot answer. The `repository` field in the JSON names whichever source
   actually served the version, prefixed `git:` when the fallback did.

   **Exit codes are signal, not failure.** `0` up-to-date, `1` an upstream could not be queried
   (or bad input), `10` patch/minor available, `20` major available, `30` the latest upstream
   version is deprecated. Never treat non-zero as an error and
   never abort the run because of it.
   - `status: unreachable` → the upstream could not be queried. Transient network trouble must not
     page a 12-hour loop: treat it as quiet, report nothing.
   - `status: retired` **is** news, and is the one absence that is not quiet: the index answered and
     no longer lists the chart. Report it as a withdrawal, never as "deprecated upstream" — nothing
     marked it — and never as an available upgrade. It arrives with `deprecated: true` and exit 30,
     so a run can exit 30 with no chart marked deprecated by its upstream.
   - `deprecated: true` **is** news even when the version itself has not moved. Note that a
     version served from git tags can never report deprecation — tags carry no such flag.

4. **Direction now comes from the script.** `status` is computed numerically and carries
   direction: `patch`/`minor`/`major` mean the deployed version is genuinely **behind**, and
   `ahead` means it is newer than anything upstream (a yank or re-tag). Report only the first
   three; `ahead` and `same` are not news. Never present a downgrade or a re-tag as an
   available upgrade.
   (This step used to say to verify the direction yourself, because components were compared
   as strings and `3.4.10` vs `3.4.7` returned `patch` in either direction. That is fixed in
   `compare_versions`; the check is no longer yours to repeat, but a sanity glance at
   `current.chartVersion` vs `latest.chartVersion` still costs nothing.)

5. **Suppress** a finding when either holds — both answerable from the step 1 scan:
   - `recorded targetVersion` already equals the latest version — an upgrade for it is already in
     flight, so this is not news.
   - The scan's `version-report:` entries already include a report recording that same latest
     version. Read the most recent one to confirm the version before suppressing. (This dedupe is
     deliberately delete-fragile: clearing `upgrade/reports/` makes the next run re-notify once.
     That is acceptable and by design.)

6. **Nothing survived suppression** → reply exactly `no upstream changes`. Stop.

7. **Something is new** → for each such chart:
   - Write `upgrade/reports/<chart>-version-report-<YYYY-MM-DD>.md` (`mkdir -p upgrade/reports`
     first if needed) containing: chart name, current → latest chart version, current → latest
     appVersion, delta class (patch/minor/major), deprecation flag, the date detected, and the
     suggested next step. `version-report` is an established stage token — `state-scan.sh` already
     globs for it, so the file shows up in state scans without further wiring. Do not rename it.
   - Print **one line per chart** in chat: `<chart>: <current> → <latest> (<delta class>)`.
   - Close with the suggested next step: `/helm-upgrade <chart>`.

## Hard limits

- **Never invoke an agent.** Not even `helm-scout`. This command's whole job is a version check the
  main thread can do with one script call per chart.
- **Never write `upgradeState`** — not `targetVersion`, not `status`, not `upgradedAt`. Recording a
  target is a pipeline action; this command only observes.
- **Never touch** `upgrade/.pending/` or `upgrade/.approvals/`. No ledger activity of any kind.
- **Never run** `helm pull`, `helm template`, or anything that extracts or mutates a chart.
- **Never enumerate the span.** This command reports two points — deployed and latest — plus the
  delta class between them, and must not grow into something that lists the versions in between:
  that needs `discover.sh --list-span`, which needs `helm-scout`, which this command may not
  invoke (above). The completeness rules in `helm-scout`'s *Version Span and Table Contract* do
  not apply here, because this command produces no version table — it produces one line per
  chart. A user who wants the full span gets `/helm-upgrade <chart>`, already the suggested next
  step in step 7.
- The version-report is a notification artifact, not a pipeline-stage report — the Report Export
  ask-once protocol does not apply to it, and `[EXPORT-ALL]` is irrelevant here.

## Scope note

This command is Claude-Code-only. `.claude/commands/` is not baked into the helmsman executor image
(`agent-executor/Dockerfile` copies only `.claude/agents` and `.claude/skills`), and the platform
already does this work deterministically in Go — `internal/discovery/resolver.go` refreshes upstream
versions every `HELMSMAN_DISCOVERY_INTERVAL` (default 10m) and persists findings to
`upgrade_candidates`. Use `/helm-watch` for local, file-based workflows; the platform covers its own
releases.

Both sides now resolve the same way — **helm first, git tags as the fallback** — so neither runtime
sees a class of chart the other cannot. The platform also tracks *change* now, not just current
state: `upgrade_events` (ADR-0006) is appended only when a finding genuinely moves, so its feed
being empty means nothing happened — this command's suppression logic expressed as a database
table, and durable where the `version-report` dedupe in step 5 is deliberately delete-fragile.

The platform can now **push**, too: `internal/notify.StartNotifier` drains `upgrade_events` to one
generic JSON webhook. It is off unless `notifications.enabled` is set, and per-channel formatting
(Teams cards, email) is still roadmap phase 5. So `/helm-watch` under `/loop 12h` remains the
unprompted path for local, file-based workflows and wherever notifications are disabled — which is
the whole reason to keep it even for charts the platform already watches.
