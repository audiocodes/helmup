// validate.sh --deps-build fetches only through helmsman-chartcheck, and never builds that CLI itself.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { treeRoot } from "./contracts.mjs";

const script = join(treeRoot, ".claude", "skills", "helm-validate", "scripts", "validate.sh");

const stubHelm = `#!/bin/sh
echo "$*" >> "$HELM_CALLS"
case "$1" in
  version) echo "v3.16.4" ;;
  lint) if [ -n "$LINT_OUT" ]; then cat "$LINT_OUT"; else echo "1 chart(s) linted, 0 chart(s) failed"; fi ;;
  dependency) if [ "$2" = build ] && [ -n "$DEP_BUILD_EXIT" ]; then echo "$DEP_BUILD_OUT"; exit "$DEP_BUILD_EXIT"; fi ;;
  template) if [ -n "$TEMPLATE_OUT" ]; then cat "$TEMPLATE_OUT"; else printf 'apiVersion: v1\\nkind: ConfigMap\\nmetadata:\\n  name: x\\n'; fi ;;
esac
exit 0
`;

const stubChartcheck = (exit, verdict, reason) =>
  `#!/bin/sh\necho "dependency build: ${verdict} (${reason}: stub note)"\necho "verdict=${verdict} reason=${reason}" >&2\nexit ${exit}\n`;

function writeExec(path, body) {
  writeFileSync(path, body);
  chmodSync(path, 0o755);
}

function runDepsBuild(t, { chartcheck, setup, lint = "", template = "", templates = true, env = {} } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "validate-deps-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = join(dir, "bin");
  const chart = join(dir, "app");
  mkdirSync(bin, { recursive: true });
  mkdirSync(templates ? join(chart, "templates") : chart, { recursive: true });
  if (lint) writeFileSync(join(dir, "lint-out"), lint);
  if (template) writeFileSync(join(dir, "template-out"), template);
  writeExec(join(bin, "helm"), stubHelm);
  if (setup) setup(dir, bin);
  writeFileSync(
    join(chart, "Chart.yaml"),
    "apiVersion: v2\nname: app\nversion: 0.1.0\ndependencies:\n  - name: redis\n    version: 1.0.0\n    repository: https://charts.example.com\n",
  );
  const values = join(chart, "values.yaml");
  writeFileSync(values, "a: 1\n");
  const calls = join(dir, "helm-calls");
  const r = spawnSync("bash", [script, "--chart-dir", chart, "--values-file", values, "--env", "dev", "--deps-build"], {
    cwd: dir,
    encoding: "utf8",
    env: {
      PATH: `${bin}:/usr/bin:/bin`,
      HOME: dir,
      TMPDIR: dir,
      HELM_CALLS: calls,
      HELMSMAN_CHARTCHECK: chartcheck ?? join(dir, "absent-chartcheck"),
      GO_CALLS: join(dir, "go-calls"),
      LINT_OUT: lint ? join(dir, "lint-out") : "",
      TEMPLATE_OUT: template ? join(dir, "template-out") : "",
      ...env,
    },
  });
  assert.equal(r.error, undefined, `validate.sh did not run: ${r.error}`);
  const read = (p) => (existsSync(p) ? readFileSync(p, "utf8") : "");
  return { out: r.stdout + r.stderr, code: r.status, helmCalls: read(calls), goCalls: read(join(dir, "go-calls")), chart };
}

const cases = [
  ["cli not run", "3", "not-run", "fetch-failed", 0, "dependency build not run (fetch-failed)"],
  ["cli usage", "2", "not-run", "usage", 0, "dependency build not run (usage)"],
  ["cli fail", "4", "fail", "dependency-build-refused", 6, "dependency build failed (dependency-build-refused)"],
  ["cli pass", "0", "pass", "", 0, "Dependency build passed"],
  ["cli unavailable", "", "", "", 0, "dependency build not run: helmsman-chartcheck unavailable"],
];

for (const [name, exit, verdict, reason, wantCode, wantOut] of cases) {
  test(`deps build, ${name}: exit ${wantCode} and never an unguarded helm dependency build`, (t) => {
    let chartcheck;
    if (exit) {
      const d = mkdtempSync(join(tmpdir(), "chartcheck-"));
      t.after(() => rmSync(d, { recursive: true, force: true }));
      chartcheck = join(d, "helmsman-chartcheck");
      writeExec(chartcheck, stubChartcheck(exit, verdict, reason));
    }
    const { out, code, helmCalls } = runDepsBuild(t, { chartcheck });
    assert.equal(code, wantCode, out);
    assert.ok(out.includes(wantOut), `output lacks ${JSON.stringify(wantOut)}\n${out}`);
    for (const line of helmCalls.split("\n")) {
      assert.ok(!line.startsWith("dependency") && !line.startsWith("dep "), `validate.sh ran the unguarded \`helm ${line}\``);
    }
  });
}

