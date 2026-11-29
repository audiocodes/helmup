// version-check.sh under HELMUP_STANDALONE scans the caller's project, not the tree the script lives in.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { treeRoot } from "./contracts.mjs";

const script = join(treeRoot, ".claude", "skills", "helm-version-check", "scripts", "version-check.sh");

test("standalone version-check scans the working directory", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "version-check-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, "wrap"));
  writeFileSync(
    join(dir, "wrap", "Chart.yaml"),
    "apiVersion: v2\nname: wrap\nversion: 0.1.0\ndependencies:\n  - name: zzz-nochart\n    version: 1.0.0\n    repository: file://./nowhere\n",
  );
  const r = spawnSync("bash", [script], { cwd: dir, encoding: "utf8", env: { ...process.env, HOME: dir, HELMUP_STANDALONE: "1" } });
  const out = r.stdout + r.stderr;
  assert.ok(out.includes("wrap/Chart.yaml"), `the caller's chart was not scanned:\n${out}`);
  const scanned = out.split("\n").filter((l) => l.endsWith("Chart.yaml"));
  assert.deepEqual(scanned, ["wrap/Chart.yaml"], `scanned more than the caller's project:\n${out}`);
});
