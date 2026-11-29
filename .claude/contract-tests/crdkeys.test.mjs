// kustomize-pins.sh reads the same bundle-version keys, in the same order, as the discovery sweep.
import { test } from "node:test";
import assert from "node:assert/strict";
import { loadContract, scalar, src } from "./contracts.mjs";

test("kustomize-pins BUNDLE_KEYS match the discovery allowlist", () => {
  const rel = ".claude/skills/kustomize-crd-inspect/scripts/kustomize-pins.sh";
  const line = src(rel).split("\n").find((l) => l.startsWith("BUNDLE_KEYS="));
  assert.ok(line, `${rel}: no BUNDLE_KEYS= line`);
  const got = line.slice("BUNDLE_KEYS=".length).replace(/^"|"$/g, "").split(/\s+/).filter(Boolean).join(" ");
  const want = scalar(loadContract("helmup.json"), "crdBundleVersionKeys");
  assert.equal(got, want, `BUNDLE_KEYS in ${rel} = ${JSON.stringify(got)}, crdBundleVersionKeys = ${JSON.stringify(want)}; keep them equal`);
});
