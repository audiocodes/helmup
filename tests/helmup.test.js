'use strict';
// Runs the exported plugin's shell suites under `node --test tests/*.test.js`, as the internal skills repo CI does.
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.join(__dirname, '..');
const ls = (dir, re) => (fs.existsSync(path.join(ROOT, dir)) ? fs.readdirSync(path.join(ROOT, dir)) : [])
  .filter((f) => re.test(f)).sort().map((f) => path.join(dir, f));

const suites = [
  ...ls('tests', /-test\.sh$/),
  ...ls('lib/skills', /^[^.]/).flatMap((s) => ls(path.join(s, 'scripts'), /-contract-test\.sh$/)),
];

test('ships at least one suite', () => assert.ok(suites.length > 0, 'no tests/*-test.sh or lib/skills/*/scripts/*-contract-test.sh found'));

for (const script of suites) {
  test(script, (t) => {
    const r = spawnSync('bash', [script], { cwd: ROOT, encoding: 'utf8', timeout: 240000 });
    assert.ifError(r.error);
    const out = `${r.stdout}\n${r.stderr}`;
    // A suite whose prerequisite is missing (helm, jq or python3, a writable home) says SKIP.
    if ((r.status === 2 || r.status === 0) && /^SKIP\b/m.test(out)) return t.skip(out.trim().split('\n').find((l) => /^SKIP\b/.test(l)));
    assert.strictEqual(r.status, 0, `${script} exited ${r.status}\n${out}`);
  });
}
