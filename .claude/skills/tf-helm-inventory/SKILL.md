---
name: tf-helm-inventory
description: Inventory the Helm releases a Terraform/OpenTofu repo deploys through helm_release — read every tfvars app list (name, chart, version, repository, values file) per environment, map which environments share each values file, flag missing values files, and list newer upstream chart versions. Read-only. Use when: terraform helm, opentofu helm, tofu helm_release, tfvars apps list, which envs use this values file, IaC-managed charts, terraform-managed releases.
---

# Skill: tf-helm-inventory

## Purpose

Answer "what does this IaC repo deploy with Helm, where, at which version, with which values
file, and who else reads that file" from the tfvars files alone. Nothing here runs `tofu`
against state, a backend or a provider: the answer comes from `helmsman-tfcheck inventory`,
which parses the tfvars app list and nothing else.

## Inputs

| Input | Source |
| --- | --- |
| IaC profile | `.claude/profiles/<name>.yaml` with `kind: terraform-iac` (schema: `shared/config-schema.yaml` § iacProfile) |
| Target env / app | the task prompt (optional — without them the whole inventory is the answer) |

## Step 1 — Read the IaC profile

Take `iac.repo`, `iac.tfvarsGlob` (default `tfvars/*/*.tfvars`), `iac.appListVar` (default
`apps`), `iac.valuesDir` (optional fallback) and `iac.identityAttrs` from the profile. `iac.repo` is a local
checkout and is **read-only for every agent** — nothing in this skill or its siblings writes
inside it.

## Step 2 — Run the inventory

```bash
mkdir -p upgrade/tf/"$PROFILE"
bash .claude/skills/shared/tfcheck.sh inventory \
  --root "$IAC_REPO" --glob "$TFVARS_GLOB" --var "$APP_LIST_VAR" \
  ${VALUES_DIR:+--values-dir "$VALUES_DIR"} --json > upgrade/tf/"$PROFILE"/inventory.json
echo "tfcheck exit: $?"
```

Exit codes: `0` ok · `3` at least one tfvars file did not parse (listed under `skipped` with
`error: true` — report each one; never drop it) · `2` did not run. A skipped file with
`error: false` has no app list (a backend config) and is not a finding.

Each env carries `valuesDir`, read from its module's `.tf` files (`valuesDirSource: derived`), else
the fallback (`configured`), else empty with a `valuesDirNote` reason: report it, never guess a path.
A directory that could not be derived is not a missing file.

Only the app list and the attributes named by `--attr` are read. Do **not** `cat` tfvars or
`providers.tf` to "see more": real IaC repos carry credentials in them (VOCA's `providers.tf`
holds a Vault AppRole secret), and anything read may end up in a report.

## Step 3 — Report

For the target env (or every env when none is named) render one table:

| App | Namespace | Chart | Version | Repository | Values file | Shared with |
| --- | --- | --- | --- | --- | --- | --- |

`Shared with` comes from `valuesFiles[].usedBy`, minus the row's own env. Name the envs. Do not
just give a count, because a prod env in that list is the fact the reader needs. A values file
with `exists: false` is a finding: helm would fail on the next apply.

Counts in the report must match an enumerated list in the same report (CLAUDE.md envelope rule).

## Step 4 — Newer upstream versions (only when a target app is named)

Add the app's repository under a throwaway alias and list its chart's versions. Filter on each
entry's own `name`, because `helm search repo` is a fuzzy keyword index:

```bash
ALIAS="tfinv-$(printf '%s' "$REPOSITORY" | cksum | cut -d' ' -f1)"
helm repo add "$ALIAS" "$REPOSITORY" --force-update >/dev/null
helm search repo "$ALIAS/$CHART" --versions -o json \
  | jq -r --arg n "$ALIAS/$CHART" '.[] | select(.name == $n) | "\(.version)\t\(.app_version)"'
```

List every version above the deployed one. Do not shorten the list. Pre-releases are hidden
unless `--devel` is passed, so say whether it was passed. An `oci://` repository has no index.
Say so and ask for the target version rather than guessing one.

## Output

`upgrade/tf/<profile>/inventory.json` (the raw tfcheck JSON) and the report table.
