---
name: helm-chart-extract
description: Extract an upstream Helm chart from a helm repository (preferred) or git repository at a specific tag. Copies chart to an upgrade directory, verifies integrity, and builds dependencies. Works with any Helm chart.
---

# Skill: helm-chart-extract

## Purpose

Extract an upstream Helm chart using `helm pull` (preferred) or from a local git repository clone at a specific tag. This is a **write** skill — it creates a new directory under the extraction dir containing the chart files. It never modifies deployed chart directories or any existing files.

## Configuration

Before running this skill, the agent must read the active profile from `.claude/profiles/<chart>.yaml` to obtain:

| Profile Field              | Maps To Flag           | Description                                          |
| -------------------------- | ---------------------- | ---------------------------------------------------- |
| `upstream.helmRepoUrl`     | `--helm-repo`          | Helm repository URL (**preferred** for extraction)   |
| `upstream.helmRepoName`    | `--helm-repo-name`     | Helm repo alias (optional, auto-generated if omitted)|
| `chart.name`               | `--chart-name`         | Chart name (for helm pull and destination dir naming) |
| `upstream.localClone`      | `--repo-path`          | Local clone path (git fallback)                      |
| `upstream.chartSubpath`    | `--chart-dir-in-repo`  | Path to chart dir inside the git repo (git only). Optional: when omitted the script tries the repo root, then `charts/<chart-name>`, and refuses (exit 3) if neither *names* the chart. Supplying it — `.` included — skips the probe entirely |
| `upstream.chartYamlPath`   | (used for integrity)   | Path to Chart.yaml inside the git repo (git only)    |
| `extraction.dir`           | `--output-dir`         | Parent directory for extracted charts                |

**Source preference**: When the profile has `helmRepoUrl`, always pass `--helm-repo` and `--chart-name`. The script uses `helm pull` first and falls back to git checkout automatically.

## Inputs

