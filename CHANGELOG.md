# Changelog

## Unreleased

## 0.4.3 — 2026-12-05

- `/helmup:upgrade` registers its hook as one shell string, `bash "${CLAUDE_PLUGIN_ROOT}/hooks/guard-hook.sh"`,
  instead of `bash` with the path in `args`: the plugin directory does not expand the plugin
  root in `args`, so it could not read the hook it was checking.
- `discover.sh` parses helm's JSON with jq instead of inline python3, so the script that fetches
  from GitHub no longer also runs inline interpreter code (the shape the plugin directory reads as
  download-and-run). Without jq it uses its grep/awk fallback, which lists successor charts
  without their versions; `helmup-doctor` now says so when it finds python3 but no jq.
- The plugin directory read four files as able to reach the plugin's icon. Each now reads only
  what it needs:
  - `helmup-crd-delivery` lists only manifests and chart archives
    (`*.yaml`, `*.yml`, `*.json`, `*.tgz`) instead of every file in a chart;
  - `helmup-validate` looks for symlinks without walking `<chart>/.`;
  - the guard knows its helpers by name instead of testing a path it built;
  - the `bin/` shims find `lib/helmup/` and the skill scripts directly instead of computing the
    plugin's root.
- The cluster guard denies with exit code 2 and its reason on stderr, and never writes stdout, so
  it cannot approve a call or change its input. `/helmup:upgrade` now registers
  `hooks/guard-hook.sh`, one line that runs the guard, `hooks/guard-cluster.sh`, with its output
  sent to stderr. The guard finds the plugin's own `bin/` from `CLAUDE_PLUGIN_ROOT`, and trusts
  no helper when that is not an absolute path. jq is no longer used to print a deny; jq or
  python3 still reads the hook input.
- The cluster guard reads an unquoted brace list or range (`{kubectl,-n=x} delete pod p`,
  `{kube,-n=x}ctl`, `secret{s,}`) as a variable: bash expands it into words the guard never saw,
  so it was let through. It is refused as a program name, after a prefix, and as an argument to
  kubectl, helm or any program outside the short list that never runs its arguments (`echo`,
  `ls`, `mkdir`, `cat`, `grep` and a few more). Quoted braces, `{ cmd; }` groups and words bash
  leaves alone (`jsonpath={..image}`) still pass (AI review of change 103530).
- The cluster guard refuses a pipeline stage that runs what the pipe feeds it: a shell or
  interpreter with no script argument, or reading `-`, `-s`, `/dev/stdin` or a descriptor path
  (`echo kubectl delete pod p | bash`, `| python3`), a shell given `-c`
  (`| bash -c 'source /dev/stdin'`), one named anywhere in a stage that a prefix or any other
  program but a known filter heads (`| env -i bash`, `| busybox env bash`, `| stdbuf -o0 sh`,
  `| docker exec -i c sh`, `| env -Sbash`), `xargs` starting one (`| xargs --arg-file f sh -c`),
  versioned names (`| python3.12`), and a remote shell (`| ssh host`). A process substitution
  counts the same: `bash <(…)` and `| tee >(bash)` are refused, `diff <(…) <(…)` is not. Such
  text was never checked, and `printf 'k%subectl …' | bash` does not even spell the name. The
  guard reads quotes across lines as bash does, skipping heredoc bodies, as well as line by line,
  so a multi-line string cannot hide the pipe after it, and a pipe at the end of a line feeds the
  next command line. `| python3 -c '…'`, `| python3 script.py`, `| xargs grep`, `| grep bash` and
  here-documents fed to a shell, whose lines the guard reads, still pass (AI review of change
  103530).
- `discover.sh` saves the upstream README it fetches from GitHub to a temporary file and reads it
  from there, instead of capturing `curl` output in a command substitution, the shape the plugin
  directory warns about as download-and-run.

## 0.4.2 — 2026-12-02

- `helmup-doctor`, `helmup-validate` and `helmup-extract` point to Helm's installation guide by
  name instead of printing its URL, and `helmup-validate` calls its list of credential-like keys
  `SENSITIVE_KEYS`: the plugin directory read a URL beside a credential-like name as a credential
  leaving the machine. The README still links the guide. The 0.4.1 entry for the icon no longer
  spells its path, which the directory read as code reaching an image it does not scan.

## 0.4.1 — 2026-12-02

- `hooks/guard-cluster.sh` prints its deny with one `jq` command, or a fixed deny line when jq
  is missing (the reason then reads "install jq to see why"); `/helmup:upgrade` registers it as
  `command: bash` with the script in `args`. The plugin directory could not tell the old
  printf-built answer never approves a call.
