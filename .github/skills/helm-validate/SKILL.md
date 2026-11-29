---
name: helm-validate
description: Validate a Helm chart using helm lint and helm template. Checks for errors, warnings, unknown fields, plaintext secrets, correct environment domains, and explicit image tags. Works with any Helm chart.
---

# Skill: helm-validate

## Purpose

Validate a Helm chart and values file by running `helm lint`, `helm template`, and a suite of post-render checks (secrets audit, domain verification, image tag verification). This is a **read-only** skill — it only reads chart files and renders templates without modifying anything.

## Configuration

Before running this skill, the agent must read the active profile from `.claude/profiles/<chart>.yaml` to obtain:

| Profile Field                     | Maps To Flag          | Description                                          |
| --------------------------------- | --------------------- | ---------------------------------------------------- |
| `environments.{env}.chartDir`     | `--chart-dir`         | Path to the chart directory                          |
| `environments.{env}.releaseName`  | `--release-name`      | Helm release name for template rendering             |
| `environments.{env}.domain`       | `--expected-domain`   | Expected domain for Ingress/Service verification     |
| Other env domains                 | `--cross-check-domain`| Other environment domains that should NOT appear     |

## Inputs

| Parameter             | Required | Default                                      | Description                                                     |
| --------------------- | -------- | -------------------------------------------- | --------------------------------------------------------------- |
| `--chart-dir`         | Yes      | --                                           | Path to the chart directory                                     |
| `--values-file`       | Yes      | --                                           | Path to the values file to validate with                        |
| `--env`               | Yes      | --                                           | Environment name (used in report output)                        |
| `--release-name`      | No       | `release-<env>`                              | Helm release name for template rendering                        |
| `--expected-domain`   | No       | --                                           | Domain to verify in rendered output                             |
| `--cross-check-domain`| No      | --                                           | Domain that should NOT appear (repeatable)                      |
| `--manifest-out`      | No       | --                                           | Write the rendered resource inventory (sorted `kind/namespace/name`; no namespace in the manifest is `(release-namespace)`) to this path, for use as a later baseline. Not written when `helm template` failed, so an existing file is never replaced by a partial inventory |
| `--baseline-manifest` | No       | --                                           | Compare this run's inventory against a previous one; reports which resources appeared/disappeared, and warns loudly when the inventory is IDENTICAL |
| `--deps-build`        | No       | off                                          | When the chart declares `dependencies:` or has `Chart.lock` or a non-empty `charts/`, build the dependencies on a throwaway copy with `helmsman-chartcheck` and lint/template **the copy**. Exit 6 if the build fails; a build that could not run is a WARN |

**Note on `--baseline-manifest`.** `--manifest-out` on the OLD chart + `--baseline-manifest` on the
NEW one is the only check here that can catch an upgrade whose chart body never moved. A chart whose
`Chart.yaml` version was bumped while `templates/` stayed behind lints and renders perfectly — the
old templates are valid — so every other check in this skill passes. What gives it away is that the
rendered resource set is unchanged. A disappeared resource is reported as a WARN, not an error: real
upgrades do remove resources, and only the user can say whether this one was meant to.

**Note on `--deps-build`.** `helm lint` and `helm template` read only what is already in `charts/`.
A `Chart.lock` that no longer matches `Chart.yaml`'s `dependencies:`, or a locked version its
repository has withdrawn, passes both of them and then fails when Argo CD runs `helm dependency
build` to sync. With `--deps-build` the script runs `helmsman-chartcheck build`, which copies the
chart dir into a fresh dir under `mktemp -d`, builds it there through the platform's egress guard,
and the script lints and renders the built copy. A failed build exits **6** before lint runs, and
before `--manifest-out` is written, so never combine `--deps-build` with `--manifest-out` or
`--baseline-manifest`: give it a run of its own. The chart dir is never written, and the copy is
removed on exit. A `file://` dependency that climbs out of the chart (`file://../x`) cannot resolve
from a copy: the build is reported as not run (a WARN), and lint and template run on the chart dir
as it is. `Chart.yaml`, `requirements.yaml`, `Chart.lock` and `requirements.lock` are all checked,
and a `..` in any path segment (`file://deps/../../x`) counts. An in-chart `file://` path is copied
with the chart and builds normally. A chart that contains a symlink or any other non-regular file,
at any depth, is not built: the build could write through it out of the copy. The script checks
the chart dir, and `helmsman-chartcheck` refuses it again while copying. That is also reported as
not run (a WARN), and lint and template run on the chart dir as it is. A build the CLI could not
run (an unreachable or refused repository, an `oci://` or alias dependency, a timeout, the size
caps) is **not** a 6: it is reported as `dependency build not run (<reason>)`, a WARN, and lint and
template run on the chart dir as it is. So is a missing CLI: the script resolves
`$HELMSMAN_CHARTCHECK`, then `helmsman-chartcheck` on PATH, and otherwise warns `dependency build
not run: helmsman-chartcheck unavailable`. The executor image installs it; on a desktop, run
`make install-tools` in the Go checkout (the platform repo), which builds it into `$(go env GOPATH)/bin`
(or `$GOBIN`). The script never builds it itself. It never falls back to `helm dependency build`. The flag is
opt-in, and without it the script behaves exactly as before.
Read-only callers (`helm-k8s-compat`) must not pass it, because their cards forbid `helm dependency
build`. It needs network access to the dependency repositories.

