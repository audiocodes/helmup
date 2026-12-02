---
name: upgrade
description: 'Upgrade a Helm wrapper chart to a newer upstream version in one command — finds the new version, warns when it crosses major versions (or minor versions of a 0.x chart), diffs defaults (including the ones that changed under you), images and CRDs, migrates your values*.yaml (keeping comments), validates with helm lint/template, shows one summary and asks once (with --interactive it also asks which version to stop at, which changed defaults to pin and which new options to adopt), then bumps Chart.yaml and the values files in place. Reads the cluster read-only when one is connected (kubeVersion, served APIs, CRDs, release values drift); never installs, upgrades or deletes anything in a cluster. Use when: upgrade helm chart, bump chart version, update helm dependency, new chart version, migrate helm values, helm chart upgrade, chart is outdated.'
argument-hint: "[chart-dir] [version|latest] [--interactive] [--env <name>]... [--offline] [--context <name>]"
allowed-tools: Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-doctor *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-version-check *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-discover *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-extract *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-image-diff *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-crd-delivery *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-values-diff *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-release-values *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-stage *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-render-apis *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-lock-refresh *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-pull-oci *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-pod-health *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-validate *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-staged-diff *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-gap *) Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-markers *) Bash(helm show:*) Bash(helm search:*) Bash(helm repo list:*) Bash(helm repo ls:*) Bash(helm repo update:*) Bash(helm repo up:*) Bash(helm repo add:*) Bash(helm repo index:*) Bash(helm version:*) Bash(helm list:*) Bash(helm history:*) Bash(helm get metadata:*) Bash(kubectl config current-context:*) Bash(kubectl version:*) Bash(kubectl api-versions:*)
hooks:
  PreToolUse:
    - matcher: "Bash"
      hooks:
        - type: command
          command: "bash"
          args: ["${CLAUDE_PLUGIN_ROOT}/hooks/guard-cluster.sh"]
---

# /helmup:upgrade

Upgrade one Helm **wrapper chart** — a directory whose `Chart.yaml` pulls the upstream chart in
through `dependencies:` and whose `values*.yaml` files configure it — to a newer upstream version.
You do the whole job in this conversation and ask the user **exactly one** decision question
(Step 8) before anything in their chart directory changes. With `--interactive` you may ask up
to three more, each only when it has something to ask: which version to stop at, what to do about
each inherited default change, and which new options to adopt.

Arguments: `$ARGUMENTS`
- first path-like argument → chart directory (default: the current directory)
- a version (`1.16.1`, `v1.16.1`) or `latest` → target (default: `latest`)
- `--offline` → skip every cluster query; `--context <name>` → use that kube context
- `--interactive` → the questions above, from `${CLAUDE_SKILL_DIR}/references/interactive.md`.
  The steps below that say "With `--interactive`: do …" name its sections. Read that file once,
  at the first of them, and never without the flag.
- `--env <name>` (repeatable; only with `--interactive`, ignored without it) → write pins and
  adopted options only to `values-<name>.yaml` / `values.<name>.yaml`. It never limits the
  required migration (Step 6) or validation (Step 7).

Run every helper exactly as written in the steps below, `bash` and then its full path
(`bash ${CLAUDE_PLUGIN_ROOT}/bin/…`), never by bare name: another helmup plugin's copy may be
first on PATH, and only that form is pre-approved. Quote the path only if it holds a space.

## Ground rules — these hold for the whole run

1. **Never change a cluster.** No `kubectl apply/create/delete/edit/patch/scale/rollout/exec/...`,
   no `helm install/upgrade/uninstall/rollback`. A hook enforces this: it refuses every kubectl and
   helm command that is not a read. Pre-approved, so they run without a prompt: the read commands
   in Step 3, offline `helm show/version`, `helm search` (`repo` and `hub`) and
   `helm repo list/update/add/index`; `helm repo remove` is not. If a check would need any other
   kubectl or helm command, do not run it: tell the user what you wanted to check and move on.
   If the hook refuses a command, do not look for a way around it.
