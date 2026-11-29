---
name: helm-chart-discover
description: Resolve the upstream Helm chart tag and version metadata for a given appVersion. Find chart tags, list recent upstream tags, and report current deployed versions. Works with any Helm chart (helm-repo preferred, git fallback).
---

# Skill: helm-chart-discover

## Purpose

Resolve the upstream Helm chart tag and version metadata for a given `appVersion`. This is a **read-only** skill — it queries upstream sources and local deployed chart directories and never modifies files, except when `--clone-repo` is explicitly used in git mode.

## Configuration

Before running this skill, the agent must read the active profile from `.claude/profiles/<chart>.yaml` to obtain:

| Profile Field              | Maps To Flag         | Description                                           |
| -------------------------- | -------------------- | ----------------------------------------------------- |
| `upstream.helmRepoUrl`     | `--helm-repo`        | Helm repository URL (**preferred** for discovery)     |
| `upstream.helmRepoName`    | `--helm-repo-name`   | Helm repo alias (optional, auto-generated if omitted) |
| `chart.name`               | `--chart-name`       | Chart name in the helm repo                           |
| `upstream.repoUrl`         | `--repo-url`         | Git clone URL (fallback)                              |
| `upstream.localClone`      | `--repo-path`        | Local clone path (fallback)                           |
| `upstream.chartYamlPath`   | `--chart-yaml-path`  | Path to Chart.yaml inside the git repo (git only)     |
| `upstream.tagPrefix`       | `--tag-prefix`       | Tag naming convention (e.g., `<chart-name>-`)         |
| `environments.*.chartDir`  | `--env-chart`        | Per-environment deployed chart directories             |
| *(recommended)*            | `--check-deprecated` | Recommended. Adds deprecation info to output. Does not block the upgrade flow — the agent warns the user and continues. |

**Source preference**: When the profile has `helmRepoUrl`, always pass `--helm-repo` and `--chart-name`. The script uses helm CLI first and falls back to git automatically if the helm repo is unavailable or the version is not found.

**Deprecation check**: The `--check-deprecated` flag is **recommended** on every invocation of this script. It adds minimal overhead (one extra `helm show chart` call) and surfaces deprecation info in the output. When a chart is deprecated, the agent should **warn the user but continue with the normal upgrade flow**. Deprecation does not block discovery, extraction, or migration.

## Inputs

| Parameter          | Required | Default              | Description                                            |
| ------------------ | -------- | -------------------- | ------------------------------------------------------ |
| `appVersion`       | Yes\*    | --                   | Target app version (e.g., `v3.2.6` or `3.2.6`)        |
| `--tag`            | No\*     | --                   | Use a known tag directly (e.g., `<chart-name>-X.Y.Z`) |
| `--list-span [FROM]` | No\*   | --                   | Enumerate **every** version in `(FROM, latest]` — **never capped**. The only listing mode a version table may be built from. `FROM` defaults to the deployed version read from `--env-chart` |
| `--list-all`       | No\*     | --                   | Enumerate the full published history. No floor, no cap |
| `--list-recent`    | No\*     | `10`                 | The N most recent matching versions. **Capped** — answers "what shipped lately", never "what can I upgrade to". Sets `TRUNCATED=true` when it hides versions |
| `--include-prereleases` | No  | `false`              | Include pre-release **and build-metadata** versions — anything carrying a suffix after `MAJOR.MINOR.PATCH`, so `-dev`, `-preview`, `-SNAPSHOT` and `+build7` as well as `-rc`/`-beta`/`-alpha`. Also passes `--devel` to `helm search`, which hides them otherwise |
| `--helm-repo`      | No       | (from profile)       | Helm repository URL (preferred for discovery)          |
| `--helm-repo-name` | No       | auto-generated       | Helm repo alias for `helm repo add`                    |
| `--chart-name`     | No       | --                   | Chart name in the helm repo (required with `--helm-repo`) |
| `--repo-url`       | No       | (from profile)       | Git clone URL for the upstream repo (fallback)         |
| `--repo-path`      | No       | `./upgrade/repo`     | Path to the local git clone (fallback)                 |
| `--chart-yaml-path`| No       | `Chart.yaml`         | Path to Chart.yaml inside the repo (git only)          |
| `--tag-prefix`     | No       | `""`                 | Filter tags to those starting with this prefix         |
| `--clone-repo`     | No       | `false`              | Clone the upstream repo if not present (git only)      |
| `--show-current`   | No       | `false`              | Also report current deployed versions                  |
| `--env-chart`      | No       | --                   | Repeatable: `<name>=<path>` (e.g., `test=./charts/test`) |
| `--check-deprecated` | No     | `false`              | Check if latest version is deprecated; search for successor |
| `--force-refresh`  | No       | `false`              | Force helm repo index refresh (bypass the shared 10-min TTL cache) |