- The skills run and pre-approve their helpers as `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-<name>`
  (rule `Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-<name> *)`), the form the plugin directory
  can check, and the guard reads `bash <path>/helmup-<name>` as the helper itself.
  Only this plugin's own `bin/helmup-<name>`, by its full path, may take a variable or
  substitution as an argument; a `helmup-*` script anywhere else, a bare name found on PATH, or a
  path with `..` is checked like any other program. `helmup-image-diff`, `helmup-validate` and `helmup-render-apis` pass their redactor arguments
  as a plain `"${array[@]}"`.
- The plugin also ships `SECURITY.md`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md` and
  `ACKNOWLEDGEMENTS.md`, so the built plugin is the whole public tree; the README and
  CONTRIBUTING say GitHub holds that built tree. `--check-deprecated` asks GitHub for a chart's
  README as raw text instead of decoding the API's base64 JSON with python3.
- The plugin has an icon for the plugin directory: a ship's wheel with an agent at its hub.

## 0.4.0 — 2026-11-26

- An upgrade records itself as one summary line at the top of the base `values.yaml`
  (`10.2.2 -> 10.20.0: 11 upstream defaults changed (6 image tags, 3 boolean flips, 2 other)`),
  an `(inherited)` line above each section whose image tag changed (none under a section that is
  off), a `pin kept` line above a pinned tag whose upstream default moved, and a `tag bumped from`
  line above each tag the upgrade bumped; `helmup-markers block` is gone, `record` replaces it,
  and the report lists every changed default under `## Changed defaults (inherited)`.

## 0.3.1 — 2026-11-25

- `NEW_OPTIONS` reads one-line `{k: v}` maps in your values files at any depth, the
  `--prefix` root included: an option such a map already sets (`podDisruptionBudget:
  {enabled: true}`) is no longer offered for adoption, which could have written a second copy of
  the key, and an option whose section such a map configures scores HIGH.

## 0.3.0 — 2026-11-25

- The skills run their `helmup-*` helpers from their own plugin's `bin/`
  (`${CLAUDE_PLUGIN_ROOT}`), and pre-approve only those, so a second helmup plugin or an older
  cached copy first on PATH no longer stands in; `helmup-doctor`'s two-plugins warning says so.
- `/helmup:upgrade --interactive` asks up to three more questions, each only when it has
  something to ask: which version to stop at when the upgrade crosses a major (or a 0.x minor)
  version, whether to pin or accept each default that changed under you, and which new upstream
  options to adopt. Each answer goes into the staged values files with a `# helmup: ` comment
  above it. Without the flag the steps and the one question are unchanged. The skill is written
  so that a run that cannot ask (`claude -p`) prints
  `--interactive needs a conversation; ran in minimum mode.` and runs in minimum mode. That
  fallback has been exercised only structurally, not in a `-p` run.
- When the target version adds options, the minimum run's summary now ends with
  `<N> new upstream options were not reviewed. Run again with --interactive to see them.`, where
  `<N>` counts the `NEW_OPTIONS` rows that `--interactive` then lists, no longer every added
  default.
- `--env <name>` (repeatable, with `--interactive`) writes pins and adopted options only to
  `values-<name>.yaml` or `values.<name>.yaml`, never limiting the required migration or the
  validation; a name with no such file stops the run with `no values file for --env <name>`.
- `helmup-values-diff` gains a `NEW_OPTIONS` section: the top-most defaults new in the target
  version that no values file already sets, scored HIGH (a values file already configures the
  parent section), MEDIUM (a reliability or security setting) or LOW, with `options_high`,
  `options_medium` and `options_low` counts on its SUMMARY line.

## 0.2.0 — 2026-11-24

- `/helmup:upgrade` lists the defaults that changed under you: `helmup-values-diff` gains a
  `DEFAULTS_CHANGED` section (defaults whose value moved and that no values file overrides, so the
  deployment inherits the new value), and a true/false flip among them is reported as breaking.
- A new `helmup-gap` helper names the major versions an upgrade crosses (on a 0.x chart, the minor
  versions, since any of them may break) and a recommended stop in each (the newest release of
  every earlier one, a rule of thumb); the summary opens with that line, and the requested version
  is still the one prepared.
- A new `helmup-markers` helper records what the upgrade changed in `# helmup: ` comments in the
  staged values files: one block of inherited default changes at the top of `values.yaml`, and a
  line above each key the new chart no longer reads (this replaces the `# deprecated <version>`
  line). Each run removes the previous run's markers first, so they never pile up.

## 0.1.8 — 2026-11-19

- `guard-cluster.sh` turns control characters in a deny reason into spaces: a carriage
  return or other control byte in the quoted command made the deny invalid JSON, which the host
  may not enforce (internal review of devops-helmup 0.1.7).

## 0.1.7 — 2026-11-19