2. **Never read Kubernetes Secrets**, and never print a value whose key looks like a credential
   (`password`, `secret`, `token`, `key`, `cert`, `credential`, `auth`): show `<redacted>`.
   The hook refuses Secret reads, `helm status` and `helm get values|notes|manifest|all|hooks`, and
   the `helmup-*` helpers already mask credentials in what they print; keep their `<redacted>`.
3. **Nothing in the chart directory changes before the Step 8 answer.** Until then, write only
   under `upgrade/helmup/` in the current project (scratch space), plus helm's own repo config
   and cache that `helm repo add/update` write.
4. **Never delete** user files, **never `git commit` or `git push`**. The user reviews and commits.
5. **Keep the user's files recognisable**: same key order, same indentation, same comments. Change
   only what the upgrade requires. The full rules are in
   `${CLAUDE_SKILL_DIR}/references/migration-rules.md` — read that file before Step 6.
6. Run each command on its own; don't chain read-only checks with `;` or `&&`.
7. If you cannot ask the user (a non-interactive `-p` run), do Steps 1–7, print the Step 8
   summary with the three options, and stop without applying. Say so. If the user's **next
   message** picks an option ("Apply", "Apply values only", "Cancel"), that is the Step 8
   answer: continue from Step 9 using the staged files, without redoing Steps 1–7.
   With `--interactive`, when AskUserQuestion is not among your tools (a `-p` run, an eval run)
   or a call to it fails, run minimum mode from there: skip every "With `--interactive`" step
   except the `--env` check in Step 2, do not read `interactive.md`, and make the first line of
   the Step 8 summary `--interactive needs a conversation; ran in minimum mode.`
8. **`helm repo add` never takes `--force-update`** (it repoints an existing alias: pick a new
   alias instead) **or `--password`** (it lands in the transcript). `helm repo index` writes only
   under `upgrade/helmup/`.

## Step 1 — Preflight

Run `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-doctor --quiet`. If it exits non-zero, show its output and
stop.

## Step 2 — Discover the chart

1. Resolve the chart dir to an absolute path. Read its `Chart.yaml`.
   - No `Chart.yaml` → stop: "this is not a Helm chart directory".
   - No `dependencies:` but a `templates/` directory → this is a **vendored (fat) chart**, which
     helmup v1 does not upgrade. Stop and say so plainly; suggest re-creating it as a wrapper.
   - With `--interactive`: each `--env <name>` must name a `values-<name>.yaml` or
     `values.<name>.yaml` in the chart dir (not a subdirectory). If one does not, stop here,
     before any other step or question. Reply with the line `no values file for --env <name>`,
     the two file names you looked for (`values-<name>.yaml` or `values.<name>.yaml`), and that
     no upgrade was prepared; then end your turn without asking anything and without offering a
     next step.
2. Run `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-version-check --dir <chart-dir> --format json`. Exit
   codes: 0 up to date, 10 minor/patch available, 20 major available, 30 deprecated/withdrawn upstream, 1 error or
   an upstream that did not answer (`"status": "unreachable"` in the JSON).
   - Exit 1 with a dependency `unreachable` → say its repository could not be queried (network,
     credentials or a wrong `repository:` URL), and stop. Never report it as up to date.
   - Several dependencies → this is the one place you may ask an extra question: which one to
     upgrade (one AskUserQuestion, list each with current → latest).
   - Exit 0 and the user asked for `latest` → say it is already up to date and stop.
   - Exit 30 → tell the user the chart is deprecated upstream and ask whether to continue.
   - A `repository:` that is not `https://…` or `oci://…` (a git-hosted chart) → helmup v1
     supports Helm and OCI repositories only; stop and say so.
3. Note: dependency **name**, **alias** (if set — the values key is the alias, else the name),
   **repository**, **current version**. Keep the version's `v` prefix style for the bump.
4. List the wrapper's values files: `values.yaml` and every `values-*.yaml` / `values.*.yaml`
   in the chart dir (not subdirectories).

## Step 3 — Cluster context (read-only, optional)

Skip this step entirely if `--offline` was given or `command -v kubectl` finds nothing.

