// The upgrade summary's path and sync excludes are stated in every helmup file that writes, reads or spares it.
import { test } from "node:test";
import assert from "node:assert/strict";
import { loadContract, scalar, src } from "./contracts.mjs";

const dir = scalar(loadContract("helmup.json"), "upgradeSummaryDir");

// One path string, `<chartDir>/.helmsman/upgrade.yaml`, is stated in four unrelated places: the
// skill that writes it, the scan that reads it, the agent card that plans the write, and the
// mirror rule that stops a platform write-back deleting it. Nothing links them at run time, and
// three of the four are prose — so any one can be dropped or renamed with every behavioural test
// still green, leaving a feature that half exists and, in the preserved() case, silently deletes
// the operator's copy. These are SOURCE-level substring checks for exactly that.
test("the upgrade summary path is stated everywhere it is used", () => {
  const summaryPath = `${dir}/upgrade.yaml`;
  for (const [rel, why] of [
    [".claude/skills/helm-chart-update/SKILL.md", "the skill no longer tells helm-update-config to write the upgrade summary — nothing else does"],
    [".claude/skills/shared/state-scan.sh", "state-scan no longer reads the summary — the conductor's three-way reconciliation loses its third source"],
    [
      ".claude/agents/helm-update-config.md",
      "the agent card no longer plans the write — guard-deployed-dirs.sh audits against the plan, so an unlisted chartDir mutation is a protocol violation",
    ],
    [".claude/skills/shared/config-schema.yaml", "config-schema.yaml no longer documents the summary's path and field set"],
  ]) {
    assert.ok(src(rel).includes(summaryPath), `${rel} does not mention ${JSON.stringify(summaryPath)} — ${why}`);
  }

  // The two sync paths that would delete it before the mirror ever ran.
  const skill = src(".claude/skills/helm-chart-update/SKILL.md");
  assert.ok(skill.includes(`--exclude=${dir}`), `Step 3a's rsync EXCL no longer excludes ${dir} — an in-place sync deletes the summary it just wrote`);
  assert.ok(
    skill.includes(`${dir}|${dir}/*|*/${dir}|*/${dir}/*`),
    `Step 3a-fallback's keep_path() no longer keeps ${dir} with both arms — the no-rsync arm must match a bare directory as well as its contents, exactly as the rsync arm's basename exclude does`,
  );
});

// Both agent cards restate Step 3a's rsync command verbatim, and the agent executes from the
// card, not from the SKILL it delegates to. A restatement that lists --exclude='.git*' without
// --exclude='.helmsman' is a live deletion of the operator's summary on the next git-sync, with
// every behavioural test green. Counting pairs rather than asserting presence is what catches a
// NEW restatement added beside a correct one.
test("both agent cards restate the .helmsman sync exclude", () => {
  for (const rel of [".claude/agents/helm-update-config.md", ".github/agents/helm-update-config.agent.md"]) {
    const card = src(rel);
    const gits = card.split(`--exclude='.git*'`).length - 1;
    assert.ok(gits > 0, `${rel} no longer restates the git-sync rsync command — the count check below cannot protect it`);
    const got = card.split(`--exclude='${dir}'`).length - 1;
    assert.equal(
      got,
      gits,
      `${rel} restates the git-sync rsync command ${gits} time(s) but excludes ${dir} in only ${got} — a restatement without it makes the sync delete <chartDir>/${dir}/upgrade.yaml`,
    );
  }
});
