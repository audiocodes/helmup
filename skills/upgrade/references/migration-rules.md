# Values migration rules

Apply these to each **staged** wrapper values file (`upgrade/helmup/stage/<dir>/values*.yaml`).
The goal is the smallest edit that makes the file correct for the target chart version, so the
user's `git diff` shows only what the upgrade needed.

In the rules below, "the subchart block" is the part of the file under the dependency's values key
(its `alias`, else its `name`, e.g. `cert-manager:`). Keys outside that block belong to the wrapper
or to other dependencies: leave them alone.

## What to change

**R1 — Image tag pins.** A pinned `*.image.tag` (or `*.tag` under an `image:` map) whose value
equals the **old** chart's `appVersion` (compare with and without a leading `v`) moves to the
**new** chart's `appVersion`, keeping the user's `v`-prefix style. A pin to any other value is a
deliberate choice: leave it, and list it under "worth a manual look".

**R2 — Renamed keys.** When `USER_KEYS_REMOVED` or `USER_KEYS_DEPRECATED` reports a key and the
target chart's `values.yaml` comments, `values.schema.json` or README name its replacement, move
the user's value to the new key and preserve the meaning. Example (cert-manager ≥ 1.15):
`installCRDs: true` → `crds:` / `  enabled: true`. If the old key implied more than one new
key, write only the ones whose implied value **differs from the new chart's default** (here
`crds.keep` defaults to `true`, so it is not written). Put the new key where the old one was,
carrying the old key's comment if it still applies.

