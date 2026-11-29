// helm-chart-diff's CRD Detection reaches crd-delivery.sh on both runtimes.
import { test } from "node:test";
import assert from "node:assert/strict";
import { src } from "./contracts.mjs";

// The script is only reached through the skill's CRD Detection, on both runtimes.
test("CRD Detection calls crd-delivery.sh on both runtimes", () => {
  const heading = "#### CRD Detection";
  for (const rt of [".claude", ".github"]) {
    const skill = src(`${rt}/skills/helm-chart-diff/SKILL.md`);
    const start = skill.indexOf(heading);
    assert.ok(start >= 0, `${rt} helm-chart-diff SKILL.md has no CRD Detection section`);
    let section = skill.slice(start);
    const end = section.slice(heading.length).indexOf("\n### ");
    if (end >= 0) section = section.slice(0, heading.length + end);
    assert.ok(section.includes("scripts/crd-delivery.sh"), `${rt} CRD Detection no longer calls crd-delivery.sh — root crds/ goes unexamined again`);
    assert.ok(section.includes("data.crd_changes"), `${rt} CRD Detection no longer says where its rows are recorded`);
  }
});