| Parameter            | Required | Default              | Description                                              |
| -------------------- | -------- | -------------------- | -------------------------------------------------------- |
| `--chart-version`    | Yes      | --                   | Chart version for naming (e.g., `9.3.5`)                 |
| `--chart-name`       | No       | `chart`              | Chart name for destination dir and helm pull (e.g., `<chart-name>`) |
| `--helm-repo`        | No       | --                   | Helm repository URL (**preferred** for extraction)       |
| `--helm-repo-name`   | No       | auto-generated       | Helm repo alias for `helm repo add`. An existing alias that points elsewhere is never re-bound (only helmup's own `_helm-upgrade-*` aliases are): the helm-repo path then fails over to git mode |
| `--tag`              | No       | --                   | Git tag to checkout (required for git mode)              |
| `--chart-dir-in-repo`| No      | `.`                  | Path to chart directory inside the git repo (git only). When **omitted** (or passed empty, which means "resolve it" — matching the Go side and the API's blank-to-NULL normalization), the repo root is tried first, then `charts/<chart-name>`; the fallback needs `--chart-name`, and a candidate matches only when its `Chart.yaml` `name:` equals it — at **both** paths, since `charts/<chart-name>` is a directory name and need not equal the name the chart inside declares. Neither matching is **exit 3**, never a silent fall back to the root — a root chart of another name is the monorepo-umbrella case, and nothing downstream compares names (`verify_integrity` reads `version:` only). A DECLARED subpath is used verbatim and never second-guessed, **including an explicit `.`**: that is a statement that the chart is at the repo root, not the absence of one. This is `internal/chartloc.Locate`'s rule; the two runtimes must agree |
| `--repo-path`        | No       | `./upgrade/repo`     | Path to the local git clone (git fallback)               |
| `--output-dir`       | No       | `./upgrade`          | Parent directory for the extracted chart                  |
| `--force`            | No       | `false`              | Overwrite destination if it already exists                |
| `--skip-deps`        | No       | `false`              | Skip `helm dependency build`                             |

These values typically come from the output of the `helm-chart-discover` skill (`TAG`, `CHART_VERSION`) and the profile config.

## Prerequisites

- `helm` CLI available on PATH (for helm-repo mode and dependency resolution).
- Git CLI available on PATH (for git fallback mode).
- For helm-repo mode: the chart must be published to a Helm repository.
- For git mode: the upstream repository must already be cloned (use `helm-chart-discover` with `--clone-repo` first).

## Security

**Write — scoped to extraction dir only.** Creates `<output-dir>/<chart-name>-<CHART_VERSION>/`. Never modifies deployed chart directories, configuration files, or any existing directories.

## Workflow

### Using the Script

A standalone script is provided at `.claude/skills/helm-chart-extract/scripts/extract.sh`. Run it from the workspace root:

```bash
# Helm-repo extraction (preferred — no git clone needed)
bash .claude/skills/helm-chart-extract/scripts/extract.sh \
  --chart-version X.Y.Z \
  --chart-name <chart-name> \
  --helm-repo https://<org>.github.io/<helm-repo>

# Git extraction (fallback, after running discover to get TAG and CHART_VERSION)
bash .claude/skills/helm-chart-extract/scripts/extract.sh \
  --tag <chart-name>-X.Y.Z \
  --chart-version X.Y.Z \
  --chart-name <chart-name> \
  --chart-dir-in-repo charts/<chart-name> \
  --repo-path ./upgrade/<helm-repo>

# Force overwrite if destination exists
bash .claude/skills/helm-chart-extract/scripts/extract.sh \
  --tag <chart-name>-X.Y.Z \
  --chart-version X.Y.Z \
  --chart-name <chart-name> \
  --chart-dir-in-repo charts/<chart-name> \
  --repo-path ./upgrade/<helm-repo> \
  --force

# Skip helm dependency build
bash .claude/skills/helm-chart-extract/scripts/extract.sh \
  --tag <chart-name>-X.Y.Z \
  --chart-version X.Y.Z \
  --chart-name <chart-name> \
  --chart-dir-in-repo charts/<chart-name> \
  --repo-path ./upgrade/<helm-repo> \
  --skip-deps

# Custom output directory (use a workspace-relative path, never /tmp)
bash .claude/skills/helm-chart-extract/scripts/extract.sh \
  --tag <chart-name>-X.Y.Z \
  --chart-version X.Y.Z \
  --chart-name <chart-name> \
  --chart-dir-in-repo charts/<chart-name> \
  --repo-path ./upgrade/<helm-repo> \
  --output-dir ./upgrade/extracted
```

### Manual Steps (if not using the script)

#### Step 1 -- Check if Destination Exists

```bash
CHART_NAME="<chart-name>"
CHART_VERSION="X.Y.Z"
DEST="./upgrade/${CHART_NAME}-${CHART_VERSION}"

if [ -d "$DEST" ]; then
  echo "Chart folder already exists at ${DEST}."
  echo "Remove it to re-extract, or reuse the existing one."
  exit 0
fi
```

#### Step 2 -- Checkout the Tag

```bash
TAG="<chart-name>-X.Y.Z"
REPO_PATH="./upgrade/<helm-repo>"

git -C "$REPO_PATH" checkout "$TAG"
```

#### Step 3 -- Copy the Chart

```bash
CHART_DIR_IN_REPO="charts/<chart-name>"
cp -r "${REPO_PATH}/${CHART_DIR_IN_REPO}" "$DEST"
echo "Chart extracted to: ${DEST}"
```

#### Step 4 -- Build Dependencies

```bash
helm dependency build "$DEST"
```

#### Step 5 -- Verify Integrity

Check that the extracted `Chart.yaml` matches expectations:

```bash
grep -E '^(version|appVersion):' "${DEST}/Chart.yaml"
```

Verify essential files exist:

```bash
ls "${DEST}/Chart.yaml" "${DEST}/values.yaml" "${DEST}/templates/"
```

### What the Script Does Differently

The `extract.sh` script enhances the manual steps with:

1. **`--force` flag** -- removes the destination directory before extraction if it already exists, with user awareness.
2. **Integrity verification** -- after copying, reads the extracted `Chart.yaml` and compares the `version` field against the expected `--chart-version` argument and the version stored at the git tag. Fails fast if there's a mismatch.
3. **Automatic `helm dependency build`** -- if `helm` is available, builds chart dependencies. If `helm` is not installed, prints a warning with instructions instead of failing.
4. **Essential file checks** -- verifies `Chart.yaml`, `values.yaml`, and `templates/` all exist in the extracted chart.

## Outputs

| Variable               | Example                    | Description                           |
| ---------------------- | -------------------------- | ------------------------------------- |
| `EXTRACTED_CHART_PATH` | `./upgrade/<chart-name>-X.Y.Z`  | Path to the extracted chart directory |

The extracted directory contains the full upstream chart with all templates, values, and dependencies.

## Error Handling

| Exit Code | Situation                              | Action                                                            |
| --------- | -------------------------------------- | ----------------------------------------------------------------- |
| 1         | Invalid or missing arguments           | Show usage and exit                                               |
| 2         | Repository not found or checkout failed| Verify repo path; re-clone if needed                              |
| 3         | Chart directory not found in repo      | With no `--chart-dir-in-repo`: neither the repo root nor `charts/<chart-name>` holds a `Chart.yaml` naming this chart. The message names both paths and any wrong name found — pass `--chart-dir-in-repo` |
| 4         | Destination already exists and is not a reusable extraction (wrong version or chart name, or `Chart.yaml`, `values.yaml` or `templates/` missing) | Use `--force` to overwrite or remove manually. A complete extraction of the same chart and version is reused with exit 0 |
| 5         | Integrity verification failed (version or chart name mismatch, missing files, or a git tag without `Chart.yaml` at the chart path) | Remove the extracted directory and retry                           |