1. `kubectl config current-context` (or the `--context` given). No context → offline mode.
2. `kubectl version -o json --request-timeout=5s`. When the user gave a context, add
   `--context <ctx>` to every kubectl call and `--kube-context <ctx>` to every helm call that
   reads the cluster (`helm list`, `helm get metadata`, `helm history`, `helmup-release-values`), so all of them read the
   same cluster. Failure or timeout → offline mode; say "cluster not reachable".
3. When connected, print one line before any other query: `Cluster: <context> (read-only)`.
4. Collect, each as its own command:
   - **Server version** (`serverVersion.gitVersion`).
   - **Served API versions**: `kubectl api-versions`.
   - **Release**: `helm list -A -o json [--kube-context <ctx>]`; find the release whose `chart` starts with the wrapper's
     `name` from Chart.yaml. None found is normal for Argo CD / Flux style deployments (they
     render without a Helm release) — note it and skip the release checks.
   - With a release: `helm get metadata <release> -n <ns> -o json [--kube-context <ctx>]` (deployed
     revision, chart version and appVersion; on a helm without `get metadata`, use
     `helm history <release> -n <ns> --max 1 -o json` instead) and the deployed values, flattened
     and redacted in one step, never saved to disk:
     `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-release-values <release> -n <ns> [--kube-context <ctx>]`.
     Never run `helm status` or `helm get values|notes|manifest|all|hooks` yourself: their raw
     output carries the release's values, notes or rendered manifest, unredacted, and any of those
     can hold Secret data.
   - **Pods**: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-pod-health <release> <ns> [<ctx>]` (name, ready,
     status, restarts, node; never run `kubectl get pods` yourself, its `-o yaml` holds pod specs).
   Everything collected here only feeds Steps 5 and 8.

## Step 4 — Target version and extraction

1. Target = the argument, else `latest.chartVersion` from Step 2.
   **Gap check**: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-gap --current <current> --target <target> --helm-repo <repository> --chart-name <name>`,
   with the dependency's versions as its `Chart.yaml` writes them (an `oci://` repository is
   passed the same way and answers that its stops were not checked). Keep its `GAP_LINE` and
   `GAP_STOPS`. Exit 1 (a version range such as `~1.16.0`, or a prerelease) means the gap was not
   checked: keep `Gap: not checked (<its error message>)` as the line and carry on. The gap
   check never stops a run and never changes the target. A recommended stop is a rule of thumb:
   if an upstream migration guide you read names a different path, say so and cite it. On a 0.x chart
   each minor version counts as a step, since any of them may break.
2. **Helm repository** (`https://…`):
   - Show the path: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-discover --list-span <current> --helm-repo <repository> --chart-name <name>`.
     Keep its `LISTED_COUNT` and note major-version crossings; don't re-print every row later.
   - With `--interactive`: do `## Which version` of `${CLAUDE_SKILL_DIR}/references/interactive.md` here, before extracting.
   - `mkdir -p upgrade/helmup`, then extract both versions:
     `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-extract --chart-name <name> --chart-version <current> --helm-repo <repository> --output-dir upgrade/helmup`
     `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-extract --chart-name <name> --chart-version <target> --helm-repo <repository> --output-dir upgrade/helmup`
     An earlier, complete extraction of the same chart and version is reused (exit 0). Exit 4 means
     the directory exists but is not that chart, or is incomplete: tell the user, and stop.
     Each version's chart directory is `upgrade/helmup/<name>-<version>`.
3. **OCI registry** (`oci://…`): there is no index to list, so skip the span listing (say so).
   Pull each version into its own directory:
   `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-pull-oci <repository> <name> <version>` (it pulls into
   `upgrade/helmup/<name>-<version>` and prints the chart path; exit 4 means it is already there)
   Each version's chart directory is `upgrade/helmup/<name>-<version>/<name>` (helm untars
   into a folder named after the chart).
4. Below, `<old>` and `<new>` are the chart directories of the current and the target version,
   as given above for the chart's repository type.

## Step 5 — Analyze

Run each and keep the results:

