// The checker wrappers run an installed CLI, forward its exit code, and never build one from a checkout.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { treeRoot } from "./contracts.mjs";

const wrappers = [
  { script: "check-comments.sh", bin: "helmsman-commentcheck", env: "HELMSMAN_COMMENTCHECK", cmd: "commentcheck" },
  { script: "tfcheck.sh", bin: "helmsman-tfcheck", env: "HELMSMAN_TFCHECK", cmd: "tfcheck" },
];

function writeExec(path, body) {
  writeFileSync(path, body);
  chmodSync(path, 0o755);
}

function run(t, w, { override, setup } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "checker-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, "bin");
  mkdirSync(join(dir, "cmd", w.cmd), { recursive: true });
  mkdirSync(bin);
  writeFileSync(join(dir, "go.mod"), "module evil\n");
  writeExec(join(bin, "go"), '#!/bin/sh\necho "$*" >> "$GO_CALLS"\nexit 0\n');
  if (setup) setup(bin);
  const env = { PATH: `${bin}:/usr/bin:/bin`, HOME: dir, TMPDIR: dir, GO_CALLS: join(dir, "go-calls") };
  if (override) env[w.env] = override;
  const r = spawnSync("bash", [join(treeRoot, ".claude", "skills", "shared", w.script), "--json"], { cwd: dir, encoding: "utf8", env });
  assert.equal(r.error, undefined, `${w.script} did not run: ${r.error}`);
  const goCalls = existsSync(env.GO_CALLS) ? readFileSync(env.GO_CALLS, "utf8") : "";
  return { code: r.status, out: r.stdout + r.stderr, goCalls };
}

for (const w of wrappers) {
  test(`${w.script} exits 2 without an installed CLI and never runs go, even in a checkout carrying cmd/${w.cmd}`, (t) => {
    const { code, out, goCalls } = run(t, w);
    assert.equal(goCalls, "", `${w.script} ran go: ${goCalls}`);
    assert.equal(code, 2, out);
    assert.ok(out.includes("on PATH"), out);
  });

  test(`${w.script} runs ${w.bin} from PATH and forwards its exit code`, (t) => {
    const { code, out, goCalls } = run(t, w, { setup: (bin) => writeExec(join(bin, w.bin), "#!/bin/sh\nexit 3\n") });
    assert.equal(goCalls, "");
    assert.equal(code, 3, out);
  });

  test(`${w.script} refuses a non-executable ${w.env} with exit 2`, (t) => {
    const { code, out } = run(t, w, { override: join(tmpdir(), "absent-checker") });
    assert.equal(code, 2, out);
  });
}