**R3 — Removed keys with no replacement.** Do not silently drop them. If the key has a custom
value and the upstream notes say it was removed, keep it: Step 6 puts the helmup marker
`# helmup: <current> -> <target>: the chart no longer reads this key` above it (see "helmup
markers"). List it as breaking in the summary so the user decides. Never delete the user's line
yourself.

**R4 — Retyped keys.** When a key changed shape (scalar → map, list → map), convert the user's
value only when the new form is documented and the conversion is unambiguous. Otherwise leave it,
and report it as a blocker: validation will usually fail on it.

**R5 — New defaults.** Do not add new upstream keys to the user's file. The chart supplies its
own defaults; copying them in only creates noise and future drift. Mention notable new options
(security, resources, HA) as "available" in the summary — the user can opt in later.
Exception: with `--interactive`, a default the user chose to pin and a new option the user chose
to adopt are written, under "Pins and adopted options" below.

**R6 — Required new values.** If the target chart fails to render without a value it did not
need before (a new required key), add the minimal key the error names, with a short comment
from the upstream `values.yaml`, and list it as a change.

## How to edit — comment and structure rules

- **Preserve** every existing comment, blank line, key order and indentation style.
- Change **only** the key being acted on. Do not reformat, re-quote, re-indent or sort anything.
- A new comment is allowed only as a helmup marker (below), or to explain a breaking change in
  at most 60 characters, in plain words. Never copy upstream generator tags (`# @schema`, `# @default`,
  `# +docs:...`, `@section`, `@raw`) into the user's file.
- Never add a comment to a value that equals the target chart's default.
- If an existing comment talks about the old version in a way that is now wrong (for example
  "pinned for v1.14"), do not edit it silently: list it under "worth a manual look".
- Use the Edit tool for each change so the change is exact; never rewrite the whole file.

## helmup markers

Everything an upgrade records in the user's files is a **marker**: a comment line whose text,
after its indentation, starts with `# helmup: `. Every run removes all markers first (the markers
helper, SKILL.md Step 6), so a file only ever carries the last upgrade's; git history keeps the
earlier ones. Never write `# helmup: ` in any other comment.

- **Summary line** — written only by the markers helper's `record` (Step 6), never by hand: one
  line at the top of the base `values.yaml` (below a leading `---`) that counts every changed
  default the chart inherits. A zero count is left out; no changed default means no line.

  ```yaml
  # helmup: v1.14.5 -> v1.21.3: 11 upstream defaults changed (6 image tags, 3 boolean flips, 2 other)
  ```

- **Inherited image tag** — written only by `record`. For each changed default whose last path
  segment is `tag`, one line directly above the deepest key of its path that the file has as its
  own line (the `tag:` line, else `image:`, else the section), at that key's indentation, and
  never above the subchart root itself: `# helmup: <path> <old> -> <new> (inherited)`, the path
  relative to the subchart key, or `(inherited, set in: <file>)` when only some values files set
  it. At most 30 per file; the summary line counts them all.
- **Stale pin** — written only by `record` (`record --pins-only` in a values file other than the
  base): one line directly above a `tag:` the file pins to a non-empty value whose upstream
  default moved and differs from the pin, at its indentation:
  `# helmup: upstream default tag <old> -> <new>, pin kept`. It is not in the summary count.
- **Bumped tag** — written by hand, after `record`: one line directly above each `tag:` line R1
  bumped, at its indentation: `# helmup: tag bumped from <old>`. When a `pin kept` line sits above
  the same `tag:`, this one goes directly above the key, below it.
- **Off** — no inherited or pin line goes under a section that is off: a key named `enabled` on
  the row's path, from the subchart root down, that a values file sets to `false` while none sets
  it to `true`, or that no values file sets and the new chart default has `false`. Such a row still
  counts in the summary line. Boolean flips and the other changed defaults get no line in the
  file; the report lists every one.

- **Ignored key** — one line directly above a key the new chart no longer reads (R3), at the
  key's indentation: `# helmup: <current> -> <target>: the chart no longer reads this key`.
- **Pinned default** (`--interactive`) — one line directly above a key the user pinned to its old
  default, at the key's indentation:
  `# helmup: <current> -> <target>: upstream default changed <old> -> <new>, pinned`.
- **Adopted option** (`--interactive`) — one line directly above a new option the user adopted,
  at the key's indentation: `# helmup: <current> -> <target>: new option, adopted`.

Self-check: listing the markers of each staged values file prints one line per marker; their
count must equal the summary line (when `record` counted a change), plus the `placed` and `pins`
it printed, plus the ignored-key, bumped-tag, pin and adopted markers you wrote (the command is
in SKILL.md Step 6).

## Pins and adopted options

Only with `--interactive`, and only for the answers the user gave (`interactive.md`).

- **Where.** A pin goes into the base `values.yaml`; with no base, into every values file. An
  adopted option goes into every environment file that already sets a key under the option's
  parent section (the files its `NEW_OPTIONS` row names in `(parent set in: …)`, other than
  `values.yaml`); else into the base `values.yaml`; else into every values file. `--env <name>`
  limits both to the files it names, never the required migration or validation. In every case,
  `--env` and no base file included, a target file that already sets the path is skipped, for
  pins and adoptions alike: it keeps its value. When every target file sets it, nothing is written.
- **Parent keys.** When the key's parent maps are not in the file yet, create them in the file's
  own indentation, at the position the upstream `values.yaml` orders them among their siblings.
  Never reorder or re-indent what is already there.
- **Order.** Write the keys before the markers helper's `record` (SKILL.md Step 6), and their
  markers after it: `record` removes every `# helmup: ` line in its file. A pinned key then leaves
  the summary count by itself.
- **Self-check.** The marker count above equals the summary line, `placed` and `pins`, plus the
  ignored-key, bumped-tag, pin and adopted markers.

Worked example (illustrative values). The base file has no `controller:` map, the changed
defaults are `controller.replicas: 1 -> 2` and `server.ingress.enabled: false -> true`, and the
user pins `controller.replicas`. Before:

```yaml
argo-cd:
  server:
    replicas: 2
```

After (`controller` comes before `server` in the upstream `values.yaml`):

```yaml
# helmup: 5.4.2 -> 6.11.2: 1 upstream default changed (1 boolean flip)
argo-cd:
  controller:
    # helmup: 5.4.2 -> 6.11.2: upstream default changed 1 -> 2, pinned
    replicas: 1
  server:
    replicas: 2
```

The marker sits directly above `replicas`, not above the `controller:` map just created, and the
summary line no longer counts `controller.replicas`, because the file now sets it.

## Self-check before validating

For each staged file, the staged diff (a unified diff with credentials masked) must show only the
lines you listed as changes, the helmup markers among them (the command is in SKILL.md Step 6).
Anything else in that diff is a mistake — undo it.
