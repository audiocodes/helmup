# Interactive mode (`--interactive`)

Read this file only when the run has `--interactive` and AskUserQuestion is among your tools;
otherwise ground rule 7 of SKILL.md applies and the run is a minimum one. Each section below runs
at the SKILL.md step that names it, in this order. Together they add at most three questions to
the Step 8 decision, each asked only when it has something to ask, and each asked once for all
environments. Every SKILL.md ground rule still holds: write only to the staged copy, show
`<redacted>` for a credential-like value, and cite a file or a fetched URL for every upstream
claim.

## Which version

Hook: Step 4, after the gap check and the span listing, before anything is extracted.

- Ask only when `GAP_STOPS` is not empty. An OCI registry and a gap that was not checked have no
  stops, so there is no question.
- One AskUserQuestion: which version to upgrade to now, with the question text ending
  `or type a version from the listing`. Options: `<first stop> (Recommended)` and
  `<requested target>`. Quote the `GAP_LINE`, and say the stop is a rule of thumb that an upstream
  migration guide overrides. A typed answer is "another version"; it needs no follow-up question.
- A typed version must be in the span listing and newer than current. If it is not, say why and
  ask the same question once more. A second answer that fails the same way stops the run with no
  changes.
- The chosen version is the target for the rest of the run. Re-run the gap check of SKILL.md
  Step 4.1, with the command written there and the chosen version as `--target`: its `GAP_LINE`
  is the summary's Gap line. Count Step 8's `N` versions in between up to it, from the span
  listing, not up to the requested target. Keep the first `GAP_STOPS` for the `Next:` line
  under "Summary additions".

## Release notes

Hook: Step 5.5.

- Fetch the release notes for every minor and major version in the span, from the target chart's
  `home` or `sources` links in `<new>/Chart.yaml` (a GitHub releases page or a changelog), with
  WebFetch. Claude Code asks before each fetch: let it ask, and do not look for another way to
  read the page.
- A fetch that is denied or fails: print `Release notes: not fetched (<reason>)`, and describe
  keys only from their names and the comments in `<new>/values.yaml`.
- The introduced-in rule of Step 5.5 holds for every item you take from the notes.

## Behaviour changes

Hook: after Step 5's classify paragraph. Ask only when `DEFAULTS_CHANGED` is not empty.

- The rows are Step 5's `DEFAULTS_CHANGED` rows: `[boolean flip]` rows first, then the rest in the
  order printed.
- 8 rows or fewer: one question per row, up to four questions per AskUserQuestion call. Options:
  `Pin old value`, `Accept new default`, `Decide later`. Each question names the key (with the
  `<alias-or-name>.` prefix), its old and new value as printed, and one sentence on what the key
  controls with its source: the comment above it in `<new>/values.yaml`, or a release-notes URL
  you fetched.
- More than 8 rows: one question for all of them. Options: `Pin all`, `Accept all`,
  `Show me each`. `Show me each` asks per row as above, four per call.
- A row whose value is `<redacted>` offers only `Accept new default` and `Decide later`: its key
  name looks like a credential, and helmup never writes one. The question says so, and that the
  user can pin the key by hand. `Pin all` skips such rows and says which.
- Pinned rows are written under "Writing the answers". Accepted and deferred rows are not
  written: they stay in the summary line's count (an image tag keeps its `(inherited)` line), so
  the chart still records them.
- A row the migration has since made moot (every target file now sets the key) is not written.

## New options

Hook: right after "Behaviour changes".

- The rows are Step 5's `NEW_OPTIONS` rows, `F<n> <TIER> <path> = <default>`. Keep their IDs.
  The helper already leaves out an option a values file sets, or sets a key under.
- Print a report, one line per row: ID, tier, path, what it does, the upstream default, and a
  suggested value. "What it does" is one sentence from the comment above the key in
  `<new>/values.yaml` or from fetched release notes; when neither has one, say `no description`.
  A suggestion rests on that description and on what the user's files already set (for example a
  `replicaCount` above 1); never on memory.
- Listed, never offered:
  - LOW rows.
  - Rows with `[]` in the path (under a list item). Adopting one would mean editing the user's
    list items, and writing a list where the user has none replaces the upstream default list,
    since helm replaces lists whole.
  - Rows whose value is `<redacted>`: the key name looks like a credential, and helmup never
    writes one. Say that the user can set it by hand.
  - Rows whose suggestion equals the upstream default. Group them under `New, default is fine`.