\* One of `appVersion`, `--tag`, `--list-span`, `--list-all`, or `--list-recent` is required.
The three listing modes are mutually exclusive — each makes a different completeness
claim, and one trailer cannot honour two of them at once.

## Prerequisites

- `helm` CLI available on PATH (for helm-repo mode, preferred).
- Git CLI available on PATH (for git fallback mode).
- For helm-repo mode: the chart must be published to a Helm repository.
- For git mode: the upstream repository must be cloned locally, or `--clone-repo` must be used.

## Security

**Read-only.** All operations are git read commands (`log`, `show`, `tag`, `rev-parse`) and, for helm-repo mode, `helm repo add/update`, `helm search`, and `helm show` against the configured `upstream.helmRepoUrl`. When `--check-deprecated` is passed, an additional outbound GET hits the GitHub REST API (`api.github.com`) to fetch the chart's README for migration hints — chart/repo name only, no credentials, 10s timeout (see Deprecation Handling). The only write is the initial `git clone` when `--clone-repo` is used, which writes to the specified `--repo-path` only.

## Workflow

### Using the Script

A standalone script is provided at `.claude/skills/helm-chart-discover/scripts/discover.sh`. Run it from the workspace root:

```bash
# Helm-repo discovery (preferred — no git clone needed)
bash .claude/skills/helm-chart-discover/scripts/discover.sh vX.Y.Z \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name>

# Enumerate every version from the deployed one to latest — the complete listing, and
# the only one a version table may be built from. See § Listing output for the trailer.
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-span <deployedVersion> \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name>

# Helm-repo with show-current and git fallback flags
bash .claude/skills/helm-chart-discover/scripts/discover.sh vX.Y.Z \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name> \
  --show-current \
  --env-chart test=./charts/<chart-name>-test \
  --env-chart prod=./charts/<chart-name>-prod \
  --repo-path ./upgrade/<helm-repo> \
  --chart-yaml-path charts/<chart-name>/Chart.yaml \
  --tag-prefix "<chart-name>-"

# Git-only discovery (fallback) — find tag for an appVersion
bash .claude/skills/helm-chart-discover/scripts/discover.sh vX.Y.Z \
  --repo-path ./upgrade/<helm-repo> \
  --chart-yaml-path charts/<chart-name>/Chart.yaml \
  --tag-prefix "<chart-name>-"

# Clone the repo first if needed
bash .claude/skills/helm-chart-discover/scripts/discover.sh vX.Y.Z --clone-repo \
  --repo-url https://github.com/<org>/<helm-repo>.git \
  --repo-path ./upgrade/<helm-repo> \
  --chart-yaml-path charts/<chart-name>/Chart.yaml \
  --tag-prefix "<chart-name>-"

# Show current deployed versions alongside the target
bash .claude/skills/helm-chart-discover/scripts/discover.sh vX.Y.Z --show-current \
  --env-chart test=./charts/<chart-name>-test \
  --env-chart prod=./charts/<chart-name>-prod \
  --repo-path ./upgrade/<helm-repo> \
  --chart-yaml-path charts/<chart-name>/Chart.yaml \
  --tag-prefix "<chart-name>-"

# Enumerate the FULL span from the deployed version to latest — what a version
# table is built from. Never capped.
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-span 10.1.4 \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name>

# Same, letting the floor be read from the deployed Chart.yaml. For a thin wrapper
# this resolves dependencies[<chart-name>].version, NOT the wrapper's own version:.
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-span \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name> \
  --env-chart test=./charts/<chart-name>-test

# Git fallback. WITHOUT --chart-yaml-path the listing carries no appVersion at all
# (APPVERSION_FIDELITY=none) and cannot answer an appVersion question.
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-span 10.1.4 \
  --repo-path ./upgrade/<helm-repo> \
  --chart-yaml-path charts/<chart-name>/Chart.yaml \
  --tag-prefix "<chart-name>-"

# Full published history, pre-releases included — both opt-in
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-all --include-prereleases \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name>

# "What shipped lately" — CAPPED, and NOT a source for a version table
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-recent 20 \
  --repo-path ./upgrade/<helm-repo> \
  --tag-prefix "<chart-name>-"

# Use a known tag directly (skip the search)
bash .claude/skills/helm-chart-discover/scripts/discover.sh --tag <chart-name>-X.Y.Z \
  --repo-path ./upgrade/<helm-repo> \
  --chart-yaml-path charts/<chart-name>/Chart.yaml
```

