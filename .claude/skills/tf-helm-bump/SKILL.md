---
name: tf-helm-bump
description: Point ONE environment's Terraform/OpenTofu helm_release at a new chart version — surgically rewrite only the version (and values file name) literals of one app entry in one tfvars file, prove with OpenTofu's own parser that nothing else moved, and emit a git-apply-able patch for the IaC repo. Use when: bump chart version in tfvars, terraform helm upgrade, opentofu helm_release version, repoint values file, tfvars patch, terraform-managed release upgrade.
---

# Skill: tf-helm-bump

## Purpose

The chart version of a Terraform-managed release is a literal in one env's tfvars file:
`version = "40.0.0"`. This skill changes that literal, plus the `values` file name when
`tf-helm-values` forked one, for **one app in one env**. It then packages the change as a
patch that the operator applies to the IaC repo and sends for review. It never runs `tofu plan`
or `apply`, and it never writes inside the IaC checkout.

## Inputs

| Input | Source |
| --- | --- |
| `IAC_REPO`, `APP_LIST_VAR`, `VALUES_DIR` | IaC profile |
| `TFVARS` (repo-relative), `ENV`, `APP` | `tf-helm-inventory` (`envs[].file`) |
| `TARGET` version, `FORK` (optional) | task prompt / `tf-helm-values` |

## Step 1 — Edit a scratch copy, never the checkout

```bash
WORK="upgrade/tf/$PROFILE/$ENV/tree"
mkdir -p "$WORK/$(dirname "$TFVARS")"
cp "$IAC_REPO/$TFVARS" "$WORK/$TFVARS"
bash .claude/skills/shared/tfcheck.sh set-app --file "$WORK/$TFVARS" --var "$APP_LIST_VAR" \
  --app "$APP" --version "$TARGET" ${FORK:+--values "$FORK"} --json > "upgrade/tf/$PROFILE/$ENV/set-app.json"
echo "set-app exit: $?"
```

`set-app` rewrites only the requested literals of the entry whose `name` is `$APP`. It re-parses
the result and refuses (exit 4) if any other field of any app changed. It also refuses when the
literal is a variable or template, when the entry has no `values` to repoint, and when the name
is not a bare `.yaml` file. Report a refusal verbatim. Never hand-edit the tfvars to get around
one.

## Step 2 — Prove nothing else moved

```bash
CHANGES=$(jq '.changes | length' "upgrade/tf/$PROFILE/$ENV/set-app.json")
bash .claude/skills/tf-helm-bump/scripts/fmt-guard.sh \
  --before "$IAC_REPO/$TFVARS" --after "$WORK/$TFVARS" --changes "$CHANGES"
```

This check formats both files through `tofu fmt -` (stdin to stdout, never writing a file). It
requires tofu to parse the edited file, and the formatted versions to differ in exactly
`$CHANGES` lines. The first requirement is an independent parse by tofu itself. The second
catches any edit beyond the literals. A plain `tofu fmt -check` would be wrong here: many real
tfvars files are not fmt-clean (18 in VOCA's IaC repo), so it fails on formatting that was
already there. Exit 2 means the check did not run, and that must never be reported as clean.

## Step 3 — Build the patch

```bash
PATCH="upgrade/tf/$PROFILE/$ENV/$APP-$TARGET.patch"
PATCH_OK=1
set +e
diff -u -L "a/$TFVARS" -L "b/$TFVARS" "$IAC_REPO/$TFVARS" "$WORK/$TFVARS" > "$PATCH"
rc=$?
[ "$rc" -eq 1 ] || { echo "REFUSED: tfvars diff exit $rc (0 = nothing changed, 2 = unreadable)"; PATCH_OK=0; }
if [ -n "${FORK:-}" ] && [ ! -e "$IAC_REPO/$VALUES_DIR/$FORK" ]; then
  if [ ! -r "$WORK/$VALUES_DIR/$FORK" ] || [ ! -s "$WORK/$VALUES_DIR/$FORK" ]; then
    echo "REFUSED: fork $WORK/$VALUES_DIR/$FORK is missing, unreadable or empty"; PATCH_OK=0
  else
    diff -u -L /dev/null -L "b/$VALUES_DIR/$FORK" /dev/null "$WORK/$VALUES_DIR/$FORK" >> "$PATCH"
    rc=$?
    [ "$rc" -eq 1 ] || { echo "REFUSED: fork diff exit $rc"; PATCH_OK=0; }
    grep -qxF "+++ b/$VALUES_DIR/$FORK" "$PATCH" || { echo "REFUSED: patch does not add $VALUES_DIR/$FORK"; PATCH_OK=0; }
  fi
fi
set -e
if [ "$PATCH_OK" -eq 1 ]; then
  git -C "$IAC_REPO" apply --check "$(pwd)/$PATCH" && echo "patch applies cleanly"
else
  rm -f "$PATCH"
fi
```

`diff` exits 1 when the files differ, which is the only acceptable outcome for each hunk, so
its status is checked rather than ignored. Any `REFUSED:` line means there is no patch: report it
verbatim and stop. A patch whose tfvars names a fork the patch does not add applies cleanly and
then fails at the operator's next `tofu apply`, so a missing or empty fork is refused here.

`git apply --check` writes nothing. A patch that does not apply means the checkout moved since
the inventory ran: rerun from `tf-helm-inventory`, never force it.

## Step 4 — Report

- The two (or one) literal changes, from `set-app.json`: file, line, `from → to`.
- Whether the values file was **forked**, **reused** (an existing fork for this version), or
  **unchanged**, plus the envs still reading the original file. They are not upgraded by this
  patch, and the report says so by name.
- The fmt-guard verdict, the `git apply --check` verdict, and the patch path.
- How the operator applies it: `git -C <iac repo> apply <patch>`, review the diff, and push for
  review. The operator commits; nothing here does.
