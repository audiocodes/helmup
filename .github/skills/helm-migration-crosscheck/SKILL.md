---
name: helm-migration-crosscheck
description: Cross-check analyzer breaking-change findings against the migrated values file and profile migration rules. Flags action items that were not addressed by migration. Runs after values migration, before or alongside validation.
---

# Skill: helm-migration-crosscheck

## Purpose

After values migration, verify that every "action required" item from the breaking changes report was actually addressed — either by a migration rule, by content already present in the migrated values file, or flagged for manual action. This catches gaps where the migration system preserved old values verbatim but the upgrade requires new content (e.g., new RBAC policies, new config keys).

## When to Run

Run this skill **after** `helm-values-migrate` and **before** (or alongside) `helm-validate`. It is a read-only analysis step — no files are modified.

## Inputs

| Parameter | Required | Source | Description |
|-----------|----------|--------|-------------|
| Breaking changes report | Yes | `upgrade/reports/` or inline from `@helm-analyzer` | The markdown report containing breaking changes tables |
| Migrated values file | Yes | Output of `helm-values-migrate` | The new values file to verify |
| Profile | Yes | `.claude/profiles/<chart>.yaml` | Migration rules to check coverage |

## Procedure

### Step 1 — Locate the Breaking Changes Report

Search for the most recent report matching the chart in `upgrade/reports/`:

```
upgrade/reports/<chart>-analysis-*.md          # canonical
upgrade/reports/<chart>-breaking-changes-*.md  # legacy
upgrade/reports/<chart>-analyze-*.md           # legacy
```

If no report file exists, check if the analyzer findings were provided inline during this session. If neither exists, **skip the cross-check and warn**: "No breaking changes report found — cross-check skipped. Run @helm-analyzer first for safety."

### Step 2 — Extract Action Items

Parse the breaking changes report and extract every row from tables that has an "Action Required", "Pre-Upgrade Action", or "Action" column. Each action item has:

- **ID or description**: What the breaking change is
- **Action text**: What must be done (the cell content)
- **Hop**: Which version transition introduced it

Ignore rows where the action is "None", "N/A", "No action needed", or similar.

### Step 3 — Classify Each Action Item

For each action item, classify it into one of three categories:

#### Category A: Values-Addressable
Actions that require changes **inside** the values file. Indicators:
- Mentions `values.yaml`, `policy.csv`, `configs.*`, or any Helm values path
- Says "add", "set", "remove", "update" a value/key/line
- References RBAC policies, config map entries, image tags, resource limits

**Verification**: Search the migrated values file for the required content.

#### Category B: Rule-Addressable
Actions that should be handled by a profile migration rule. Indicators:
- Says "remove" a deprecated key
- Says "set" a new default
- Says "rename" a key path

**Verification**: Check `migration.rules` in the profile for a matching rule (by path or description).

#### Category C: External / Manual
Actions that cannot be addressed in the values file. Indicators:
- Mentions `kubectl`, application-specific ConfigMaps (outside Helm values), dashboard, OIDC provider, API clients
- Says "migrate", "check", "verify", "audit" something external
- References application dashboards, alerting rules, CI/CD pipelines

**Verification**: Cannot be automated. Flag for user awareness.

### Step 4 — Cross-Check

For each action item:

1. **Category A** — Search the migrated values file for evidence the action was taken:
   - For "add RBAC policy line X": `grep` for the policy line in the values file
   - For "set key X to value Y": check the YAML path exists with the expected value
   - For "remove key X": confirm the key is absent
   - If **not found** → mark as **UNADDRESSED**

2. **Category B** — Check the profile's `migration.rules`:
   - Look for a rule with a matching `path` or `id` that covers this action
   - If a matching rule exists → mark as **COVERED BY RULE**
   - If no rule exists → check the values file directly (fall back to Category A check)
   - If neither → mark as **UNADDRESSED**

3. **Category C** — Always mark as **MANUAL — verify externally**