### Manual Steps (if not using the script)

#### Step 1 -- Read Current Deployed Versions

Read the current chart versions from any deployed environments:

```bash
# For each environment chart directory from the profile:
grep -E '^(version|appVersion):' <env_chart_dir>/Chart.yaml
```

#### Step 2 -- Clone or Verify the Upstream Repository

```bash
REPO_PATH="<from profile: upstream.localClone>"
REPO_URL="<from profile: upstream.repoUrl>"

if [ -d "$REPO_PATH" ] && git -C "$REPO_PATH" rev-parse --git-dir > /dev/null 2>&1; then
  echo "Repository already exists at ${REPO_PATH}, skipping clone."
else
  git clone "$REPO_URL" "$REPO_PATH"
fi
```

#### Step 3 -- Normalize the Version String

Ensure the version starts with `v`:

```bash
APP_VERSION="<appVersion>"
[[ "$APP_VERSION" != v* ]] && APP_VERSION="v${APP_VERSION}"
```

#### Step 4 -- Find the Commit That Introduced the appVersion

```bash
CHART_PATH="<from profile: upstream.chartYamlPath>"
COMMIT_HASH=""

while IFS= read -r line; do
  HASH=$(echo "$line" | awk '{print $1}')
  if git -C "$REPO_PATH" show "${HASH}:${CHART_PATH}" 2>/dev/null \
       | grep -qF "appVersion: ${APP_VERSION}"; then
    COMMIT_HASH="$HASH"
    break
  fi
done < <(git -C "$REPO_PATH" log --all --oneline \
           --grep="${APP_VERSION}" -- "$CHART_PATH" 2>/dev/null)

if [ -z "$COMMIT_HASH" ]; then
  echo "Error: No commit found for appVersion '${APP_VERSION}'" >&2
  exit 1
fi
```

#### Step 5 -- Find the Tag

```bash
TAG_PREFIX="<from profile: upstream.tagPrefix>"
TAG=$(git -C "$REPO_PATH" tag --contains "$COMMIT_HASH" \
      | grep "^${TAG_PREFIX}" | head -1)

if [ -z "$TAG" ]; then
  echo "Error: No ${TAG_PREFIX}* tag found for commit ${COMMIT_HASH}" >&2
  exit 1
fi
```

#### Step 6 -- Read Chart Metadata at the Tag