## Prerequisites

- **`helm` CLI must be installed.** If not found, the skill stops with install instructions.
- The chart directory and values file must exist.

## Security

**Read-only.** Runs `helm lint` and `helm template` which only read files and produce output. No files are created, modified, or deleted. The one exception is `--deps-build`: it writes a temporary copy of the chart under `mktemp -d` and removes it on exit. The chart dir itself is still never written.

**`--deps-build` fetches through the platform's egress guard.** The build runs in
`helmsman-chartcheck`, whose only HTTP client is the server's `discovery.EgressGuard`: every dial
is checked at connect time, every redirect is re-checked, and a loopback, RFC1918 (so the
cluster's own private-range addresses), link-local (including 169.254.169.254), multicast or
unspecified address is refused unless `HELMSMAN_DETECT_ALLOW_HOSTS` names the host. Each response body is capped at 64 MiB, the chart
tree at 256 MiB, and the whole build at 90 s. A refused or unreachable repository is reported as
not run, never retried through `helm dependency build`. The guard is a dial guard, not a sandbox:
it still dials the public hosts the chart names. So pass `--deps-build` only on a chart that is
about to be deployed, whose dependency hosts Argo CD will dial on sync anyway (the host class
ADR-0030 and ADR-0031 name). Never pass `--deps-build` on a chart you would not deploy.

## Workflow

### Using the Script

A standalone script is provided at `.claude/skills/helm-validate/scripts/validate.sh`. Run it from the workspace root:

```bash
# Validate with domain checking
bash .claude/skills/helm-validate/scripts/validate.sh \
  --chart-dir ./charts/<chart-name>-test \
  --values-file ./charts/<chart-name>-test/new-values-test-vX.Y.Z.yaml \
  --env test \
  --release-name <release-name> \
  --expected-domain test.<app-name>.example.com \
  --cross-check-domain <app-name>.example.com

# Minimal — just lint and template
bash .claude/skills/helm-validate/scripts/validate.sh \
  --chart-dir ./charts/my-chart \
  --values-file ./charts/my-chart/values-staging.yaml \
  --env staging

# Verbose mode for debugging
bash .claude/skills/helm-validate/scripts/validate.sh \
  --chart-dir ./charts/<chart-name>-test \
  --values-file ./charts/<chart-name>-test/new-values-test-vX.Y.Z.yaml \
  --env test \
  -v
```

### Manual Steps (if not using the script)

#### Step 1 — Verify helm CLI

```bash
helm version
```

If `helm` is not found:

> `helm` CLI is required for validation. Install it from https://helm.sh/docs/intro/install/ and re-run this step.

#### Step 2 — Run helm lint

```bash
helm lint <chart-dir> \
  --values <values-file>
```

Check for errors and warnings in the output.

#### Step 3 — Run helm template

```bash
helm template <release-name> <chart-dir> \
  --values <values-file> \
  --debug \
  2>&1
```

Check for:

- **Errors** — any line containing `Error:` or `error:`
- **Warnings** — lines containing `WARNING:`
- **Unknown fields** — lines containing `coerce` or `did not find expected`

#### Step 4 — Secrets audit

Scan the rendered output for patterns that indicate plaintext secrets:

- `password:` with a non-empty value
- `secret:` with a non-empty value
- `token:` with a non-empty value
- `apiKey:`, `api_key:`, `private_key:`, `client_secret:`, `connectionString:`

Exclude templated values (`{{ }}`), empty strings (`""`, `''`), and comments (`#`).

#### Step 5 — Environment-specific domain verification

If `--expected-domain` was provided, verify it appears in the rendered output.

If `--cross-check-domain` was provided, verify those domains do NOT appear — this catches accidental cross-environment contamination.

#### Step 6 — Image tag verification

Scan all `image:` references in the rendered output. Flag any that:

- Use the `latest` tag explicitly
- Have no tag at all (bare image reference)

### What the Script Does Differently

The `validate.sh` script enhances the manual steps with:

1. **Structured output** — collects all errors and warnings into arrays and presents a clean summary at the end.
2. **Cross-environment check** — verifies other environment domains do NOT appear in the output.
3. **Exit code semantics** — returns 0 for pass (with or without warnings), non-zero for failures, with specific codes for different failure types.
4. **Manifest counting** — reports how many Kubernetes resources were rendered, plus the
   `kind/namespace/name` inventory behind that number (`--manifest-out` to save it, `--baseline-manifest` to
   diff against a previous one). The count on its own proves nothing: a resource swapped for another
   keeps it constant, and an unchanged inventory across a version bump is precisely the signature of
   a chart body that did not move.

## Outputs

The script produces a validation report:

```
=== Helm Validation ===
Chart:  <chart-dir>
Values: <values-file>
Env:    <env>

Helm version: v3.14.0+g3fc9f4b

--- Running helm lint ---
==> Linting <chart-dir>
[INFO] Chart.yaml: icon is recommended
1 chart(s) linted, 0 chart(s) failed

--- Running helm template (release: <release-name>) ---
Rendered 45 Kubernetes resources.

--- Secrets Audit ---
No plaintext secrets detected.

--- Environment Verification ---
Domain '<expected-domain>' found 3 time(s) in rendered output.

--- Image Tag Verification ---
All container images use explicit tags.

===========================================
         VALIDATION SUMMARY
===========================================

RESULT: PASS
helm template passed for <env>. Rendered manifests look valid.
```

### Result Categories

| Result                  | Exit Code | Meaning                                         |
| ----------------------- | --------- | ----------------------------------------------- |
| **PASS**                | 0         | No errors, no warnings                          |
| **PASS (with warnings)**| 0         | No errors, but warnings to review               |
| **FAIL**                | 3, 4, 5, or 6 | Errors found — must fix before deploying     |

On FAIL the exit code follows this precedence: template errors → 4, else lint errors → 3, else
environment/domain errors → 5. A failed `--deps-build` dependency build exits 6 at once, before
lint or template runs.

### Interpreting Results (for agents)

**NEVER report an overall PASS when the script printed `RESULT: FAIL` or exited non-zero.**
"Effective PASS" is prohibited vocabulary. Instead:

1. Report the script verdict verbatim — the `RESULT:` line and the exit code.
2. Add your per-item assessment: for each error/warning, state whether you believe it is genuine
   or a suspected script false positive, with concrete evidence (the rendered line, the values
   file line, the boundary case).
3. Let the user decide. A suspected false positive is a reason to show your evidence — never a
   license to rewrite the verdict.

Warnings never change the exit code; they are review items, not failures. If the same
*legitimate* warning class recurs across 3+ validated runs of a chart, flag it to the user as a
candidate for a future suppression mechanism instead of silently tolerating it.

## Error Handling

| Exit Code | Situation                              | Action                                                      |
| --------- | -------------------------------------- | ----------------------------------------------------------- |
| 1         | Invalid or missing arguments           | Show usage and exit                                         |
| 2         | `helm` CLI not found                   | Print install instructions and exit                         |
| 3         | `helm lint` failed                     | Surface lint errors; fix chart or values file                |
| 4         | `helm template` failed                 | Surface template errors; fix chart or values file            |
| 5         | Environment-specific validation failed | Wrong domain detected — likely a values file misconfiguration |
| 6         | dependency build failed (`--deps-build` only) | Surface the build's error, then regenerate `Chart.lock` or fix `dependencies:` — Argo CD would fail the same build. A repository that could not be reached is not a 6: it is a `dependency build not run` WARN |
