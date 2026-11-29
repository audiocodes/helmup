---
name: helm-version-check
description: Compare deployed Helm wrapper chart versions against the latest available upstream. Zero configuration — auto-discovers charts by scanning for Chart.yaml files with dependencies.
---

# Skill: helm-version-check

## Purpose

Answer: "Am I up to date? What upgrades are available?" for any Helm wrapper chart in a project directory. This is a **read-only** skill — it never modifies files.

### Scope — two points, deliberately not a span

This skill answers **current vs latest** and nothing in between, by design. `query_git`
in `version-check.sh` spells out why the git path returns chart versions with no
appVersion — recovering one means fetching `Chart.yaml` at every tag, one round trip per
version, "for data the delta class does not need" — and the same arithmetic holds for the
helm path: a delta class (patch / minor / major) is a function of two versions, not N.

**Do not "fix" this into a span enumerator.** Enumerating every version between deployed
and latest is `helm-chart-discover`'s job (`discover.sh --list-span`, documented under
§ Listing output), presented under `helm-scout`'s *Version Span and Table Contract*; the
platform's equivalent is `buildAvailableVersions` in `internal/api/handlers.go`. Two
skills answering **the same question at different cost** is the intent — the same pattern
CLAUDE.md's instant-panel rule describes on the platform side. A caller that needs the
versions in between is calling the wrong skill, and adding the enumeration here would
turn a one-call-per-chart notification loop into an N-call one.

## Security

**Read-only.** Never creates, modifies, or deletes files.

## How It Works

1. **Scan** a directory for `Chart.yaml` files (excludes `charts/`, `node_modules/`, `upgrade/`, `.opencode/`, `.claude/skills/`, `.github/skills/`, `charts-old/`)
2. **Parse** the `dependencies:` block from each — extracts dependency name, pinned version, and repository URL
3. **Query upstream** for the current appVersion and the latest available version:
   - `oci://` repositories: `helm show chart <repo>/<name>`
   - `https://` repositories: `helm search repo <name>/<chart>`
4. **Fall back to git tags** — only when the helm/OCI query yields nothing, or when the
   `repository:` is not a helm repo at all (a git-only chart). Requires `--git-url`.
5. **Check deprecation** — runs `helm show chart` on the latest version and checks for `deprecated: true`
6. **Compare** current vs latest and report (including deprecation warnings)

No config files needed for the helm path. The script reads everything it needs from
`Chart.yaml` dependency declarations; only the git fallback needs coordinates passed in.

### Source order — helm first, git fallback

This follows **safety invariant #1**: *"always prefer `helm pull`, `helm show`, `helm search
repo` over git cloning. Git is fallback only when the chart has no Helm repo or the version
isn't published there."*

The fallback is **sequential, never a union** — a chart published both ways must not appear
twice, and the helm answer wins because only the index carries `appVersion` and the
deprecation flag. Git tags yield the chart version alone (`appVersion: n/a`), matching the
platform resolver's git provider.

Git is consulted when, and only when:

| Situation | Result |
|---|---|
| helm/OCI query returned a version | that version — git is not contacted |
| helm repo unreachable, private, or 5xx | git tags |
| chart absent from the index | git tags |
| `repository:` is a git URL or unparseable | git tags (helm cannot query it at all) |
| `--git-url` not passed | `status: unreachable` — or `retired`, see below |

Passing `--git-url` therefore suppresses `retired` entirely: a git arm that was attempted
and did not answer leaves the evidence incomplete, so the verdict stays `unreachable`.

The `repository` field in the output names the source that actually answered, prefixed
`git:` when the fallback served it — so a report never implies the helm repo had a version it
did not.

## Usage

```bash
# Scan entire repo (default)
bash .claude/skills/helm-version-check/scripts/version-check.sh

# Scan a specific directory
bash .claude/skills/helm-version-check/scripts/version-check.sh --dir test/

# Filter to a specific dependency
bash .claude/skills/helm-version-check/scripts/version-check.sh --chart <chart-name>

# Brief output (one line per chart, good for CI)
bash .claude/skills/helm-version-check/scripts/version-check.sh --format brief

# JSON output (machine-readable)
bash .claude/skills/helm-version-check/scripts/version-check.sh --format json

# Combine options
bash .claude/skills/helm-version-check/scripts/version-check.sh --dir test/ --chart <chart-name> --format table

# Enable the git fallback for a chart whose profile has repoType: git.
# Helm is still tried first; tags are used only if it cannot answer.
bash .claude/skills/helm-version-check/scripts/version-check.sh \
  --dir <chartDir> --chart <chart-name> --format json \
  --git-url <upstream.repoUrl> --tag-prefix <upstream.tagPrefix>