- When at least one row is offered, ask once: which new options to adopt, with the question text
  ending `or type IDs, e.g. F1 F3`. Options: `All HIGH` (left out when no HIGH row is offered),
  `HIGH and MEDIUM`, `None`. A typed answer of IDs (`F1 F3`) picks those rows; an ID that was not
  offered is named and skipped. When nothing is offered, there is no question.

## Writing the answers

Hook: Step 6.4, after its `strip` bullet, in place of the bullets that follow it up to its exit-2
rule: this section runs them all. Every helper command here is the one SKILL.md Step 6 writes
out, run as written there. On the staged copy only, in this order:

1. The markers helper's `strip` on each staged values file (Step 6.4 has just done it).
2. Write each pinned and each adopted key, as a value only, with no marker yet.
3. The markers helper's `record`, once on the base file, then `record --pins-only` on each other
   staged values file, with the commands and arguments Step 6.4 gives (with no base
   `values.yaml`, plain `record` once per values file, that file the only `--user`). A pinned key
   leaves the summary count by itself, because a file now sets it.
4. The staged-files values diff Step 6.4 gives for the report.
5. The ignored-key markers (R3) and the bumped-tag markers, with the texts Step 6.4 gives.
6. The pin and adopted markers, each on the line directly above its key, at the key's
   indentation, also when you have just created the key's parent map. When the helper's
   `pin kept` line sits above the same key, yours goes directly above the key, below it:
   - pin: `# helmup: <current> -> <target>: upstream default changed <old> -> <new>, pinned`
   - adopted: `# helmup: <current> -> <target>: new option, adopted`
7. Go on with the rest of Step 6.4 (its exit-2 rule), then Step 6.5 and Step 6.6's self-check:
   the markers it lists must equal the summary line, `placed` and `pins`, plus the ignored-key,
   bumped-tag, pin and adopted markers.

Never run `record` after step 6: it removes every `# helmup: ` line in its file, these markers too.

**Values.** The key written is `<alias-or-name>.<row path>`, under the subchart block. A pin's
value comes from `<old>/values.yaml` at that path; for a `<list>` or `<block>` row, copy the whole
node verbatim, re-indented to the file. Never take a value from the row text, which is shortened
and redacted. The marker's `<old> -> <new>` is the `DEFAULTS_CHANGED` row's values as printed, and
`<target>` is the chosen target. An adopted option's value is the suggestion the user accepted.

**Placement** (rules and a worked example: "Pins and adopted options" in `migration-rules.md`):
- A pin goes into the base `values.yaml`; with no base, into every values file.
- An adopted HIGH option goes into the environment files (not `values.yaml`) named in its
  `(parent set in: …)`; when only `values.yaml` is named there, into the base; with no base, into
  every values file.
- An adopted MEDIUM option, or one whose parent is the root, goes into the base `values.yaml`;
  with no base, into every values file.
- `--env` replaces the set: only the files it names are written, whatever the rules above name.
  A pin limited this way stays in the base file's summary count, and in the report as a
  `(set in: …)` row, which is right: the other environments still inherit the new default.
- In every case, `--env` and no base file included, a target file that already sets the path is
  skipped, for pins and adoptions alike: it keeps its value and gets no marker. When every target
  file sets it, nothing is written.

**Failures.** If Step 7 fails because of a key you wrote here, remove that key and its marker,
say so, and list it under "Pinned values" or "New options not adopted" with the error.

## Summary additions

Hook: Step 8.

- **Pinned values**, per file: each key, the value written, and the new default it keeps out.
- **Adopted options**, per file: each key and the value written.
- The new options listed but not adopted, as a count; the report names each.
- Leave out minimum mode's last line about new upstream options: this run reviewed them.
- When a stop was chosen under "Which version", end with
  `Next: deploy, then run /helmup:upgrade again for <next stop or the original target>`, where the
  next stop is the one after the chosen version in the first `GAP_STOPS`.
- The report (Step 10) adds `## Pinned values`, `## Adopted options` and
  `## New options not adopted` from `report-template.md`.
