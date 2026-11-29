// The agent cards, hooks and skills agree with the kinds and schemas the backend dispatches against.
import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { guardSet, loadContract, loadSchema, src, treeRoot, vocab } from "./contracts.mjs";

const c = loadContract("helmup.json");

function agentForKind() {
  const m = c.maps?.agentForKind;
  if (!m || Object.keys(m).length < 5) throw new Error("contract agentForKind is missing or truncated");
  return m;
}

test("every agent a kind maps to exists on both runtimes", () => {
  const missing = [];
  for (const [kind, agent] of Object.entries(agentForKind())) {
    for (const rel of [`.claude/agents/${agent}.md`, `.github/agents/${agent}.agent.md`]) {
      if (!existsSync(join(treeRoot, rel))) missing.push(`${kind} -> ${rel}`);
    }
  }
  assert.deepEqual(missing, []);
});

test("the read-only guard keys on exactly the executor's read-only kinds", () => {
  const hook = guardSet("RO_KINDS");
  assert.deepEqual(hook, [...vocab(c, "readOnlyKinds", 2).values].sort(), "RO_KINDS differs from runner.ts READ_ONLY_KINDS");
  const agents = new Set(guardSet("RO_AGENTS"));
  const mapped = Object.entries(agentForKind()).filter(([, a]) => agents.has(a)).map(([k]) => k).sort();
  assert.deepEqual(mapped, hook, "the kinds mapped to RO_AGENTS differ from RO_KINDS");
});

test("config-schema.yaml names every repoType", () => {
  const schema = src(".claude/skills/shared/config-schema.yaml");
  assert.deepEqual(vocab(c, "repoTypes", 2).values.filter((rt) => !schema.includes(rt)), []);
});

test("crd-delivery.sh emits exactly chart-diff's crd_changes enums", () => {
  const item = loadSchema("chart-diff.json").properties?.data?.properties?.crd_changes?.items;
  if (!item?.properties) throw new Error("schemas/chart-diff.json has no data.crd_changes[] item");
  const script = src(".claude/skills/helm-chart-diff/scripts/crd-delivery.sh");
  for (const [variable, property] of [["change", "change"], ["delivery", "delivery"], ["applies", "applies_on_helm_upgrade"]]) {
    const allowed = item.properties[property]?.enum;
    if (!Array.isArray(allowed) || allowed.length === 0) throw new Error(`crd_changes.${property} has no enum`);
    const emitted = [...script.matchAll(new RegExp(`\\b${variable}="([^"$]*)"`, "gm"))].map((m) => m[1]);
    assert.ok(emitted.length > 0, `crd-delivery.sh assigns no literal to ${variable}`);
    assert.deepEqual([...new Set(emitted)].sort(), [...allowed].sort(), `crd-delivery.sh ${variable} vs crd_changes.${property}`);
  }
});
