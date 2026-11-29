#!/usr/bin/env bash
# export.sh — build the shipped plugin: --flavor standalone|ac-skills --out <dir>, or --verify <dir>.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE_NAME="helmup"
CONF="${ROOT}/tools/export/ac-skills.json"

die() { echo "export: $*" >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

# Digest: sha256 of one "<x|-> <path> <sha256>" line per file, sorted by path, .pack-source.json excluded.
tree_files() { # $1 = dir, $2 = git|find; git lists what a checkout tracks, as the skills repo's validator does
  if [ "$2" = git ]; then git -C "$1" ls-files; else (cd "$1" && find . -type f | sed 's#^\./##'); fi \
    | grep -vx '\.pack-source\.json' | LC_ALL=C sort
}
tree_digest() { # $1 = dir, $2 = git|find
  local dir=$1 lines f x
  lines=$(mktemp)
  tree_files "$dir" "$2" | while IFS= read -r f; do
    if [ -x "$dir/$f" ]; then x=x; else x=-; fi
    printf '%s %s %s\n' "$x" "$f" "$(sha256 "$dir/$f")"
  done > "$lines"
  echo "sha256:$(sha256 "$lines")"
  rm -f "$lines"
}

if [ "${1:-}" = "--verify" ]; then
  [ $# -eq 2 ] && [ -f "$2/.pack-source.json" ] || die "usage: export.sh --verify <dir with .pack-source.json>"
  want=$(jq -r .digest "$2/.pack-source.json")
  mode=find; [ -n "$(git -C "$2" ls-files 2>/dev/null | sed -n 1p)" ] && mode=git
  got=$(tree_digest "$2" "$mode")
  src=$(jq -r '.source // "its source"' "$2/.pack-source.json")
  [ "$want" = "$got" ] || die "$2 does not match its .pack-source.json (recorded ${want}, actual ${got}); it was edited after it was generated from ${src}"
  echo "export: $2 matches its digest (${got})"
  exit 0
fi

FLAVOR=""; OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --flavor) FLAVOR=${2:-}; shift 2 ;;
    --out) OUT=${2:-}; shift 2 ;;
    *) die "unknown argument: $1 (see the header of tools/export.sh)" ;;
  esac
done
case "$FLAVOR" in standalone|ac-skills) ;; *) die "--flavor must be standalone or ac-skills" ;; esac
[ "$FLAVOR" = standalone ] || [ -f "$CONF" ] || die "--flavor ac-skills needs ${CONF#"$ROOT"/}, which is not published"
[ -n "$OUT" ] || die "--out <dir> is required"
[ ! -e "$OUT" ] || [ -z "$(ls -A "$OUT")" ] || die "$OUT exists and is not empty"
command -v jq >/dev/null 2>&1 || die "jq is required"
if [ "$FLAVOR" = ac-skills ]; then
  SOURCE_NAME=$(jq -r '.source // empty' "$CONF")
  [ -n "$SOURCE_NAME" ] || die "${CONF#"$ROOT"/} has no \"source\" (the project path the skills repo checks)"
fi
cd "$ROOT"

LIST=$(mktemp); trap 'rm -f "$LIST"' EXIT
bash tools/pack-files.sh > "$LIST"
if [ "$FLAVOR" = ac-skills ]; then
  { grep -vx '\.claude-plugin/marketplace\.json' "$LIST"
    git ls-files -- tests
    for d in $(grep '^\.claude/skills/[^/]*/scripts/[^/]*$' "$LIST" | sed 's#/[^/]*$##' | LC_ALL=C sort -u); do
      git ls-files -- "$d/*-contract-test.sh"
    done | while IFS= read -r t; do
      [ "$(jq --arg t "$t" '.excludeTests | has($t)' "$CONF")" = true ] || echo "$t"
    done
  } | LC_ALL=C sort -u > "$LIST.new"
  mv "$LIST.new" "$LIST"
