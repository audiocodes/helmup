// helm-chart-diff's Changed Defaults walk fails closed and reports what it could not read.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { src, treeRoot } from "./contracts.mjs";

const scriptRel = "skills/helm-chart-diff/scripts/changed-defaults.sh";
const changedDefaultsScript = (rt) => src(`${rt}/${scriptRel}`);

const count = (s, sub) => s.split(sub).length - 1;

// A load() that swallows every error turns an unreadable chart values.yaml into "no changed defaults".
test("changed defaults load() tolerates only a missing user file", () => {
  for (const rt of [".claude", ".github"]) {
    const script = changedDefaultsScript(rt);
    assert.ok(
      !script.includes("except Exception: return {}"),
      `${rt} Changed Defaults load() still returns {} on any error — an unparsable values.yaml reads as no changed defaults`,
    );
    for (const want of ["except FileNotFoundError", "optional", "sys.exit(2)"]) {
      assert.ok(script.includes(want), `${rt} Changed Defaults walk lacks ${JSON.stringify(want)} — load() no longer fails closed`);
    }
    const n = count(script, "CHANGED DEFAULTS: NOT CHECKED");
    assert.ok(n >= 3, `${rt} Changed Defaults walk prints NOT CHECKED ${n} time(s), want the import guard, load() and the walk wrapper`);
  }
});

// A raw ".".join(p) raises TypeError on an int or bool key and truncates the findings.
test("changed defaults walk joins keys as strings", () => {
  for (const rt of [".claude", ".github"]) {
    const script = changedDefaultsScript(rt);
    assert.ok(!script.includes(`".".join(p)`), `${rt} Changed Defaults walk still joins raw keys — an int or bool key kills the walk`);
    assert.ok(script.includes("walk failed:"), `${rt} Changed Defaults walk is not wrapped — an exception prints a traceback, not NOT CHECKED`);
  }
});

const stubYAML = `import ast
class YAMLError(Exception): pass
class _Boom(dict):
    def __init__(self): super().__init__({'a': 2})
    def items(self):
        yield ('a', 2)
        raise RuntimeError("boom\\n  after one key")
def safe_load(stream):
    s = stream.read()
    if s.strip() == "BOOM": return _Boom()
    if not s.strip(): return None
    try: return ast.literal_eval(s)
    except (ValueError, SyntaxError) as e:
        raise YAMLError("while parsing a block mapping\\n  in <stub>\\nexpected <block end>: " + str(e))
`;

