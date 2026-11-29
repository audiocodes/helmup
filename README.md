# helmup

**Upgrade a Helm chart with one command, from Claude Code.**

```
/helmup:upgrade ./charts/cert-manager latest
```

helmup finds the newer upstream version, works out what changed, migrates your `values*.yaml`
(keeping your comments and layout), validates the result with `helm lint` and `helm template`,
shows you one summary and asks **once**. Then it bumps `Chart.yaml`, `Chart.lock` and your values
files in place, ready for `git diff` and a pull request.

It never deploys anything. If a cluster is connected, helmup **reads** from it to catch problems
early; it never changes it.

## Install

<!-- install:start -->
From a shell:

```
claude plugin marketplace add https://github.com/audiocodes/helmup.git
claude plugin install helmup@helmup
```

Check your machine: `/helmup:doctor`.
<!-- install:end -->

**Requirements:** [Helm](https://helm.sh/docs/intro/install/) 3.8 or newer (Helm 4 works), git,
and jq or python3. `kubectl` is optional.

## Use

```
/helmup:upgrade [chart-dir] [version|latest] [--interactive] [--env <name>]... [--offline] [--context <name>]
```

| You type | What happens |
| --- | --- |
| `/helmup:upgrade` | upgrades the chart in the current directory to the latest version |
| `/helmup:upgrade charts/redis 20.1.0` | upgrades `charts/redis` to exactly 20.1.0 |
| `/helmup:upgrade . latest --offline` | same, without any cluster checks |
| `/helmup:upgrade . latest --context staging` | uses the `staging` kube context for read-only checks |
| `/helmup:upgrade . latest --interactive` | also asks which version to stop at, what to do about each default that changed under you, and which new options to adopt |
| `/helmup:upgrade . latest --interactive --env prod` | the same, but writes pinned and adopted values only to `values-prod.yaml` |

Try it on the example in the helmup repository, a wrapper pinned to an old cert-manager. The
plugin does not ship it, so run this from a clone of the repository:

```
cp -R examples/cert-manager-wrapper /tmp/try-helmup && cd /tmp/try-helmup
git init -q && git add -A && git commit -qm base
claude
> /helmup:upgrade . latest
```

## What it does

1. **Preflight**: checks helm, git and jq/python3.
2. **Discover**: reads your `Chart.yaml` dependency and finds the newest upstream version
   (Helm repository or OCI registry).
3. **Read the cluster** (optional, read-only): server version, served API versions, CRDs, the
   deployed release and its values, and pod health.
4. **List the path**: every release between yours and the target. When the upgrade crosses a
   major version (or, on a 0.x chart, a minor version) it says so first and names a recommended
   stop (the newest release of each earlier one: a rule of thumb), while still preparing the
   version you asked for.
5. **Analyze**: the default values diff (removed, renamed, deprecated and retyped keys you set,
   and defaults that changed under you, with true/false flips listed as breaking), container
   image changes, CRD delivery changes, and the `kubeVersion` constraint.
6. **Migrate**: drafts the new values files in a scratch folder (`upgrade/helmup/`), with the
   smallest edits that make them correct, and records what the upgrade changed in `# helmup: `
   comments: the inherited default changes at the top of `values.yaml`, and a note above each key
   the new chart no longer reads. Each run replaces the previous run's comments.
7. **Validate**: `helm dependency build`, `helm lint` and `helm template` for every values file,
   plus a rendered-resource comparison against your current version.
8. **One decision**: one summary, then **Apply**, **Apply values only**, or **Cancel**.
9. **Apply**: edits your chart directory in place. git is your backup; outside git, helmup first
   copies the directory to `<dir>.bak-<oldversion>`.
10. **Report**: re-validates and writes a markdown report to `upgrade/helmup/reports/`.

helmup never commits, never pushes and never deletes your files.

### Two modes

**Minimum** (the default) is the run above, with its one question.

**Interactive** (`--interactive`) is the same run with up to three more questions, each asked only
when it has something to ask: which version to stop at when the upgrade crosses a major (or a
0.x minor) version, asked before any chart is downloaded; for each default that changed under
you, pin the old value, accept the new one or decide later; and which new upstream options to
adopt, scored HIGH (your files already configure that section), MEDIUM (a reliability or
security setting) or LOW. The answers go into the staged values files, each with a `# helmup: `
comment above it: pins into `values.yaml` (into each file when there is none), adopted options
into the environment files that configure their section; a file that already sets the key keeps
its value. `--env <name>` limits both to that file. Interactive mode needs a conversation: a
`claude -p` run says so and runs in minimum mode.

## Cluster access

helmup's read-only guard is a hook attached to `/helmup:upgrade`. Once you run the command it
stays active for the rest of that Claude Code session, and it checks every `kubectl` and `helm`
call, including each part of a chained command.

| Allowed (read) | Always refused |
| --- | --- |
| `kubectl get`, `describe`, `explain`, `api-resources`, `api-versions`, `version`, `cluster-info`, `auth can-i`, `auth whoami`, `top` | `kubectl apply`, `create`, `delete`, `edit`, `patch`, `replace`, `scale`, `rollout`, `label`, `annotate`, `drain`, `cordon`, `taint` |
| `kubectl config current-context`, `get-contexts`, `view` (without `--raw`) | `kubectl exec`, `cp`, `port-forward`, `proxy`, `attach`, `run`, `debug`, `config use-context`, plugins |
| `helm list`, `history`, `get metadata` | `helm install`, `upgrade`, `uninstall`, `delete`, `rollback`, `test`, `plugin`, `push`, `registry` |
| Offline helm: `pull`, `show`, `search`, `repo`, `template`, `lint`, `dependency` | Any Secret (`get secret`, `secrets/x`, `all,secrets`, …), `--raw`, impersonation (`--as`), `--token`, `-f`/`-k`, `--watch`, `helm status`, `helm get values` / `notes` / `manifest` / `all` / `hooks` |

Commands that hide what they run (`bash -c "…"`, `xargs`, `eval`, `$(…)`) are refused when they
contain kubectl or helm. A live release's notes and manifest are never read, and its values only
through `helmup-release-values`, which prints them redacted: raw, they can carry Secret data.
`helm repo add` is refused with `--force-update` (it repoints an existing alias) or `--password`
(it lands in the transcript).

The `helmup-*` helpers run without a permission prompt, so they mask credentials in what they
print: a value under a credential-like key (env-style `name`/`value` pairs included), a URL's
`user:password@`, a JWT, and every secret in the values files they render with, even where a helm
error quotes it bare. The API check runs `helmup-render-apis`, which prints only apiVersions.
`helm template` and `helm lint` are not pre-approved: Claude Code asks before either runs directly.
The skills run the helpers by full path from their own plugin's `bin/`, and only that path is
pre-approved, so a second helmup plugin on PATH cannot stand in.

`/helmup:upgrade` also pre-approves only the reads it needs, so Claude Code does not prompt for
these:

| Pre-approved (read) | Used for |
| --- | --- |
| `kubectl config current-context`, `kubectl version`, `kubectl api-versions` | server version against `kubeVersion`, served APIs |
| `helmup-pod-health` (one release's pods: name, ready, status, restarts, node) | pod health of the deployed release |
| `helm list`, `history`, `get metadata` | the deployed release |
| `helmup-release-values` (runs `helm get values`, prints it redacted) | values drift of the deployed release |
| Offline helm: `show`, `search repo`, `repo list`, `version` | everything that needs no cluster |
| Network helm: `search hub` (Artifact Hub), `repo update` (refreshes the local index cache) | finding a chart and its versions |
| `helmup-pull-oci` (an `oci://` chart, into `./upgrade/helmup` only) | OCI chart versions |
| `helmup-render-apis` (runs `helm template`, prints only the apiVersions) | API versions against the cluster |
| `helmup-lock-refresh` (runs `helm dependency update` on the staged copy only) | the staged `Chart.lock` after the bump |
| `helmup-staged-diff` (a values file against its staged copy, redacted) | the self-check of each migrated values file |
| `helmup-gap` (reads the chart index, prints the versions crossed and the stops) | the version-gap warning |
| `helmup-markers` (rewrites `# helmup: ` comments in staged values files only) | recording what the upgrade changed |

Two local helm writes are pre-approved as well: `helm repo add` (adds an alias to your helm
config) and `helm repo index` (writes an `index.yaml`). The skill is told to index only under
`./upgrade/helmup`; the permission rule itself cannot block other paths. `helm repo remove` still
asks. `helmup-extract` refuses `--force`, because that flag deletes its destination.

Claude Code asks you before **any other** kubectl, helm or git command. If you run Claude Code with
permission prompts turned off, the hook above is what remains: use `--offline`, or a kube context
that can only read. Values read from a live release are shown with credential-like keys redacted,
including `name`/`value` pairs in env-style lists.

**Known limit:** a script file that calls kubectl internally is not inspected; the guard sees
only the command line.

## Scope

**Supported:** wrapper charts, meaning a `Chart.yaml` that pulls the upstream chart in through
`dependencies:`, configured by `values.yaml` and `values-<env>.yaml` files next to it. Helm
repositories and OCI registries.

**Not yet:** vendored ("fat") charts that copy the upstream templates into your repo, git-hosted
charts, Terraform / OpenTofu `helm_release`, and multi-environment promotion. helmup detects
these and says so instead of guessing.

<!-- repo-only:start -->
## Development

```
bash tools/check.sh             # syntax, portability, smoke-check and its rule fixtures, guard
                                # table test, values-diff fixtures, contract tests, plugin pack
                                # contents, leak scan, claude plugin validate
bash tools/check.sh --offline   # skip the one test that renders real charts from the network
```

Behaviour evals (the internal repository only; run them with no cluster reachable):

```
KUBECONFIG=/dev/null claude plugin eval . --tag fast --runs 1 --ablation none --allow-tools Bash Write
```

A `network` case needs `--allow-tools Bash Edit Write "WebFetch(domain:charts.jetstack.io)"`,
and on macOS it still fails: inside the eval sandbox helm cannot verify TLS
(`x509: OSStatus -26276`).

The `conversation` cases need someone to answer AskUserQuestion, which `claude plugin eval`
cannot do: run each by hand in `claude --plugin-dir .` and grade it against its `graders/`.

Load your working copy without installing it: `claude --plugin-dir .`

Build the shipped tree: `bash tools/export.sh --flavor standalone --out <dir>` (plugin `helmup`)
or `--flavor ac-skills` (plugin `devops-helmup` for the internal marketplace; it needs
`tools/export/ac-skills.json`, which only the internal repository carries).

All scripts run on macOS `/bin/bash` 3.2 and BSD userland as well as modern bash.
<!-- repo-only:end -->

## Support

This project is provided under the Apache-2.0 licence on an "as is" basis, without warranty of any
kind. The copyright holders and contributors make no commitment to support or maintain it, to fix
reported problems, or to publish further releases. Issues and pull requests are looked at on a
best-effort basis.
<!-- repo-only:start -->

See [CONTRIBUTING.md](CONTRIBUTING.md) and the [code of conduct](CODE_OF_CONDUCT.md), and report
vulnerabilities as [SECURITY.md](SECURITY.md) describes.
<!-- repo-only:end -->

## License

Apache-2.0, on an "as is" basis; see [LICENSE](LICENSE) and [NOTICE](NOTICE).
<!-- repo-only:start -->

Created by Igor Levin and Ram Azulay; see [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).
<!-- repo-only:end -->