```bash
CHART_CONTENT=$(git -C "$REPO_PATH" show "${TAG}:${CHART_PATH}")
CHART_VERSION=$(echo "$CHART_CONTENT" | grep -m1 '^version:' | cut -d: -f2 | xargs)
APP_VERSION=$(echo "$CHART_CONTENT" | grep -m1 '^appVersion:' | cut -d: -f2 | xargs)

echo "TAG=${TAG}"
echo "CHART_VERSION=${CHART_VERSION}"
echo "APP_VERSION=${APP_VERSION}"
echo "COMMIT=${COMMIT_HASH:0:8}"
```

## Outputs

The script outputs key=value pairs that downstream skills consume:

| Variable        | Example          | Description                                   |
| --------------- | ---------------- | --------------------------------------------- |
| `TAG`           | `<chart-name>-X.Y.Z`  | The upstream git tag                          |
| `CHART_VERSION` | `9.3.5`          | Helm chart version                            |
| `APP_VERSION`   | `v3.2.6`         | Application version (with `v` prefix)         |
| `COMMIT`        | `89981a6a`       | Short commit hash                             |

When an `appVersion` is requested but **no chart version in the helm repo pins it**, the
script does not go silent — that would read as a broken lookup rather than as the answer.
What it does depends on whether git can still answer, because Safety Invariant #1 makes git
the fallback precisely when a version is not published in the helm repo:

- **A git fallback is available** (`--clone-repo`, or `--repo-path` pointing at a real git
  repo): the facts go to **stderr** as a warning naming the nearest carriers, **no
  machine-readable keys are emitted**, and execution continues into git mode. Printing an
  empty `CHART_VERSION=` here would be worse than silence — git may print a real one
  moments later, leaving a consumer two values for one key.
- **No git fallback**: the finding is terminal. It is printed as keys and the script
  exits 3 (or 6/7 if `--check-deprecated` finds the chart deprecated — that outranks it):

| Variable                | Example                       | Description                                              |
| ----------------------- | ----------------------------- | -------------------------------------------------------- |
| `APP_VERSION_UNPINNED`  | `v3.4.7`                      | The requested appVersion that no chart version carries    |
| `NEAREST_BELOW`         | `chart 10.2.2 -> v3.4.6`      | Closest carrier below, compared component-wise           |
| `NEAREST_ABOVE`         | `chart 10.2.3 -> v3.5.0`      | Closest carrier above                                    |
| `UNPARSEABLE_APPVERSIONS` | `3`                         | Only when > 0. Rows whose appVersion cannot be ordered (`alpine-3.19`, `latest`, a git describe), so they were excluded from the neighbour search. They can still match EXACTLY — this is not the same as having no appVersion |
| `NOTE`                  | (prose)                       | Names how many versions were checked                      |

There is **no `CHART_VERSION` key** in this block — absent, not empty, so a consumer cannot
use it unguarded.

`NEAREST_BELOW` / `NEAREST_ABOVE` are the greatest appVersion strictly below and the smallest
strictly above the request, compared component-wise and chosen **independently of chart
ordering**. That distinction is not academic: a backport ships a *lower* appVersion in a
*higher* chart version, and picking the first row of a chart-sorted list would then name a
neighbour that is not the nearest. The tie-break, when several chart versions carry the winning
appVersion, is asymmetric on purpose — it names the closest chart on each side rather than the
newest: **below** the highest chart still on that appVersion (the furthest you can go and stay
put), **above** the lowest chart that reaches it (the smallest upgrade that gets there).

Comparison is **full SemVer precedence**, not a numeric triple: a prerelease ranks below its own
release (`v3.4.7-rc.1` < `v3.4.7`), prerelease identifiers compare per SemVer §11.4, and build
metadata is ignored (§10) so two charts differing only in `+build` carry one appVersion. An
appVersion that is *not* semver is **excluded and counted** (`UNPARSEABLE_APPVERSIONS`), never
coerced to zero — coercion silently made `alpine-3.19` the lowest thing in the index and produced
a confident wrong neighbour.

The platform implements the same rules in Go (`appVersionCompare`, `internal/api/appversion.go`)
for its own app-version lookup. The two are **not** gated against each other — a shared fixture
was tried and removed as not worth its upkeep — so a change to these rules has to be made in both
places by hand, and nothing will fail if it is not.