// The walk itself must say NOT CHECKED, naming the file, whenever it could not read a chart's defaults.
test("changed defaults walk reports unreadable defaults as NOT CHECKED", async (t) => {
  if (spawnSync("sh", ["-c", "command -v python3"]).status !== 0) {
    t.skip("python3 not on PATH: the changed-defaults walk is checked at source level only");
    return;
  }
  const script = join(treeRoot, ".claude", scriptRel);

  const dir = mkdtempSync(join(tmpdir(), "changed-defaults-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const stub = join(dir, "stub");
  const write = (name, body) => {
    const p = join(dir, name);
    writeFileSync(p, body);
    return p;
  };
  mkdirSync(stub);
  writeFileSync(join(stub, "yaml.py"), stubYAML);
  const off = write("off.yaml", "{'n': {'create': False}}");
  const on = write("on.yaml", "{'n': {'create': True}}");
  const broken = write("broken.yaml", "{'n': {'create': ");
  const list = write("list.yaml", "[1]");
  const empty = write("empty.yaml", "");
  const intOld = write("int-old.yaml", "{'a': 1, 'ports': {80: 'http'}, 'z': False}");
  const intNew = write("int-new.yaml", "{'a': 2, 'ports': {80: 'web'}, 'z': True}");
  const boolOld = write("bool-old.yaml", "{'f': {True: 'a'}}");
  const boolNew = write("bool-new.yaml", "{'f': {True: 'b'}}");
  const userPorts = write("user-ports.yaml", "{'ports': {80: 'mine'}}");
  const boomOld = write("boom-old.yaml", "{'a': 1}");
  const boom = write("boom.yaml", "BOOM");
  const missing = join(dir, "missing.yaml");
  const asDir = join(dir, "values-dir");
  mkdirSync(asDir);
  const wrapOld = write("wrap-old.yaml", "{'argo-cd': {'global': {'networkPolicy': {'create': False}}}, 'wrapperOnly': 1}");
  const wrapNew = write("wrap-new.yaml", "{'global': {'networkPolicy': {'create': True}}}");
  const wrapUser = write("wrap-user.yaml", "{'argo-cd': {'server': {'replicas': 2}}, 'ingress': {'enabled': True}}");
  const wrapUserPins = write("wrap-user-pins.yaml", "{'argo-cd': {'global': {'networkPolicy': {'create': True}}}}");
  const wrapUserNoRoot = write("wrap-user-noroot.yaml", "{'ingress': {'enabled': True}}");
  const wrapUserSame = write("wrap-user-same.yaml", "{'argo-cd': {'global': {'networkPolicy': {'create': False}}}}");
  const wrapNoRoot = write("wrap-noroot.yaml", "{'wrapperOnly': 1}");
  const wrapNotMap = write("wrap-notmap.yaml", "{'argo-cd': None}");
  const wrapEmptyRoot = write("wrap-emptyroot.yaml", "{'argo-cd': {}}");
  const sparseOld = write("sparse-old.yaml", "{'cm': {'replicaCount': 2}}");
  const sparseNew = write("sparse-new.yaml", "{'replicaCount': 1, 'x': True}");
  const wrapFlip = "  CHANGED DEFAULT: argo-cd.global.networkPolicy.create: False -> True  [BREAKING (boolean flip";
  const basis = "  CHANGED DEFAULTS BASIS: the wrapper's values.yaml under '";
  const noBlock = "  CHANGED DEFAULTS: NOT CHECKED (deployed chart values";

  for (const tc of [
    { name: "boolean flip is found", deployed: off, target: on, user: "/dev/null",
      wantCode: 0, wantOut: ["CHANGED DEFAULT: n.create", "BREAKING (boolean flip"], wantFinding: true },
    { name: "missing operator file means no overrides", deployed: off, target: on, user: missing,
      wantCode: 0, wantOut: ["CHANGED DEFAULT: n.create", "BREAKING (boolean flip"], wantFinding: true },
    { name: "unparsable deployed values", deployed: broken, target: on, user: "/dev/null",
      wantCode: 2, wantPrefix: "  CHANGED DEFAULTS: NOT CHECKED (deployed chart values", wantSingleLine: true },
    { name: "target values is a chart dir without a values.yaml", deployed: off, target: asDir, user: "/dev/null",
      wantCode: 2, wantOut: ["target chart values", "values-dir/values.yaml", "file not found"] },
    { name: "target top level is a list", deployed: off, target: list, user: "/dev/null",
      wantCode: 2, wantOut: ["not a mapping"] },
    { name: "deployed values missing", deployed: missing, target: on, user: "/dev/null",
      wantCode: 2, wantOut: ["file not found"] },
    { name: "unparsable operator file", deployed: off, target: on, user: broken,
      wantCode: 2, wantOut: ["operator values file"] },
    { name: "empty deployed values parses as no defaults", deployed: empty, target: on, user: "/dev/null",
      wantCode: 0, wantSilent: true },
    { name: "int key is joined and the walk goes on past it", deployed: intOld, target: intNew, user: "/dev/null",
      wantCode: 0, wantOut: ["CHANGED DEFAULT: a:", "CHANGED DEFAULT: ports.80:", "CHANGED DEFAULT: z:", "BREAKING (boolean flip"] },
    { name: "bool key is joined", deployed: boolOld, target: boolNew, user: "/dev/null",
      wantCode: 0, wantOut: ["CHANGED DEFAULT: f.True:"], wantFinding: true },
    { name: "operator override of an int key is still matched", deployed: intOld, target: intNew, user: userPorts,
      wantCode: 0, wantOut: ["CHANGED DEFAULT: a:", "CHANGED DEFAULT: z:"], wantAbsent: ["ports.80"] },
    { name: "walk that raises prints NOT CHECKED and no partial list", deployed: boomOld, target: boom, user: "/dev/null",
      wantCode: 2, wantPrefix: "  CHANGED DEFAULTS: NOT CHECKED (walk failed: RuntimeError: boom after one key)", wantSingleLine: true },
    { name: "thin wrapper: a flip under VALUES_ROOT is reported with the root prefix", root: "argo-cd",
      deployed: wrapOld, target: wrapNew, user: wrapUser,
      wantCode: 0, wantOut: [wrapFlip, `${basis}argo-cd'`], wantFinding: true },
    { name: "thin wrapper without VALUES_ROOT skips every key (the bug the root fixes)",
      deployed: wrapOld, target: wrapNew, user: wrapUser, wantCode: 0, wantSilent: true },
    { name: "thin wrapper: an operator override under the root suppresses the finding", root: "argo-cd",
      deployed: wrapOld, target: wrapNew, user: wrapUserPins,
      wantCode: 0, wantOut: [basis], wantAbsent: ["CHANGED DEFAULT: "] },
    { name: "thin wrapper: deployed values without the root block is NOT CHECKED", root: "argo-cd",
      deployed: wrapNoRoot, target: wrapNew, user: wrapUser,
      wantCode: 2, wantPrefix: noBlock, wantOut: ["no 'argo-cd' block"], wantSingleLine: true },
    { name: "thin wrapper: a root that is not a mapping is NOT CHECKED", root: "argo-cd",
      deployed: wrapNotMap, target: wrapNew, user: wrapUser,
      wantCode: 2, wantPrefix: noBlock, wantOut: ["no 'argo-cd' block"], wantSingleLine: true },
    { name: "thin wrapper: an empty deployed values file is NOT CHECKED", root: "argo-cd",
      deployed: empty, target: wrapNew, user: wrapUser,
      wantCode: 2, wantPrefix: noBlock, wantOut: ["no 'argo-cd' block"], wantSingleLine: true },
    { name: "thin wrapper: an empty deployed root block is NOT CHECKED, not a silent zero", root: "argo-cd",
      deployed: wrapEmptyRoot, target: wrapNew, user: "/dev/null",
      wantCode: 2, wantPrefix: noBlock, wantOut: ["the 'argo-cd' block is empty"], wantSingleLine: true },
    { name: "thin wrapper: empty root blocks on both sides read as empty, not as operator values", root: "argo-cd",
      deployed: wrapEmptyRoot, target: wrapNew, user: wrapEmptyRoot,
      wantCode: 2, wantPrefix: noBlock, wantOut: ["the 'argo-cd' block is empty"],
      wantAbsent: ["operator's own values"], wantSingleLine: true },
    { name: "thin wrapper: an operator file without the root block means no overrides", root: "argo-cd",
      deployed: wrapOld, target: wrapNew, user: wrapUserNoRoot,
      wantCode: 0, wantOut: [wrapFlip], wantFinding: true },
    { name: "thin wrapper: a deployed root block equal to the operator's is NOT CHECKED", root: "argo-cd",
      deployed: wrapOld, target: wrapNew, user: wrapUserSame,
      wantCode: 2, wantPrefix: noBlock, wantOut: ["operator's own values"], wantSingleLine: true },
    { name: "sparse wrapper: a pinned value reads as its old default and an uncopied one is uncompared, both disclosed by BASIS",
      root: "cm", deployed: sparseOld, target: sparseNew, user: "/dev/null",
      wantCode: 0, wantOut: ["  CHANGED DEFAULT: cm.replicaCount: 2 -> 1  [ADDITIVE]",
        `${basis}cm' — a value the wrapper pins reads as its old default, and a default it does not copy is not compared\n`],
      wantFinding: true },
  ]) {
    await t.test(tc.name, () => {
      const r = spawnSync("bash", [script, tc.deployed, tc.target, tc.user, tc.root ?? ""], {
        cwd: dir,
        encoding: "utf8",
        env: { ...process.env, PYTHONPATH: stub },
      });
      assert.equal(r.error, undefined, `run walk: ${r.error}`);
      const got = r.stdout;
      assert.equal(r.status, tc.wantCode, `exit ${r.status}, want ${tc.wantCode}; stdout:\n${got}`);
      for (const w of tc.wantOut ?? []) assert.ok(got.includes(w), `stdout lacks ${JSON.stringify(w)}:\n${got}`);
      for (const w of tc.wantAbsent ?? []) assert.ok(!got.includes(w), `stdout has ${JSON.stringify(w)}, want it absent:\n${got}`);
      if (tc.wantPrefix) assert.ok(got.startsWith(tc.wantPrefix), `stdout does not start with ${JSON.stringify(tc.wantPrefix)}:\n${got}`);
      if (tc.wantSingleLine) {
        assert.equal(count(got.replace(/\n+$/, ""), "\n"), 0, `NOT CHECKED spans more than one line — the parse error was not collapsed:\n${got}`);
      }
      if (tc.wantCode === 2) assert.ok(!got.includes("CHANGED DEFAULT:"), `a partial walk ran before NOT CHECKED:\n${got}`);
      if (tc.wantFinding) assert.equal(count(got, "CHANGED DEFAULT: "), 1, `want exactly one CHANGED DEFAULT line:\n${got}`);
      if (tc.wantSilent) assert.equal(got, "", `want no output, got:\n${got}`);
    });
  }
});

// A walk pasted back inline into SKILL.md escapes every test above, which reads the script.
test("Changed Defaults calls changed-defaults.sh on both runtimes", () => {
  const heading = "#### Changed Defaults";
  for (const rt of [".claude", ".github"]) {
    const skill = src(`${rt}/skills/helm-chart-diff/SKILL.md`);
    const start = skill.indexOf(heading);
    assert.ok(start >= 0, `${rt} helm-chart-diff SKILL.md has no Changed Defaults section`);
    let section = skill.slice(start + heading.length);
    for (const next of ["\n#### ", "\n### "]) {
      const end = section.indexOf(next);
      if (end >= 0) section = section.slice(0, end);
    }
    assert.ok(section.includes("scripts/changed-defaults.sh"), `${rt} Changed Defaults no longer calls changed-defaults.sh`);
    assert.ok(section.includes(`"\${VALUES_ROOT:-}"`), `${rt} Changed Defaults does not pass VALUES_ROOT — a thin wrapper's defaults go unwalked`);
    assert.ok(!section.includes("<<'PY'"), `${rt} Changed Defaults carries a <<'PY' heredoc again — the walk drifted back inline`);
  }
});

// A values.yaml path hides every vendored subchart from the walks, which compose chart dirs.
test("both values walks are passed the chart dirs on both runtimes", () => {
  for (const rt of [".claude", ".github"]) {
    const skill = src(`${rt}/skills/helm-chart-diff/SKILL.md`);
    for (const call of [
      `scripts/silent-noop.sh "\${VALUES_FILE:-}" "\${DEPLOYED}" "\${EXTRACTED}"`,
      `scripts/changed-defaults.sh "\${DEPLOYED}" "\${EXTRACTED}"`,
    ]) {
      assert.ok(skill.includes(call), `${rt} helm-chart-diff SKILL.md no longer passes the chart dirs: ${call}`);
    }
    assert.ok(skill.includes("#### Subchart Defaults"), `${rt} helm-chart-diff SKILL.md lost its Subchart Defaults section`);
  }
});
