// The read-only guard refuses exactly the agents Invariant #3 names, and its behaviour suite passes.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { join } from "node:path";
import { guardSet, src, treeRoot } from "./contracts.mjs";

const readOnlyGuard = "guard-read-only-agents.sh";

function invariantThreeAgents(rel, name) {
  const text = src(rel);
  const anchor = "3. **Read-only agents stay read-only**";
  const start = text.indexOf(anchor);
  if (start < 0) throw new Error(`${rel} has no ${JSON.stringify(anchor)} paragraph`);
  const clause = text.slice(start);
  const end = clause.indexOf("never create");
  if (end < 0) throw new Error(`${rel}: Invariant #3 no longer says "never create"`);
  return [...clause.slice(0, end).matchAll(name)].map((m) => m[1]).sort();
}

test("the read-only guard covers exactly Invariant #3", () => {
  const hook = guardSet("RO_AGENTS");
  const backticked = /`(helm-[a-z0-9-]+)`/g;
  for (const [rel, name] of [
    ["AGENTS.md", backticked],
    ["docs/agent-context.md", backticked],
    [".github/copilot-instructions.md", /@(helm-[a-z0-9-]+)/g],
  ]) {
    const prose = invariantThreeAgents(rel, name);
    assert.deepEqual(
      prose,
      hook,
      `${rel} Invariant #3 names ${prose} but ${readOnlyGuard} RO_AGENTS is ${hook}; an agent the prose calls read-only must be refused by the hook, and only those`,
    );
  }
});

test("the read-only guard suite passes", (t) => {
  for (const bin of ["bash", "jq"]) {
    if (spawnSync("sh", ["-c", `command -v ${bin}`]).status !== 0) {
      t.skip(`${bin} not on PATH; guard-read-only-agents-test.sh needs it, so the hook's behaviour is unverified here`);
      return;
    }
  }
  const r = spawnSync("bash", [join(treeRoot, ".claude", "hooks", "guard-read-only-agents-test.sh")], { cwd: treeRoot, encoding: "utf8" });
  const out = (r.stdout ?? "") + (r.stderr ?? "");
  assert.equal(r.error, undefined, `guard-read-only-agents-test.sh did not run: ${r.error}`);
  assert.equal(r.status, 0, `guard-read-only-agents-test.sh failed:\n${out}`);
  if (out.includes("SKIP:")) t.skip(`suite skipped itself: ${out.trim()}`);
});
