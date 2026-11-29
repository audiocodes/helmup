// config-schema.yaml declares the backup strategy the platform writes into every generated profile.
import { test } from "node:test";
import assert from "node:assert/strict";
import { loadContract, scalar, src } from "./contracts.mjs";

// The emitted value must be one the schema actually declares — a value GenerateProfile
// writes that config-schema.yaml's enum does not list would validate against nothing.
test("config-schema.yaml lists the generated backup strategy", () => {
  const strategy = scalar(loadContract("helmup.json"), "generatedBackupStrategy");
  assert.ok(
    src(".claude/skills/shared/config-schema.yaml").includes(strategy),
    `config-schema.yaml's backup.strategy enum no longer lists ${strategy}`,
  );
});