A chart's release cadence can skip an upstream app release entirely — argo-cd goes
10.2.2 (`v3.4.6`) → 10.2.3 (`v3.5.0`), so nothing pins `v3.4.7`. That is a real
answer, and the caller must be able to report it as one.

When several chart versions carry the requested appVersion, `CHART_VERSION` is the
newest and `CARRIER_COUNT` / `ALL_CARRIERS` list them all. Reporting only the newest
hides equally valid answers.

When `--show-current` is used, also outputs:

- Current chart version and appVersion per environment
- Version delta (current -> target) for each environment

### Listing output (`--list-span` / `--list-all` / `--list-recent`)

Listing modes do **not** emit the four single-version pairs above. They emit a
heading, one line per version, and a machine-readable trailer. **The trailer is the
part a consumer must read**: without it, a capped listing is indistinguishable from
a genuinely short one — which is how a version table can look complete and be wrong.

```
=== Upgrade span: 9.5.11 -> 10.4.0 — 30 versions, COMPLETE (none omitted) ===

  argo-cd-10.4.0                chart=10.4.0      app=v3.5.1        app upgrade
  argo-cd-10.3.3                chart=10.3.3      app=v3.5.1        app upgrade  <- app moved here (from v3.5.0)
  ...
  argo-cd-9.5.12                chart=9.5.12      app=v3.4.1        app upgrade  <- app moved here (from v3.3.9)

LISTED_COUNT=30
SPAN_FROM=9.5.11
SPAN_TO=10.4.0
TRUNCATED=false
PRERELEASES_INCLUDED=false
APPVERSION_FIDELITY=full
```

| Field                  | Meaning                                                                    |
| ---------------------- | -------------------------------------------------------------------------- |
| `LISTED_COUNT`         | Number of version lines printed; **must equal** the rows above it           |
| `SPAN_FROM`            | Exclusive floor of the interval, or `-` for `--list-all` / `--list-recent`  |
| `SPAN_TO`              | Inclusive ceiling — the newest version considered                           |
| `TRUNCATED`            | `true` when a cap hid versions inside the span. **The only signal that a listing is incomplete** — a consumer that ignores it cannot tell |
| `PRERELEASES_INCLUDED` | `false` by default; `true` only with `--include-prereleases`                |
| `APPVERSION_FIDELITY`  | `full` when every line carries `app=`. `partial` when at least one listed version publishes no appVersion (that row renders `app=unknown`) — the CHART listing is still complete, the hole is in the app column. `none` in git mode without `--chart-yaml-path`, where appVersion cannot be recovered at all. Neither `partial` nor `none` **can answer an appVersion question** for the affected rows — say so rather than reporting an absence. A `partial` hole also suppresses that row's app badge and the `<- app moved here` marker on **both** sides of it, so the transition it hides is exactly the one an appVersion question is usually about |

Row format, ordered **descending semver** — never source order, never date order.
Comparison is component-wise, so `1.9.10` correctly sorts above `1.9.2`. With
`--include-prereleases` the order is SemVer precedence: `1.2.3` above `1.2.3-rc.10` above
`1.2.3-rc.9`, build metadata ignored:

```
  <tag>  chart=<chartVersion>  app=<appVersion>  [app upgrade|app unchanged]  [<- app moved here (from <v>)]
```

Two different app-version facts appear per row, and both are needed:

- `app upgrade` / `app unchanged` compares the row against the **deployed** app
  version (the same rule as the platform's `buildAvailableVersions`, rendered as
  badges in the UI). Present only when the deployed appVersion is known.
- `<- app moved here` marks the row where the app version differs from the next
  **older** row. This is what answers "which chart version moved the app", and it
  is not derivable from the badge.

