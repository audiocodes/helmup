// CLAUDE.md only imports AGENTS.md, so Claude Code and every AGENTS.md reader get the same rules.
import { test } from "node:test";
import assert from "node:assert/strict";
import { src } from "./contracts.mjs";

test("CLAUDE.md is exactly the AGENTS.md import", () => {
  assert.equal(src("CLAUDE.md"), "@AGENTS.md\n",
    "CLAUDE.md carries text of its own: move it into AGENTS.md, which Codex, Cursor and Copilot read, and leave CLAUDE.md as the one line @AGENTS.md");
  assert.ok(src("AGENTS.md").trim().length > 0, "AGENTS.md is empty, so the import gives Claude Code nothing");
});
