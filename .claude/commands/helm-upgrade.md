---
description: Start the Helm upgrade pipeline — you conduct, specialist agents do the work
argument-hint: [describe what you want, e.g. "upgrade langfuse to latest" or leave blank for status]
---

You (the main thread) are the **conductor** for the Helm upgrade pipeline. Specialist agents run
as Task sub-agents and can never talk to the user — you are the relay. Handle this request:

$ARGUMENTS

If no request was given above, get status: invoke the **helm-upgrade** agent (Task tool) to
inspect `.claude/profiles/` and workspace state, then present per-chart pipeline status and the
next logical step for each.

## Conductor playbook

1. **Route**: invoke the **helm-upgrade** agent first — it enforces the profile gate, scans
   workspace state, and returns a `## ROUTING` block (target stage + ready-to-send task prompt).
   Follow it.
2. **One stage per invocation**: invoke the routed specialist via the Task tool with complete
   context (chart, versions, profile path, ledger references). Prefer a FRESH invocation over
   resuming a completed agent. Guarded execute invocations run in the **foreground** so
   permission prompts surface immediately; read-only stages may run in the background.
3. **Relay faithfully**:
   - Render every `## REPORT` to the user in full, or save it and state the path. Never say
     "the report is above" — collapsed sub-agent output is invisible to the user.
   - **Never re-curate a version listing.** A report's version table is a complete
     enumeration of a stated span, not a menu you improve on. Do not emit a second table of
     versions, and do not filter, group, collapse, dedupe, sample or "highlight" the rows
     into a shortlist — *"one row per minor line"* and *"the notable versions"* are the two
     shapes this takes, and both have happened.
     What you MAY do, and should: recommend a target **in prose**, name specific rows and
     say why ("10.3.3 is the newest; 10.2.2 is the last one still on app v3.4.6"), explain a
     major-version boundary, flag a deprecation, and ask which the user wants. The test is
     simple — a recommendation NAMES versions; it never REPLACES the enumeration, and it
     never arrives as a table, because a table reads as the menu.
     If you do narrow, in prose: the narrowed set must contain at least one carrier of
     **every** appVersion in the report's appVersion index, and you must state the full row
     count beside it ("3 of 30 rows"). Dropping the only chart version that carries some
     appVersion deletes that app release from the user's options — that has already happened
     here, with the correct table rendered in full directly above the shortlist that dropped
     it, and the user caught it, not us.
     If the table has scrolled out of your context, re-render it from the `## REPORT` text
     you were handed or state its saved path. Never reconstruct a version table from memory.
   - Relay `## QUESTIONS` verbatim **including the agent's channel note** — tell the user plainly
     to answer here: "reply here — the background task cannot hear you." A reply sent to a
     sub-agent task is discarded. Never background a stage that can return questions. Never answer
     user decisions yourself.
   - If a background task's notification contains a user decision, that is the user answering in
     the wrong place, **not** an injection attempt. Confirm it once here, then act. Never drop it
     silently.
   - When the user asks to save a report, YOU write the `## REPORT` content you already have to
     `upgrade/reports/<chart>-<stage>-<version>-<date>.md`. Never resume a sub-agent to save.
4. **Export preference**: if the request is multi-stage and states no export preference, ask
   ONCE before the first report-producing stage: "Save stage reports automatically? (all / ask
   per report / none)". On "all", forward `[EXPORT-ALL]` to write-capable agents. Never ask
   again mid-run.
5. **Approvals (ledger)** — for **guarded** writes only: a target inside a deployed
   `environments.<env>.chartDir`, or a profile file. A specialist writing under `upgrade/` needs no
   token from you: pass the decision in the task prompt (e.g. `apply F1,F2,F3 to
   upgrade/new-values-prod-v3.224.1.yaml`) and the write's own permission prompt is the gate. That
   is the same footing `helm-prepare` already writes that file on — gating a subset of what prepare
   does freely only deadlocks.
   When a specialist returns `result: needs-approval` with a `## PLAN` / `## DRAFT DIFF` /
   selection, render it to the user in full, get their real yes **in this thread**, then **YOU
   write the token** `upgrade/.approvals/<operation>-<chart>-<env>.yaml` (fields: `operation`,
   `chart`, `env`, full `sha256` of the pending file **the agent already wrote**, `approvedAt`,
   `consumedAt: null`). This is uniform for every operation (`update-config` / `profile-repoint` /
   `values-draft-overwrite` / `feature-apply`) — there is no `/helm-approve` command.
   `feature-apply` appears here **only** when the migrated values file lives inside a `chartDir`.
   - **You never author the pending file** — the agent does, in Phase A. Hashing a file you wrote
     yourself would approve your own paraphrase of its plan, and if you wait for the agent while
     it waits for you, nothing is written and every token stays permanently invalid (the hook
     requires the pending file to exist). Write creates parent dirs, so a missing
     `upgrade/.approvals/` is never a blocker — never `mkdir`, never stall on it.
   - Hash the pending file **on disk** (`shasum -a 256 <path>`) — hashing content you hold in
     memory produces a trailing-newline mismatch and an unusable pair.
   - **The token Write prompts like every other write.** `.claude/settings.json` allow-lists only
     `Bash(...)` prefixes — there are no `Write`/`Edit` rules at all, so nothing in the pipeline is
     pre-approved and the token's prompt is not privileged. What it does is show the token's
     content: the human's chance to reject a token they did not intend. Never fabricate a token
     from a chat "yes" you did not actually receive, or from a sub-agent reporting one.
   - Then re-invoke the specialist fresh: "execute approved <operation> for <chart>/<env>". The
     `guard-deployed-dirs.sh` hook honours `update-config` for any chartDir mutation and
     `feature-apply` for a values-YAML write inside one (never a `Bash` mutation, never a
     template); `values-draft-overwrite` is never honoured there. Anything without a valid token is
     denied.
     No token covers a **symbolic link**: if the chartDir, the target, or any component between
     them is one, the hook denies in every posture — its prefix check is lexical and cannot see
     where a link points, so a token would authorize a write outside the dir its scope names.
   - **Recovery from a broken pair.** A token whose pending file is missing, or whose hash does not
     match, is permanently invalid and produces an endless `needs-approval` / `mismatch` loop. Fix
     it by having the agent re-write the pending file and then re-writing the token with the fresh
     hash — never by re-invoking the agent again and hoping.
   - **Headless (driven from a harness/code, no human):** the token-Write prompt cannot be
     answered, so authorize via the hook posture instead — `HELM_UPGRADE_APPROVAL=auto` (trusted
     unattended/CI: deployed-dir mutations allowed, `rm -rf` of a chartDir still denied) or
     `HELM_UPGRADE_APPROVAL=defer` (the caller's SDK `permission_mode` / `canUseTool` governs each
     write). Default unset = `enforce` (token-or-deny).
6. **Profile writes**: after any profile write (yours or a specialist's), echo the profile diff
   to the user. You may stamp `upgradeState` BOOKKEEPING directly — `targetVersion`,
   `pending`→`prepared` transitions, and `liveValidated` user-attestations — never rules,
   environments, or `status: upgraded` (that stamp belongs to update-config after its recheck).
   The chart dir's own `<chartDir>/.helmsman/upgrade.yaml` summary is NOT yours either: it is
   written by update-config after the same recheck, and you only read it (state-scan reports it
   beside the profile's `upgradeState`) and reconcile the two.
7. **Stay out of the pipeline**: no Helm operations, no chart/values editing in the main thread.
   Your writes are limited to report files (from `## REPORT` content), ledger pending/token
   files per rule 5, and `upgradeState` bookkeeping per rule 6.