```

## Inputs

| Flag | Required | Default | Description |
|---|---|---|---|
| `--dir <path>` | No | repo root | Directory to scan for Chart.yaml files |
| `--chart <name>` | No | all | Filter to a specific dependency name |
| `--format <type>` | No | `table` | Output format: `table`, `brief`, or `json` |
| `--git-url <url>` | No | off | Git remote to read versions from **when helm cannot answer**. Pass the profile's `upstream.repoUrl`. Without it a git-only chart reports `unreachable`. |
| `--tag-prefix <pfx>` | No | strips a leading `v` | Stripped from tags before parsing the version. Pass the profile's `upstream.tagPrefix` — monorepos need it, or tags like `my-chart-1.2.3` are not valid semver and no versions are found. |
| `--force-refresh` | No | off | Force helm repo index refresh (bypass the shared 10-min TTL cache in `helm-repo.sh`) |

Prereleases and build-metadata tags are excluded — they are not upgrade targets.

## Outputs

### Table format (default)

```
=== Helm Version Report ===

test/Chart.yaml
  <chart-name> (oci://ghcr.io/<org>/<helm-repo>)
    Current: X.Y.Z      (app: vX.Y.Z)
    Latest:  X.Y.Z      (app: vX.Y.Z)   ^ major upgrade
```

### When chart is deprecated

```
=== Helm Version Report ===

test/Chart.yaml
  <chart-name> (https://<org>.github.io/<helm-repo>)
    Current: X.Y.Z      (app: X.Y.Z)
    Latest:  X.Y.Z      (app: X.Y.Z)   ^ major upgrade
    ⚠️  DEPRECATED — chart is marked deprecated upstream
```

### Brief format

```
test/:<chart-name> X.Y.Z(vX.Y.Z) -> X.Y.Z(vX.Y.Z) [MAJOR]
test/:<chart-name> X.Y.Z(X.Y.Z) -> X.Y.Z(X.Y.Z) [MAJOR|DEPRECATED]
```

### JSON format

```json
[
  {
    "chartDir": "test/",
    "dependency": "<chart-name>",
    "repository": "oci://ghcr.io/<org>/<helm-repo>",
    "current": { "chartVersion": "X.Y.Z", "appVersion": "vX.Y.Z" },
    "latest": { "chartVersion": "X.Y.Z", "appVersion": "vX.Y.Z" },
    "status": "major",
    "deprecated": false
  }
]
```

`status` is one of `same`, `patch`, `minor`, `major`, `ahead`, `unreachable`, `retired`.

### When upstream is unreachable

```
test/Chart.yaml
  <chart-name> (oci://ghcr.io/<org>/<helm-repo>)
    Current: X.Y.Z      (app: n/a)
    Latest:  n/a         (app: n/a)   ! upstream unreachable
```

### When upstream has withdrawn the chart

```
test/Chart.yaml
  <chart-name> (https://<org>.github.io/<helm-repo>)
    Current: X.Y.Z      (app: n/a)
    Latest:  n/a         (app: n/a)   x withdrawn from upstream index
    ⚠️  RETIRED — upstream index no longer lists this chart
```

Brief prints `[RETIRED|DEPRECATED]`; JSON prints `"status": "retired"` with
`"deprecated": true`. See *`status: retired`* below for what it takes to earn that word.

## Exit Codes

| Code | Meaning |
|---|---|
| 0 | All dependencies up to date (or ahead of upstream — see below) |
| 1 | Error (no Chart.yaml found, invalid args), or an upstream that could not be queried (`status: unreachable`): a newer version may exist, so this is never "up to date". The highest applicable code wins |
| 10 | Patch or minor upgrade available |
| 20 | Major upgrade available |
| 30 | At least one dependency chart is deprecated upstream, or withdrawn from it (`retired`) |

### `status: ahead` — deployed is newer than upstream

Versions are compared **numerically with direction**, so a deployed version higher than the
newest one upstream reports `ahead` (`v deployed is ahead of upstream` /
`AHEAD-OF-UPSTREAM`) rather than being flattened into "up to date". It contributes no exit
code, because it is not an upgrade.

It usually means upstream yanked or re-tagged a release, which is worth surfacing. Before
this, components were compared as **strings** for inequality only: `3.4.10` vs `3.4.7`
returned `patch` in *both* directions, so the delta class could not tell an upgrade from a
downgrade — every label and exit code derives from that comparison.

### `status: retired` — upstream withdrew the chart

`unreachable` used to cover two unrelated facts: *we could not ask* and *we asked and the
chart is gone*. The second is now `retired`, with `deprecated: true` and exit code 30 — the
same consequence the platform gives a retired upstream, so the two layers speak one
vocabulary and `status` is what keeps the origins apart.

It is claimed only when all four hold, and every other case stays `unreachable`:

| Condition | Why |
|---|---|
| the dependency's `repository:` is `http(s)://` | an OCI registry serves no index to read absence from |
| `--git-url` was **not** passed | a git arm that was attempted and stayed silent is not evidence |
| a fresh index fetch from the dependency's own `repository:` **succeeded** | see below — this is the whole difficulty |
| that index lists ≥1 other chart, and not this one | proves a *served, parsed* index rather than an empty or absent one; read with `--devel` — see below |

The index is re-fetched deliberately rather than trusting the shared helper. `ensure_helm_repo`
returns 0 both when the 10-minute TTL skipped the refresh and when the refresh *failed*, so
its success means "we have an index", never "upstream answered". Building `retired` on it
would report a chart as withdrawn whenever its repo is merely down.

The probe is `helm repo add <alias> <repository> --force-update`, not `helm repo update
<alias>`. The alias `__vc_<chart>` is global, shared across every scan on the machine and
never removed, so on the one path where `ensure_helm_repo` failed to re-point it at a
CHANGED url it still resolves to the OLD one — and an update there proves that a *different*
repository answered, which is how a merely-unreachable host would report `retired`. The add
downloads the index from the dependency's own `repository:` and re-binds the alias to it in
the same call, so what the probe proves and what the table claims are the same fact. The
extra round trip runs only on the absence path — once per *absent* chart, never on a chart
that resolved.

The listing is read with `--devel`. `helm search repo` omits a chart whose index entries are
*all* pre-release, so without the flag the existence test cannot see such a chart and would
report a chart upstream is actively publishing as `retired` — while the same run reads that
chart's `appVersion` out of that same index, because a `--version <explicit>` query does see
pre-releases. Only the *existence* test takes the flag. The latest-upgrade-target query stays
stable-only on purpose, the same rule the git-tag arm states.
The flag cuts both ways and both are right: a prerelease-only chart stops looking withdrawn,
and a prerelease-only *sibling* now counts toward the row above, so a genuinely absent
dependency in an index of nothing but prereleases reports `retired` where the empty listing
used to read as an unanswered index and report `unreachable`.

The listing is read **name fields only** — a `grep -o` for each `"name": "…"` in helm's JSON,
never a split of that JSON into per-chart objects. Splitting it is done with `tr` and `sed`,
which have no idea what a string is: `tr` splits on `{` alone, so a `{` anywhere in a chart's
`description` ends a fragment early, the half carrying the name is discarded, and the chart
reads as absent from an index that plainly lists it — `retired`, `deprecated: true`, exit 30,
for a chart nobody withdrew. A lone `}` is harmless: it splits nothing, and the extra
fragment it can keep carries no `"name":` token to match. A `"name":` token cannot occur
inside a JSON *value*, because an embedded quote is escaped `\"`, so the name scan is immune
to any description content: braces, quotes, newlines, even a whole fake entry written out
longhand. The match against the dependency is then exact and whole-line (`grep -qxF`), which
is also what keeps a substring sibling — `target-extras` for `target` — from reading as the
chart itself.

**Not covered:** a 404 or unparseable index, and OCI absence of any cause, both still report
`unreachable`. Distinguishing those needs helm's stderr, which every query here discards.
The *latest version* query (`query_helm_repo`) does still split objects with `tr`/`sed` and
still has that blind spot; there it can only ever produce an empty answer and therefore
`unreachable`, so it under-reports rather than over-reports, and it predates this change.

## Agent Behavior on Deprecation (Exit Code 30)

When the script exits with code **30**, the agent **MUST** prominently warn the user that one or more charts are deprecated — or, when `status` is `retired`, that upstream has withdrawn them. Do not bury this in a version table — surface it as a top-level finding.

Recommended actions:
1. Present the deprecation warning prominently before the version report
2. Suggest the user run `@helm-scout` with `--check-deprecated` for successor discovery
3. If a profile exists for the deprecated chart, note that `chart.deprecated` should be reviewed

## What Counts as a Wrapper Chart

Any `Chart.yaml` with a `dependencies:` block where at least one dependency has a `repository:` field. This covers:

- **Thin wrappers** (just `Chart.yaml` + values override, pulling from OCI/repo)
- **Vendored charts** with external sub-chart dependencies

The script excludes `charts/` subdirectories (fetched dependency tarballs) to avoid false positives.

## Supported Repository Types

| Repository format | Resolution method |
|---|---|
| `oci://...` | `helm show chart <oci-url>/<name>` |
| `https://...` | `helm repo add` + `helm search repo` |

Both methods return the latest version when queried without `--version`, and a specific version's metadata when queried with `--version`.

## Network Behavior

The script queries upstream registries with a 15-second timeout per query. If a query fails (network unreachable, timeout, auth error), it reports `n/a` for that dependency and continues with the next. It never blocks indefinitely.
