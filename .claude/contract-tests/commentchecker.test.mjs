// The agent cards permit the comment checker their skills run.
import { test } from "node:test";
import assert from "node:assert/strict";
import { src } from "./contracts.mjs";

// The agent executes from its card's Allowed Commands list, so a checker missing there is not run.
test("cards list the comment checker their skills run", () => {
  for (const [rel, want] of [
    [".claude/agents/helm-prepare.md", ".claude/skills/shared/check-comments.sh"],
    [".claude/agents/helm-feature-review.md", ".claude/skills/shared/check-comments.sh"],
    [".github/agents/helm-prepare.agent.md", ".github/skills/shared/check-comments.sh"],
    [".github/agents/helm-feature-review.agent.md", ".github/skills/shared/check-comments.sh"],
  ]) {
    const card = src(rel);
    const heading = "\n## Allowed Commands\n";
    const i = card.indexOf(heading);
    assert.ok(i >= 0, `${rel} has no ## Allowed Commands section — the enumeration this test protects is gone`);
    let region = card.slice(i + heading.length);
    const j = region.indexOf("\n## ");
    if (j >= 0) region = region.slice(0, j);
    assert.ok(
      region.includes(want),
      `${rel} does not name ${want} in ## Allowed Commands — the skill calls it, so the agent reads a command it was never told it may run`,
    );
  }
});