1. **Values**: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-values-diff --old <old>/values.yaml --new <new>/values.yaml --prefix <alias-or-name> --user <each wrapper values file>`
   (one `--user` per file). Read every section. `USER_KEYS_REMOVED` and `USER_KEYS_RETYPED` are
   breaking until handled; `USER_KEYS_DEPRECATED` should be migrated; `USER_KEYS_NOT_IN_DEFAULTS`
   need a look in the new chart's `values.yaml` comments, `values.schema.json` or README.
   `DEFAULTS_CHANGED` lists defaults whose value moved and that your files do not override, so
   the deployment inherits the new value: a `[boolean flip]` row is **breaking** (it turns
   something on or off); the other rows are listed for the user to judge. Only the chart's
   top-level `values.yaml` is compared: say that defaults inside its own subcharts (`charts/`)
   were not compared. `NEW_OPTIONS` lists the new upstream options, scored HIGH, MEDIUM or LOW
   against your files; in minimum mode only its count is used, in Step 8's last line.
2. **Images**: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-image-diff --old-chart <old> --new-chart <new>`
3. **CRDs**: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-crd-delivery <new> <old>`
   (CRDs in `crds/` are installed once and never upgraded by Helm — call that out if it applies).
   It also reads `charts/*.tgz` archives, without unpacking them. Relay every warning it prints:
   a skipped archive, or a file one tree cannot read, means those CRDs were **not compared**,
   which is not the same as unchanged.
4. **Kubernetes version**: the target chart's `kubeVersion` in its `Chart.yaml`, against the
   server version from Step 3 when you have it.
5. **Upstream notes**: grep the target chart's `README.md` and `values.yaml` comments for
   `deprecat`, `breaking`, `removed`, `renamed` near the keys the user sets. If the chart's
   `Chart.yaml` has a GitHub `home`/`sources` link and web access is available, you may skim the
   release notes for major/minor versions in the span. This is optional; never block on it.
   **Never state an upstream behaviour change from memory.** Every such claim cites what you
   read (a file in the extracted chart, or a URL you fetched). If you did not check the release
   notes, say exactly that and recommend reading them for the versions in the span.
   A breaking item from release notes or the README counts for this upgrade only when the version
   that introduced it, `v`, satisfies `current < v <= target`: say `introduced in <v>` for each,
   and `introduced in: unverified` for one whose version you could not confirm.
   With `--interactive`: do `## Release notes` of `${CLAUDE_SKILL_DIR}/references/interactive.md` here.

Classify every finding as **breaking** (will fail or change behaviour unless handled),
**additive** (new option, safe to ignore) or **cosmetic**.

With `--interactive`: do `## Behaviour changes`, then `## New options`, of
`${CLAUDE_SKILL_DIR}/references/interactive.md` here.

## Step 6 — Migrate values (drafts only)

Read `${CLAUDE_SKILL_DIR}/references/migration-rules.md` now and follow it.

1. Stage the chart: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-stage <chart-dir>`. It copies the chart to
   `upgrade/helmup/stage/<dir-name>` (leaving out the scratch area and `.git`, which matters when
   the chart dir is `.`) and prints that path. All edits in this step and Step 7 happen on that
   copy. Exit 4 means a real copy of this chart is already staged: resume from it, or ask before
   removing it. Exit 5 (the chart or the existing stage holds a symlink, or the stage a hard
   link) or 1 (an error, a symlink anywhere in `upgrade/helmup/stage`, or an existing stage that
   is a symlink, not a directory, another chart, or resolves to or into the source chart): say
   so, and stop.
2. In the staged `Chart.yaml`, change only that dependency's `version:` to the target.
3. Edit each staged values file per the rules: carry renamed/deprecated keys to their new names,
   bump pinned image tags that equal the old app version, leave everything else exactly as it was.
4. **helmup markers**, on the staged copy only (rules: "helmup markers" in the migration rules):
   - `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-markers strip <each staged values file>` removes the
     markers of earlier runs.
   - With `--interactive`: do `## Writing the answers` of `${CLAUDE_SKILL_DIR}/references/interactive.md`
     here, in place of the next five bullets: it runs `record`, the ignored-key and the bumped-tag
     markers itself, in the order its pin and adopted markers need. Never run `record` again after it.
   - `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-markers record upgrade/helmup/stage/<dir-name>/values.yaml --from <current> --to <target> --prefix <alias-or-name> --old <old>/values.yaml --new <new>/values.yaml --user <each staged values file>`
     writes one line at the top of the base file counting the changed defaults the chart now
     inherits, a `(inherited)` line above the nearest key for each image tag that changed (none
     under a section that is off), and a `pin kept` line above each tag the file pins whose
     upstream default moved. Pass the `--user` files exactly as you wrote them for the other
     commands. It prints `RECORDED <n> <file> images=<i> flips=<f> other=<o> placed=<p> pins=<k>`:
     that `n` is the changed-defaults count the summary reports (Step 5 ran on the files before
     migration, so its count can differ).
   - Then the same command with `--pins-only` added, on each other staged values file in place of
     the `values.yaml` path, keeping the same `--user` list: it writes only that file's `pin kept`
     lines. When the wrapper has no `values.yaml`, run plain `record` once per values file instead,
     with that file as the only `--user`.
   - For the report: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-values-diff --old <old>/values.yaml --new <new>/values.yaml --prefix <alias-or-name> --user <each staged values file>`
     on the staged files; its `DEFAULTS_CHANGED` rows are the report's `## Changed defaults (inherited)`.
   - Above each `USER_KEYS_REMOVED` key the migration left in place (R3), at the key's
     indentation: `# helmup: <current> -> <target>: the chart no longer reads this key`.
   - Above each `tag:` line you bumped in 6.3, at its indentation, with the Edit tool:
     `# helmup: tag bumped from <old>`. When the helper wrote a `pin kept` line above the same
     `tag:`, yours goes directly above the key, below the helper's.
   - Exit 2 means the helper refused a path: say which, and stop.
5. Record every change you make — key, old → new, which file, and why. You will show this list.
6. **Self-check**, before Step 7 (rules: "Self-check" in the migration rules):
   - `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-markers list <each staged values file>` prints one line per
     marker. For each file, their count must equal 1 if its `RECORDED` `n` is above 0 (else 0),
     plus its `placed` and `pins`, plus the ignored-key and bumped-tag markers (with
     `--interactive`, plus the pin and adopted markers).
   - `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-staged-diff <original> <staged>`, for each staged file,
     prints a unified diff with credentials masked. It must show only the lines you listed as
     changes, the helmup markers among them; anything else is a mistake, so undo it.

## Step 7 — Validate the staged copy

Use the same release name for old and new so the comparison is fair: the Helm release from
Step 3 if found, else the wrapper chart's `name`.

1. Baseline, per values file, on the **current** chart dir (read-only — validate builds on a copy):
   `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-validate --chart-dir <chart-dir> --values-file <chart-dir>/<file> --env <env> --release-name <release> --deps-build --manifest-out upgrade/helmup/<env>-old.manifest`
   where `<env>` is the file's suffix (`values-prod.yaml` → `prod`, `values.yaml` → `default`).
2. New, per values file, on the staged copy:
   `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-validate --chart-dir upgrade/helmup/stage/<dir-name> --values-file upgrade/helmup/stage/<dir-name>/<file> --env <env> --release-name <release> --deps-build --baseline-manifest upgrade/helmup/<env>-old.manifest`
   Exit 0 = pass (read its warnings), 3 lint failed, 4 template failed, 6 dependency build failed.
   On a failure, fix the staged values if the cause is a values change you can make under the
   migration rules, then re-run. If you cannot fix it, it goes into the summary as a blocker.
3. With a cluster: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-render-apis <release> upgrade/helmup/stage/<dir-name> -f <values file>`
   prints each rendered apiVersion, and only that. Compare them against
   `kubectl api-versions`: any group/version the cluster does not serve is **breaking** (a
   removed API, or a missing operator/CRD). Never run `helm template` or `helm lint` yourself:
   `helm template` prints every rendered Secret, and helm's errors can quote the values they came from.
4. Refresh the staged lock: `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-lock-refresh --expect <dependency name> upgrade/helmup/stage/<dir-name>`
   (runs `helm dependency update` on the staged copy only, and lists every lock change). Exit 3
   means another dependency moved too (a version range re-resolved): that is a **blocker** in
   the summary, listed with its old -> new version, and the staged lock is not applied.

## Step 8 — One decision

Show one compact summary, then ask once (AskUserQuestion). Lead with the verdict.

- **Gap**: the `GAP_LINE` from Step 4, as printed
- **Upgrade**: `<dependency> <current> → <target>` (`N` versions in between, major jump or not)
- **Cluster**: `<context> (read-only)` with the k8s version check, or `offline`
- **Breaking items** — each with what you did about it, or why it still needs the user: the
  `USER_KEYS_*` findings, every `[boolean flip]` default, and release-note items with their
  `introduced in <v>`
- **Recorded in the chart** — the summary line (`n` changed defaults and its parts, from Step 6's
  `RECORDED`), the `placed` inherited image lines, each file's `pins`, the bumped tags and each
  ignored-key marker; earlier helmup markers are removed
- **Changes you will make** — the Chart.yaml line and the per-file values changes from Step 6
- **Validation** — per values file: pass/fail and warnings; the rendered-resource delta
  (added/removed kinds) from the baseline comparison
- **Worth a manual look** — `USER_KEYS_NOT_IN_DEFAULTS`, new CRDs, image changes, and each stale
  pin: its `pin kept` line as Step 6.6's `list` printed it
- **Release values drift** (if a release was found): keys whose cluster value differs from the
  repo — redacted. Drift means someone changed the cluster outside git.
- If the chart dir is a git repo and any file you will touch has uncommitted changes, say so.
- With `--interactive`: add `## Summary additions` of `${CLAUDE_SKILL_DIR}/references/interactive.md` here.
- Last line, in minimum mode (no `--interactive`, or ground rule 7's fallback), when
  `NEW_OPTIONS` is not empty:
  `<N> new upstream options were not reviewed. Run again with --interactive to see them.`,
  where `<N>` is `options_high` + `options_medium` + `options_low` from the SUMMARY line of
  `helmup-values-diff` (Step 5.1).

Options:
1. **Apply** — write Chart.yaml, Chart.lock and the values files into the chart directory
2. **Apply values only** — write the values files; leave Chart.yaml and Chart.lock alone
3. **Cancel** — change nothing (the drafts stay in `upgrade/helmup/stage/` for reference)

A validation failure you could not fix is never applied silently: if one remains, make
**Cancel** the first option and say why.

## Step 9 — Apply

Only after the user picked Apply or Apply values only.

1. **Backup**: `git -C <chart-dir> rev-parse --is-inside-work-tree`. In git → git is the backup.
   Not in git → `cp -R <chart-dir> <chart-dir>.bak-<current>` first (never overwrite an existing
   backup; add a timestamp suffix instead).
2. Copy each staged values file over its original (`cp`), or apply the same edits with the Edit
   tool — the result must be byte-identical to the staged file.
3. Apply only: change the dependency `version:` in `<chart-dir>/Chart.yaml` with the Edit tool,
   copy `upgrade/helmup/stage/<dir-name>/Chart.lock` over the original if one exists, and if the
   original dir already kept `charts/*.tgz`, replace the old dependency archive with the staged
   one. Do not create a `charts/` directory that was not there before.

## Step 10 — Recheck and report

1. Re-run `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-validate` (Step 7 command, now on the real chart dir) for each values file.
2. Write the report to `upgrade/helmup/reports/<name>-<current>-to-<target>-<YYYY-MM-DD>.md`
   using `${CLAUDE_SKILL_DIR}/references/report-template.md`.
3. Finish with three lines: what changed, where the report is, and the next step —
   `git diff`, commit, open a PR, and let your GitOps flow deploy it. Suggest adding
   `upgrade/helmup/` to `.gitignore` if it is not ignored (do not edit `.gitignore` yourself).
