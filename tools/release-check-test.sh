#!/usr/bin/env bash
# release-check-test.sh — tools/release-check.sh against throwaway git histories.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
n=0; fail=0

repo() { # fresh repo at 0.1.3 with an Unreleased section, one commit
  rm -rf "$TMP/r"; mkdir -p "$TMP/r/.claude-plugin" "$TMP/r/tools" "$TMP/r/bin" "$TMP/r/docs/roadmap/missions"
  cp "$HERE/release-check.sh" "$TMP/r/tools/"
  printf '{\n  "name": "helmup",\n  "version": "0.1.3"\n}\n' > "$TMP/r/.claude-plugin/plugin.json"
  printf '# Changelog\n\n## Unreleased\n\n- something\n\n## 0.1.3 — 2026-11-02\n\n- old\n' > "$TMP/r/CHANGELOG.md"
  echo a > "$TMP/r/bin/helmup-x"; echo m > "$TMP/r/docs/roadmap/missions/m.md"; echo r > "$TMP/r/README.md"
  git -C "$TMP/r" init -q && git -C "$TMP/r" add -A && git -C "$TMP/r" -c user.name=t -c user.email=t@t commit -qm base
}
commit() { git -C "$TMP/r" add -A && git -C "$TMP/r" -c user.name=t -c user.email=t@t commit -qm change; }
bump() { sed -i.bak "s/\"0\.1\.3\"/\"$1\"/" "$TMP/r/.claude-plugin/plugin.json" && rm -f "$TMP/r/.claude-plugin/plugin.json.bak"; }
release_log() { printf '# Changelog\n\n## Unreleased\n\n## %s — 2026-11-20\n\n- something\n\n## 0.1.3 — 2026-11-02\n\n- old\n' "$1" > "$TMP/r/CHANGELOG.md"; }
expect() { # $1 = 0|1, $2 = label, rest = args
  local want=$1 label=$2 out rc; shift 2; n=$((n + 1))
  out=$(cd "$TMP/r" && bash tools/release-check.sh "$@" 2>&1); rc=$?
  if [ "$rc" -ne "$want" ]; then fail=$((fail + 1)); echo "FAIL: $label (exit $rc, want $want): $out"; fi
}

repo; echo b > "$TMP/r/bin/helmup-x"; commit
expect 1 "plugin change without an Unreleased line"
repo; echo b > "$TMP/r/bin/helmup-x"; printf '# Changelog\n\n## Unreleased\n\n- something\n- new line\n\n## 0.1.3 — 2026-11-02\n\n- old\n' > "$TMP/r/CHANGELOG.md"; commit
expect 0 "plugin change with an Unreleased line"
repo; echo b > "$TMP/r/README.md"; commit
expect 0 "a change outside the plugin layer needs no line"
repo; bump 0.1.4; release_log 0.1.4; commit
expect 0 "a clean release"
expect 1 "a release not above the internal skills repo" --skills-version 0.1.4
repo; bump 0.1.4; release_log 0.1.4; echo b > "$TMP/r/bin/helmup-x"; commit
expect 1 "a release mixed with code"
repo; bump 0.1.4; release_log 0.1.4; echo m2 > "$TMP/r/docs/roadmap/missions/m.md"; commit
expect 0 "a release with a mission file"
repo; bump 0.1.2; printf '# Changelog\n\n## Unreleased\n\n## 0.1.2 — 2026-11-20\n\n- x\n' > "$TMP/r/CHANGELOG.md"; commit
expect 1 "a version going down"
repo; bump 0.1.4; commit
expect 1 "a release that leaves Unreleased as is"
repo; git -C "$TMP/r" tag plugin-v0.1.5; bump 0.1.4; release_log 0.1.4; commit
expect 1 "a release not above the newest tag"
repo; git -C "$TMP/r" tag plugin-v0.1.10; bump 0.1.11; release_log 0.1.11; commit
expect 0 "tags compare numerically (0.1.11 above 0.1.10)"
repo; bump 0.1.4; release_log 0.1.4; commit
expect 0 "a release whose CHANGELOG heading has dots" --skills-version 0.1.3
repo; bump 0.1.4; printf '# Changelog\n\n## Unreleased\n\n## 0x1y4 — 2026-11-20\n\n- s\n' > "$TMP/r/CHANGELOG.md"; commit
expect 1 "a heading that only matches with unescaped dots"

[ "$fail" -eq 0 ] && echo "RESULT: PASS — ${n} check(s)" || { echo "RESULT: FAIL — ${fail} of ${n}"; exit 1; }
