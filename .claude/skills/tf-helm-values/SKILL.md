---
name: tf-helm-values
description: Produce the values file a Terraform/OpenTofu helm_release will read at a new chart version — fork the shared values file to <name>-<chartVersion>.yaml instead of editing it in place, migrate the fork against the target chart, validate it with helm template, and grade comment handling. Use when: terraform values file, fork values per version, tfvars values upgrade, shared values file across environments, emit a values file terraform consumes.
---

# Skill: tf-helm-values

## Purpose

A tfvars app entry names its values file by **file name** in one directory every env shares
(`values = "traefik-values.yaml"`). Editing that file upgrades every env that reads it, prod
included, on each env's next `tofu apply`. This skill therefore never edits an existing values
file. It **forks** the file to `<stem>-<chartVersion>.yaml`, migrates only the fork, and hands
the fork's name to `tf-helm-bump`, which points one env at it.

Everything is written under `upgrade/tf/<profile>/<env>/tree/`, a scratch copy that uses the
IaC repo's own relative paths. The IaC checkout is only ever read.

## Inputs

| Input | Source |
| --- | --- |
| `IAC_REPO` | IaC profile (`iac.repo`) |
| `VALUES_DIR` | the env's `valuesDir` in `inventory.json`; stop and report when it is empty |
| env, app, deployed `CHART`/`VERSION`/`REPOSITORY`/`VALUES` | `tf-helm-inventory` (`inventory.json`) |
| `TARGET` chart version | task prompt, or the user's pick from `tf-helm-inventory` Step 4 |

## Step 1 — Decide: fork, reuse, or nothing

```bash
FORK=$(bash .claude/skills/shared/tfcheck.sh fork-name --from "$VALUES" --version "$TARGET")
```

The name is `<stem>-<chartVersion>.<ext>`, where `<stem>` drops any `-<version>` suffix an
earlier fork added: `traefik-values.yaml` → `traefik-values-41.0.0.yaml`, and
`traefik-values-41.0.0.yaml` → `traefik-values-42.0.0.yaml`. Never build the name by hand. Then:

- **The app has no `values` entry** → there is nothing to fork. Skip to `tf-helm-bump` with a
  version-only edit.
- **`$IAC_REPO/$VALUES_DIR/$FORK` already exists** → another env has already moved to this
  version. **Reuse it.** Point this env at the existing file, create no file, and say so in the
  report together with the envs that already read it. A second, different fork for the same
  version would split one version's configuration in two.
- **Otherwise** → fork (Step 2).

## Step 2 — Fork into the scratch tree

```bash
WORK="upgrade/tf/$PROFILE/$ENV/tree"
mkdir -p "$WORK/$VALUES_DIR"
cp "$IAC_REPO/$VALUES_DIR/$VALUES" "$WORK/$VALUES_DIR/$VALUES"
bash .claude/skills/shared/tfcheck.sh fork-values \
  --values-dir "$WORK/$VALUES_DIR" --from "$VALUES" --version "$TARGET" --json
```

`fork-values` creates the file with `O_EXCL`, so it never overwrites. Exit `4` means the name is
taken or invalid. Report it and do not delete anything to make room.

## Step 3 — Migrate the fork

The fork is a values file for the **upstream chart itself**. There is no wrapper chart, so keys
are root-relative, the same as for a fat chart.

1. Extract both chart versions into `upgrade/`:
   `helm pull "$CHART" --repo "$REPOSITORY" --version <v> --untar --untardir upgrade/tf/$PROFILE/charts/<v>`
   for `$VERSION` and `$TARGET`.
2. Diff them with `helm-chart-diff` (Steps 1–4). The old side is the extracted `$VERSION`, not a
   deployed chart dir.
3. Apply the migration to the **fork** with `helm-values-migrate`'s rules (Comment Handling,
   Step 6). The base is the original `$VALUES`, and the output replaces the fork in place.
   Structure stays stable: change only the keys the diff requires.

## Step 4 — Validate and grade

```bash
helm template "$APP" "upgrade/tf/$PROFILE/charts/$TARGET/$CHART" -n "$NAMESPACE" \
  -f "$WORK/$VALUES_DIR/$FORK" > "upgrade/tf/$PROFILE/$ENV/rendered-$TARGET.yaml"
bash .claude/skills/shared/check-comments.sh --produced "$WORK/$VALUES_DIR/$FORK" \
  --base "$IAC_REPO/$VALUES_DIR/$VALUES" --target-version "$TARGET"
```

A `helm template` failure stops the run. `check-comments.sh` exit 4 is blocking, 3 is disclosed
in the report, and 2 means the check did not run. Say so, and never report exit 2 as clean.
Then run `helm-validate` against the extracted target chart with `-f "$WORK/$VALUES_DIR/$FORK"`.

## Output

The fork under `upgrade/tf/<profile>/<env>/tree/<valuesDir>/`, or the name of the reused file,
plus the consumer list of the ORIGINAL file (from `inventory.json`). Those envs stay on the old
file, and the report must name them.