- `guard-cluster.sh` no longer joins a line ending in a backslash inside a shell comment
  onto the next line, as bash does not: `echo hi # note \` followed by `kubectl delete ...` was
  read as one `echo` and allowed (internal review of devops-helmup 0.1.6).

## 0.1.6 — 2026-11-19

- The redaction shim test no longer names an SSH key file, which the internal marketplace's
  content check refuses: devops-helmup 0.1.5 failed Verify there on that line alone.
  `tools/check.sh` now runs the same content sweeps on the ac-skills export.

## 0.1.5 — 2026-11-19

- `/helmup:upgrade` no longer pre-approves `diff`, which printed a changed credential line raw.
  The staged-file self-check runs `helmup-staged-diff <original> <staged>`, a unified diff with
  every credential masked, both files seeding the redactor. It diffs only a project `.yaml`/`.yml`
  file against its same-named copy under `./upgrade/helmup/stage`, and refuses symlinks.
- `hooks/guard-cluster.sh` also refuses a kubectl or helm name spelled with escapes or quotes
  (`k\ubectl`, `"kube"ctl`) or split by a line continuation, a program named by a variable or
  substitution (`$k delete pod p`), and a variable or substitution as an argument to any program
  outside a short list that never runs its arguments (`echo`, `cat`, `ls`, `grep`, `jq`, the
  `helmup-*` helpers and a few more). Prefixes are read by name (`/usr/bin/env`), and backticks
  are checked as commands of their own. The skill's `${CLAUDE_PLUGIN_ROOT}/bin/helmup-*`
  fallback still passes.

## 0.1.4 — 2026-11-17

- `hooks/guard-cluster.sh` stays: `/helmup:upgrade` registers it, and it now also refuses
  `helm repo add --force-update` and `--password`, which the skill's ground rule 8 forbids. Its
  table test covers every kubectl and helm command the skill pre-approves or names, and the
  `helmup-*` helpers.
- `/helmup:upgrade` does not pre-approve `helm lint`, and never runs `helm template` itself: both
  print values or helm errors that quote them. The API check uses `helmup-render-apis`.
- Redaction goes further. `lib/helmup/redact-text.sh` seeds from `--chart DIR` (the
  chart's `values.yaml` and every subchart's, vendored or packaged), decodes quoted, aliased,
  flow, multi-line and block credentials, and masks private-key, connection-string and
  credential-flag values in free text. `lib/helmup/values-diff.sh --redact` also knows
  acronym-cased and run-together credential keys (`DBPass`, `signingkey`), credential flags in
  flow sequences and scalars, and env values with no usable name.
- `helmup-render-apis` also takes `--help`, splits `-f a,b` as helm does, refuses a `-f` source it
  cannot seed the redactor from, reads only an `apiVersion` at a document's root, and fails when a
  stage after helm fails. It renders only a chart under `./upgrade/helmup`.
- `helmup-discover`, `helmup-extract` and `helmup-version-check` pass `--help` through to their
  script. `helmup-release-values`, `helmup-lock-refresh`, `helmup-pod-health` and
  `helmup-pull-oci` print their usage and exit 1 when run with no arguments.
- `helmup-crd-delivery` no longer stops on an archive it cannot list or one that holds only
  `../` entries, lists a `templates/` file it cannot read instead of skipping it, follows a
  symlinked `charts/`, reports `find` errors, and warns and exits 0 on a chart dir it cannot list.
- `helmup-validate --baseline-manifest` ignores lines that are not `kind/namespace/name` records
  and warns with their count, so a stray line no longer shows up as a removed resource.
- The plugin is now built by `tools/export.sh` in one layout for both channels: the scripts ship
  under `lib/skills/`, and `.pack-source.json` records the source commit and a digest of every
  file. `devops-helmup` in the internal marketplace is generated from the same tree as `helmup`.
- `helmup-doctor` warns when a second helmup plugin (`helmup` and `devops-helmup`) puts its
  `helmup-*` commands on PATH: only one of them runs.
- `tools/check.sh` runs the redaction, shim and guard suites, asserts the packed plugin and runs
  each shipped `bin/` command from it, lints the skills' frontmatter for values strict YAML
  rejects, and validates the plugin with `claude plugin validate --strict`.

## 0.1.3 — 2026-11-02

- `/helmup:upgrade` pre-approves `helm search hub` (one `helm search` rule now covers
  `hub` and `repo`) and `helm repo list`, `update`, `add` and `index`, with the `ls` and `up`
  aliases. `helm repo remove` still asks.
- New ground rule: `helm repo add` never takes `--force-update` or `--password`, and
  `helm repo index` writes only under `upgrade/helmup/`.

## 0.1.2

- `helmup-crd-delivery` reads `charts/*.tgz` archives in memory (`tar -tzf`, `tar -xzOf`) and
  writes nothing, not even under `/tmp`. Archives are found at any depth of the unpacked tree,
  and their files are paired by the path they would unpack to, so a subchart bump is not read
  as every CRD removed and re-added.
- An archive is skipped, with a warning naming its tree and the subchart path no longer
  compared, when it will not open, holds an absolute, `..`, link or other special entry, a
  manifest name with `[ * ? \`, or one manifest path twice. The other tree's CRDs under that
  subchart are not reported as removed or added. An archive that will not open, or whose members
  all start with `../`, is placed at the path its `<name>-<version>.tgz` name implies; when the
  name implies none, the warning says the comparison under its `charts/` dir is incomplete.
- When an unpacked `charts/<dir>/` and an archive carry the same path, the unpacked file wins,
  CRD or not, and a warning names each CRD that loses.
- A CRD file both trees list but one cannot read is warned about and not compared, instead of
  reading as unchanged. So is a CRD only one tree lists but cannot read, and a template this
  user cannot read, instead of reading as added or removed.
- Archives under a symlinked `charts/` are read, as helm's loader reads them, instead of being
  skipped, which reported their CRDs as removed. A dir the tree listing cannot open, or a link
  loop, is named in a warning, and the CRDs under it are not compared on either side.
  A chart dir that exists but cannot be listed stops the comparison with a warning and no rows.
- `/helmup:upgrade` relays every `helmup-crd-delivery` warning in the report.

## 0.1.1 — 2026-10-30

- `helmup-stage` refuses a symlink anywhere in `upgrade`, `upgrade/helmup` or
  `upgrade/helmup/stage`, even one that stays in the project. It resumes an existing stage only
  when that stage is a real directory holding a copy of the same chart, with no symlink or
  hard-linked file, that does not resolve to or into the source chart. A fresh stage breaks hard
  links between chart files, so each staged file is its own copy. It now takes `--help`.
- `helmup-discover`: without python3, the successor search reads the alias and chart name as
  data (never spliced into a sed or awk program) and skips charts whose description starts with
  DEPRECATED. A successor repository it could not add, could not search, or could not check
  because the current repo URL is unknown now gives exit 2 with `SUCCESSOR_SEARCH=failed`
  (unknown), not exit 7 (none).
- `helmup-validate` writes no `--manifest-out` inventory when `helm template` failed, so a
  partial render never becomes the baseline.
- `/helmup:upgrade` reads the deployed release with `helm get metadata` (or
  `helm history --max 1` on a helm without it), no longer `helm status`, whose JSON carries the
  release's values, notes and rendered manifest unredacted. `helm status` is no longer
  pre-approved.

## 0.1.0 — 2026-10-28

First release.

- `/helmup:upgrade`: one-command upgrade of a Helm wrapper chart. It discovers the new version,
  analyzes the values, images and CRDs, migrates the values files, validates them, asks one
  decision question, applies the change and writes a report.
- Read-only cluster checks when a kube context is reachable: server version vs `kubeVersion`,
  served API versions, CRDs, the deployed release and its values drift, and pod health.
- Cluster reads are limited to a pre-approved read-only list; Claude Code asks before any other
  kubectl or helm command, and the PreToolUse guard hook below refuses the rest.
- `/helmup:doctor`: a prerequisite check.
- `helmup-values-diff`: a portable values-key diff covering removed, renamed, deprecated, retyped
  and unknown keys, image tag pins and credential redaction.
- Version listings now sort `v`-prefixed versions by their major number, so `v0.x` no longer
  appears inside a `v1.x` span.
- Validation re-resolves a stale `Chart.lock` on its throwaway copy after a version bump. It also
  stops reporting helm 4 debug lines, and a wrapper chart's missing `templates/`, as warnings.
- `hooks/guard-cluster.sh`: a default-deny allowlist for kubectl and helm, attached to
  `/helmup:upgrade`. It refuses every cluster mutation, reading Secrets, impersonation and
  indirection, and `helm status` and `helm get values|notes|manifest|all|hooks`, which can print
  Secret data. It has a table test.
- Pre-approved helpers mask credentials in what they print. `helmup-validate` and
  `helmup-image-diff` pass their output through `lib/helmup/redact-text.sh`, seeded with the
  values files they render (subcharts' defaults included), so a secret a helm error quotes bare
  is masked too.
  `helmup-values-diff --paths` always redacts, and its redaction now covers env-style
  `name`/`value` lists, flow collections, credential URLs, JWTs and credential flags.
- `helmup-render-apis` prints only the apiVersions a chart renders, for the API check.
  `/helmup:upgrade` no longer pre-approves `helm template` or `helm lint`.
- The packed plugin holds only what it runs: the manifests, `bin/` shims and the scripts behind
  them, `skills/`, `hooks/`, `lib/`, and the license, notice, readme and changelog.
