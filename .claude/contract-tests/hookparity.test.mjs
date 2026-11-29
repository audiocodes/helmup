// Every runtime without a hook layer restates each guard hook's floor as prose.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync } from "node:fs";
import { join } from "node:path";
import { src, treeRoot } from "./contracts.mjs";

// A hook is a floor only on the runtime that runs it. `.claude/hooks/` is Claude-Code-only and
// deliberately NOT mirrored, so on any runtime without a hook layer the same floor can only exist
// as prose in that runtime's always-on context file — naming the hook, stating the rule, and
// saying the burden has moved to the reader. `.github/copilot-instructions.md` does exactly that
// for guard-cluster-commands.sh, and that convention was the whole answer to "what about a
// runtime with no hooks".
//
// Nothing gated it. A guard could gain a new absolute floor, or a whole new guard could be added,
// and the hookless runtime would silently lose it with `make parity-check`, `make test` and CI all
// green. The hook list is read from DISK rather than hardcoded for precisely that reason: a NEW
// hook must fail here until its prose twin exists. A hardcoded list would only re-assert what
// someone already remembered.
//
// This is a SOURCE-level substring check, the same strength as upgradesummary.test.mjs's
// "the upgrade summary path is stated everywhere it is used", and with the same limit: it proves
// the hook is cited, not that the citation states the rule correctly or still matches the hook.
// It catches the omission, which is the failure that actually happens.
test("every hookless runtime restates the hook floors", () => {
  // Runtime trees that carry agents and skills but no hook layer. A third runtime is one row.
  const hookless = [
    [
      ".github/copilot-instructions.md",
      "the VS Code Copilot tree has no hook layer, so its always-on context file is the only place that floor can live",
    ],
  ];

  // The *-test.sh files exercise the guards; they enforce nothing and compensate for nothing.
  const hooks = readdirSync(join(treeRoot, ".claude", "hooks")).filter((f) => f.endsWith(".sh") && !f.endsWith("-test.sh"));
  assert.ok(hooks.length > 0, "no guard scripts found under .claude/hooks — this gate is looking at the wrong directory and would pass vacuously");

  for (const [rel, why] of hookless) {
    const ctx = src(rel);
    const missing = hooks.filter((hook) => !ctx.includes(hook));
    assert.deepEqual(
      missing,
      [],
      `${rel} never mentions ${missing.join(", ")} — ${why}. Restate that hook's absolute floor there as prose: name the hook, state the rule, say the burden is on the reader`,
    );
  }
});