fi
LC_ALL=C grep -q '[^ -~]' "$LIST" && die "a shipped path is not plain ASCII: $(LC_ALL=C grep '[^ -~]' "$LIST" | sed -n 1p)"

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
while IFS= read -r f; do
  case "$f" in .claude/skills/*) d="lib/skills/${f#.claude/skills/}" ;; *) d="$f" ;; esac
  [ -f "$f" ] && [ ! -L "$f" ] || die "not a regular file: $f"
  [ ! -e "$OUT/$d" ] || die "two sources ship as $d"
  mkdir -p "$OUT/$(dirname "$d")"
  cp "$f" "$OUT/$d"
  case "$(git ls-files -s -- "$f" | cut -c1-6)" in 100755) chmod 755 "$OUT/$d" ;; *) chmod 644 "$OUT/$d" ;; esac
done < "$LIST"

# version-check.sh's exclusion of agent trees must keep naming .claude/skills.
KEEP='-not -path "\*/\.claude/skills/\*"'
cd "$OUT"
grep -rlI '\.claude/skills/' . | while IFS= read -r f; do
  sed -i.bak "\\#${KEEP}#!s#\\.claude/skills/#lib/skills/#g" "$f" && rm -f "$f.bak"
done
left=$(grep -rnI '\.claude/skills' . | grep -vF -- "$(printf '%s' "$KEEP" | sed 's/\\//g')" || true)
[ -z "$left" ] || die "unrewritten .claude/skills mention(s): $left"

[ "$(grep -c '<!-- repo-only:start -->' README.md)" = "$(grep -c '<!-- repo-only:end -->' README.md)" ] \
  || die "README.md: unbalanced <!-- repo-only:start --> / <!-- repo-only:end --> markers"
awk '/<!-- repo-only:start -->/{ skip = 1; next } /<!-- repo-only:end -->/{ skip = 0; next } !skip' README.md > README.md.new
mv README.md.new README.md

if [ "$FLAVOR" = ac-skills ]; then
  NAME=$(jq -r .name "$CONF")
  grep -q '<!-- install:start -->' README.md && grep -q '<!-- install:end -->' README.md \
    || die "README.md has no <!-- install:start --> / <!-- install:end --> block"
  awk -v snip="${ROOT}/tools/export/ac-skills-install.md" '
    /<!-- install:start -->/ { print; while ((getline l < snip) > 0) print l; skip = 1; next }
    /<!-- install:end -->/ { skip = 0 }
    !skip { print }' README.md > README.md.new && mv README.md.new README.md
  grep -rlI '/helmup:' . | while IFS= read -r f; do
    sed -i.bak "s#/helmup:#/${NAME}:#g" "$f" && rm -f "$f.bak"
  done
  n=$(grep -c '^  "name": "helmup",$' .claude-plugin/plugin.json || true)
  [ "$n" -eq 1 ] || die ".claude-plugin/plugin.json: expected one '  \"name\": \"helmup\",' line, found $n"
  sed -i.bak "s#^  \"name\": \"helmup\",\$#  \"name\": \"${NAME}\",#" .claude-plugin/plugin.json && rm -f .claude-plugin/plugin.json.bak
  jq --slurpfile c "$CONF" '{name: $c[0].package, version, description, license, acSkill: $c[0].acSkill}' \
    .claude-plugin/plugin.json > package.json
  ! grep -rnI '/helmup:' . >/dev/null || die "unrewritten /helmup: mention(s) left"
fi

for t in $(grep -ho '\${ROOT}/[^" ]*' bin/* | sed 's#^\${ROOT}/##' | LC_ALL=C sort -u); do
  [ -f "$t" ] || die "a bin/ shim runs ${t}, which is not in the export"
done
[ -z "$(find . -type l)" ] || die "the export holds a symlink"

printf '* -text\n' > .gitattributes
VERSION=$(jq -r .version .claude-plugin/plugin.json)
REV=$(git -C "$ROOT" rev-parse HEAD)
dirty=$(cd "$ROOT" && git status --porcelain -- $(cat "$LIST") 2>/dev/null || true)
[ -z "$dirty" ] || REV="${REV}+dirty"
DIGEST=$(tree_digest "$OUT" find)
jq -n --arg s "$SOURCE_NAME" --arg r "$REV" --arg v "$VERSION" --arg d "$DIGEST" \
  '{source: $s, rev: $r, version: $v, digest: $d}' > .pack-source.json
echo "export: ${FLAVOR} ${VERSION} -> ${OUT} ($(find . -type f | grep -c .) files, ${DIGEST})"