**Completeness.** `--list-span` and `--list-all` never cap: every stable version in
the interval gets a line and `TRUNCATED=false`. `--list-recent N` is a deliberately
truncated view for callers that want the last few; it sets `TRUNCATED=true` whenever
more versions exist. **Do not build a version table from `--list-recent`** — see
`helm-scout`'s *Version Span and Table Contract*, the report-side half of this schema.

**Loud degradation.** If the span floor cannot be established — none supplied, or
absent from the index — the script prints a `SPAN UNAVAILABLE: <reason>` banner and
then lists **every** stable version un-truncated, exiting 0. It never emits a quietly
empty span, and never silently relabels a full history as a span.

The contract is enforced by `scripts/listing-contract-test.sh` (run by `make listing-check`
and by helmup CI), which asserts the trailer is present, that `LISTED_COUNT`
matches the rows actually printed, that no version appears twice when fed the doubled
payload that caused the real bug, that a span excludes its floor and orders numerically,
and that exit codes hold.

It drives the script through **`DISCOVER_FAKE_SEARCH_JSON`** — a test-only seam naming a
file whose contents replace what `helm search repo` would have returned. That is what makes
the contract gateable in CI: the only helm-bearing CI image has no python3 and helm has no
`file://` protocol handler, so a fixture-repo test cannot run there, while every invariant
worth gating is a property of this script's own parse/filter/render pipeline. The seam is
inert unless the variable is set — never set it outside a test.

## Error Handling

| Exit Code | Situation                              | Action                                                                   |
| --------- | -------------------------------------- | ------------------------------------------------------------------------ |
| 1         | Invalid arguments                      | Show usage and exit                                                      |
| 2         | Repository not found or not a git repo, or `helm search repo` failed | Suggest using `--clone-repo` or manual clone. A failed search means the listing, appVersion lookup or successor search has **no answer** — never report it as an empty listing or as "no successor" |
| 3         | appVersion could not be resolved to a chart version — either no git commit was found for it, or (helm-repo mode, no git fallback available) **no published chart version pins it** | Check which case it is by looking for `APP_VERSION_UNPINNED` in the output. Present → this is a **stated finding, not a failure**: report it with the nearest carriers (see § Agent Behavior on Exit Codes). Absent → confirm the version exists upstream; the repo may need a `git fetch` |
| 4         | No matching tag found                  | The tag may not yet be published; report the commit hash                 |
| 5         | Could not read chart metadata at tag   | The Chart.yaml structure may have changed; investigate manually          |
| 6         | Chart deprecated, successor found      | Warn user; include successor info in output. Continue with upgrade flow |
| 7         | Chart deprecated, no successor found   | Warn user the chart is deprecated. Continue with upgrade flow           |

## Deprecation Handling

When the agent calls `discover.sh` with `--check-deprecated`, the script automatically detects if the latest chart version is marked as deprecated and searches for successor charts.

**Deprecation is informational — it does NOT block the upgrade flow.** The agent warns the user and continues normally.

### What Triggers It

- The **latest** version in the helm repo has `deprecated: true` in its Chart.yaml
- The flag `--check-deprecated` is passed to the script

### What It Does

1. **Detects deprecation** — Runs `helm show chart` on the latest version and checks for `deprecated: true`
2. **Searches same helm repo** — Lists all charts in the repo whose name contains the current chart name (e.g., `<chart-name>` matches `<chart-name>-operator`). Excludes the deprecated chart itself and any other deprecated charts.
3. **Searches GitHub README** — Uses the `sources` URLs from Chart.yaml to find the upstream GitHub repository. Fetches the README via GitHub REST API (no git clone needed) and searches for deprecation/migration keywords: `deprecated`, `successor`, `replacement`, `migrate to`, `moved to`, `use .* instead`.
4. **Verifies cross-repo successors** — When the README analysis finds helm repo URLs (e.g., `https://org.github.io/repo`), the script adds them as temporary helm repos and runs `helm search repo` to verify the chart actually exists there. Verified successors are reported with `SUCCESSOR_VERIFIED=true`.
5. **Reports findings** — Prints a structured report including:
   - `SUCCESSOR_HELM_REPO_URL` — verified (or unverified) successor helm repo URL
   - `SUCCESSOR_HELM_REPO_NAME` — derived repo alias
   - `SUCCESSOR_VERIFIED` — `true` if the chart was found in the successor repo, `false` if URL was found but chart not confirmed
   - `SUCCESSOR_CHART_VERSION` / `SUCCESSOR_APP_VERSION` — latest version in the successor repo (when verified)