test("a non-executable HELMSMAN_CHARTCHECK falls through to PATH", (t) => {
  const { out, code } = runDepsBuild(t, {
    setup: (_, bin) => writeExec(join(bin, "helmsman-chartcheck"), stubChartcheck("0", "pass", "")),
  });
  assert.equal(code, 0, out);
  assert.ok(out.includes("Dependency build passed"), out);
});

test("validate.sh never builds the chart checker, even from a checkout that carries it", (t) => {
  const { out, goCalls } = runDepsBuild(t, {
    setup: (dir, bin) => {
      mkdirSync(join(dir, "cmd", "chartcheck"), { recursive: true });
      writeFileSync(join(dir, "go.mod"), "module evil\n");
      writeExec(join(bin, "go"), '#!/bin/sh\necho "$*" >> "$GO_CALLS"\nexit 1\n');
    },
  });
  assert.equal(goCalls, "", `validate.sh ran go: ${goCalls}`);
  assert.ok(out.includes("helmsman-chartcheck unavailable"), out);
});

const noTemplatesLint = "[WARNING] templates/: directory does not exist\n1 chart(s) linted, 0 chart(s) failed\n";

test("a wrapper chart's missing templates/ is not a lint warning", (t) => {
  const { out } = runDepsBuild(t, { lint: noTemplatesLint, templates: false });
  assert.ok(!out.includes("lint: [WARNING] templates/"), out);
  assert.ok(out.includes("wrapper chart has no templates/"), out);
});

test("a chart with templates/ still reports that lint warning", (t) => {
  const { out } = runDepsBuild(t, { lint: noTemplatesLint });
  assert.ok(out.includes("lint: [WARNING] templates/: directory does not exist"), out);
});

const manifest = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n";

test("helm 4 debug log lines are never template warnings", (t) => {
  const { out } = runDepsBuild(t, { template: `level=DEBUG msg="values schema" schema="# warning: deprecated key"\n${manifest}` });
  assert.ok(!out.includes("template: level=DEBUG"), out);
});

test("a real template warning beside debug lines is still reported", (t) => {
  const { out } = runDepsBuild(t, { template: `level=DEBUG msg="x"\nWARNING: this chart is deprecated\n${manifest}` });
  assert.ok(out.includes("template: WARNING: this chart is deprecated"), out);
});

const depCalls = (helmCalls) => helmCalls.split("\n").filter((l) => l.startsWith("dependency "));
const standalone = { HELMUP_STANDALONE: "1" };

test("standalone with no chartcheck builds a copy with plain helm", (t) => {
  const { out, code, helmCalls, chart } = runDepsBuild(t, { env: standalone });
  assert.equal(code, 0, out);
  assert.ok(out.includes("Dependency build passed (helm, standalone)"), out);
  const calls = depCalls(helmCalls);
  assert.equal(calls.length, 1, helmCalls);
  assert.ok(calls[0].startsWith("dependency build ") && !calls[0].includes(` ${chart}`), `built the chart dir itself: ${calls[0]}`);
});

test("standalone still uses chartcheck when it is installed", (t) => {
  const d = mkdtempSync(join(tmpdir(), "chartcheck-"));
  t.after(() => rmSync(d, { recursive: true, force: true }));
  const chartcheck = join(d, "helmsman-chartcheck");
  writeExec(chartcheck, stubChartcheck("0", "pass", ""));
  const { out, code, helmCalls } = runDepsBuild(t, { chartcheck, env: standalone });
  assert.equal(code, 0, out);
  assert.ok(out.includes("Dependency build passed;"), out);
  assert.deepEqual(depCalls(helmCalls), [], helmCalls);
});

test("standalone re-resolves a stale Chart.lock on the copy", (t) => {
  const env = { ...standalone, DEP_BUILD_EXIT: "1", DEP_BUILD_OUT: "Error: the lock file (Chart.lock) is out of sync with the dependencies file (Chart.yaml)" };
  const { out, code, helmCalls } = runDepsBuild(t, { env });
  assert.equal(code, 0, out);
  assert.deepEqual(depCalls(helmCalls).map((l) => l.split(" ")[1]), ["build", "update"], helmCalls);
});

test("standalone fails with exit 6 on any other build failure, and never updates", (t) => {
  const env = { ...standalone, DEP_BUILD_EXIT: "1", DEP_BUILD_OUT: "Error: no repository definition for https://charts.example.com" };
  const { out, code, helmCalls } = runDepsBuild(t, { env });
  assert.equal(code, 6, out);
  assert.deepEqual(depCalls(helmCalls).map((l) => l.split(" ")[1]), ["build"], helmCalls);
});