4. **Platform runs only** (a helmsman `values-migrate` task) — the push carries only some fix
   shapes into the operator's file: a changed scalar (null included) and a removed key. A fix the
   values file shows but the push does not carry — an added key the chart does not introduce, a
   rewritten list or block, a removal that empties its section, a flow-style or multi-line value —
   is **ADDRESSED (workspace only — not carried)**. Count it as **UNADDRESSED** and list it under
   UNADDRESSED with that label, so the report agrees with the push preview.

### Step 5 — Comment Integrity Check

After classifying action items, perform a comment-awareness pass on the migrated values file:

1. **Removed user-commented keys** — if migration removed a key that had an inline or preceding
   block comment in the base values file, flag it:
   `"User-commented key removed: <path> — comment was: '<comment text>'. Verify intent."`

2. **Stale version references** — scan remaining comments for references to version numbers older
   than the target version or to deprecated behaviors. Flag as potentially stale:
   `"Stale comment at line N: '<comment text>' — references version/behavior superseded by target."`

These are advisory findings presented alongside the main cross-check report. They do not block
the pipeline but should be acknowledged by the user.

### Step 6 — Report

Present findings in this format:

```
=== Migration Cross-Check ===
Report: <report-file>
Values: <values-file>
Profile: <profile-file>

--- Action Items ---

✅ ADDRESSED (N items)
  • [Hop X→Y] <description> — covered by rule '<rule-id>' / found in values at <path>

⚠️  UNADDRESSED (N items)
  • [Hop X→Y] <description>
    Required: <what needs to be done>
    Suggestion: <specific fix — e.g., "Add 'p, role:org-admin, logs, get, */*, allow' to configs.rbac.policy.csv">

📋 MANUAL (N items)
  • [Hop X→Y] <description> — verify externally: <what to check>

💬 COMMENT NOTES (N items)
  • Removed user-commented key: <path> — "<comment text>"
  • Stale comment at line N: "<comment text>" — superseded by target version

--- Summary ---
Total: N action items
Addressed: N | Unaddressed: N | Manual: N
```

If there are **UNADDRESSED** items, the agent must:
1. List them with suggested fixes under `## QUESTIONS` in its final response and set
   `result: blocked`
2. NOT recommend `helm-update-config` in `## NEXT` until they are resolved
3. Never ask-and-wait mid-run — the conductor resolves the items with the user and re-invokes

## Common Patterns

### RBAC Policy Lines
When the report says "add `p, role:X, <resource>, <action>, <scope>, allow` to `policy.csv`":
- The values path is `configs.rbac.policy.csv`
- Search the migrated values file for the exact policy string
- If missing, suggest the exact line to add and its position

### Config Map Key Removal
When the report says "remove `server.rbac.log.enforce.enable`":
- Check for a `remove` rule in the profile targeting `configs.cm."server.rbac.log.enforce.enable"` or equivalent
- Also verify the key is absent from the migrated values file

### New Default Values
When the report says "set X or it will default to Y":
- Check if the path exists in the migrated values file
- If the user's intent is to use the new default, no action needed — but flag it for awareness

### Null Value Audit
When the report mentions Helm null handling (3.17+ or the Helm 4 line):
- Run `grep -n 'null$\|: ~$'` on the migrated values file
- Flag any matches as potential issues

## Error Handling

| Situation | Action |
|-----------|--------|
| No breaking changes report found | Warn and skip — do not block the pipeline |
| Report has no parseable tables | Warn: "Could not parse action items from report — manual review recommended" |
| Ambiguous action item | Classify as MANUAL with a note to review |

## Limitations

- Cannot verify external actions (kubectl, OIDC provider, dashboard changes)
- Cannot parse free-text action descriptions with 100% accuracy — relies on agent judgment
- Does not modify any files — only reports findings
- String-interior changes (e.g., adding lines inside a multi-line YAML scalar) require agent judgment to verify, not just path existence