### Agent Behavior on Exit Codes

**Exit code 6** (deprecated, successor found):
1. Present the deprecation warning and successor info to the user (informational).
2. If the profile does not already have `upstream.comparisonChart` set, ask the user if they want to record a successor as the comparison chart for future diffing.
3. If the user provides one, update `upstream.comparisonChart` in the profile.
4. **Continue with the normal upgrade flow** — proceed to extraction, diffing, migration, and validation as usual.

**Exit code 7** (deprecated, no successor found). A successor search whose `helm search repo`
failed, or that left a README-named successor repo unchecked (it could not be added, or the current
repo URL could not be resolved), prints `SUCCESSOR_SEARCH=failed` and exits **2** instead:
successors are unknown, not absent.
1. Warn the user that the chart is deprecated and no successor was found automatically.
2. If the profile does not already have `upstream.comparisonChart` set, ask the user if they want to provide an alternative chart/repo for comparison.
3. If the user provides one, update `upstream.comparisonChart` in the profile.
4. **Continue with the normal upgrade flow** regardless of the user's answer.

**Exit code 3 carrying `APP_VERSION_UNPINNED`** (the requested appVersion exists upstream,
but no published chart version pins it):
1. **Do not report this as a lookup failure.** It is the answer. A chart's release cadence
   can skip an upstream app release entirely — argo-cd goes 10.2.2 (`v3.4.6`) → 10.2.3
   (`v3.5.0`), so nothing pins `v3.4.7`.
2. State it, with the `NEAREST_BELOW` / `NEAREST_ABOVE` carriers the script names, so the
   user can pick a real target without re-querying.
3. There is **no `CHART_VERSION`** in this output — the key is absent, not empty. Do not
   substitute a nearest carrier as if it were the answer.
4. Ask the user which carrier they want, or whether to target the appVersion's nearest
   chart version. Do not guess.

Note this exit is only reached when **no git fallback is available**. With a git repo
configured, an unpinned appVersion produces a stderr warning naming the same carriers and
execution continues into git mode (Safety Invariant #1: git is the fallback precisely when
the version is not published in the helm repo). Deprecation still outranks it — with
`--check-deprecated`, a deprecated chart returns 6/7 even when the appVersion is unpinned,
because that is the more important finding.

### Example

```bash
# Discovery with deprecation check (recommended)
bash .claude/skills/helm-chart-discover/scripts/discover.sh --list-span <deployedVersion> \
  --helm-repo https://<org>.github.io/<helm-repo> \
  --chart-name <chart-name> \
  --check-deprecated

# Output when deprecated with successor:
# === Upgrade span: <deployedVersion> -> <latest> — N versions, COMPLETE (none omitted) ===
#   ...
#
# LISTED_COUNT=N
# SPAN_FROM=<deployedVersion>
# SPAN_TO=<latest>
# TRUNCATED=false
# PRERELEASES_INCLUDED=false
# APPVERSION_FIDELITY=full
#
# === Deprecation Notice ===
# Chart '<chart-name>' in repo '_helm-upgrade-<chart-name>' is marked as DEPRECATED.
#
# --- Searching same helm repo for successor charts ---
#   <chart-name>-operator            chart=X.Y.Z    app=vX.Y.Z
#     <Chart Display Name>
#   ...
#
# --- Searching upstream GitHub README for migration hints ---
#   ...
#
# === Successor Discovery Summary ===
# DEPRECATED=true
# CURRENT_CHART=<chart-name>
# CANDIDATE_COUNT=3
# CANDIDATES_JSON=[...]
```
