#!/usr/bin/env bash
# discover-tag-test.sh — git mode resolves an appVersion to the tag that RELEASED it.
# Two releases, tagged so the later one sorts first by name: `git tag --contains` lists both for
# the first commit, and only the tag's own Chart.yaml says which one is the answer. Each chart is
# built twice, appVersion written bare (1.0.0) and with a v (v1.0.0), and requested both ways.
# Offline; needs git. Writes only under mktemp -d. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
D="${HERE}/../.claude/skills/helm-chart-discover/scripts/discover.sh"
command -v git >/dev/null 2>&1 || { echo "SKIP: git is required" >&2; exit 2; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
fail=0; n=0

mkrepo() { # $1 dir, $2 appVersion prefix ("" or "v")
  mkdir -p "$1/charts/app"
  git -C "$1" init -q
  rel "$1" 1.0.0 "${2}1.0.0" 2026-01-01T00:00:00 app-b-first
  rel "$1" 1.1.0 "\"${2}1.1.0\"" 2026-02-01T00:00:00 app-a-second
}
rel() { # $1 dir, $2 chart version, $3 appVersion as written, $4 date, $5 tag
  printf 'apiVersion: v2\nname: app\nversion: %s\nappVersion: %s\n' "$2" "$3" > "$1/charts/app/Chart.yaml"
  git -C "$1" add -A
  GIT_AUTHOR_DATE="$4" GIT_COMMITTER_DATE="$4" git -C "$1" -c user.name=t -c user.email=t@t.invalid \
    commit -qm "release app $3"
  GIT_COMMITTER_DATE="$4" git -C "$1" -c user.name=t -c user.email=t@t.invalid tag -a "$5" -m "$5"
}
want() { # $1 repo, $2 requested appVersion, $3 expected tag
  n=$((n + 1))
  got=$(bash "$D" "$2" --repo-path "$1" --chart-yaml-path charts/app/Chart.yaml --tag-prefix app- 2>/dev/null \
    | sed -n 's/^TAG=//p')
  [ "$got" = "$3" ] || { fail=$((fail + 1)); echo "FAIL: $(basename "$1") $2 -> '${got}', want $3"; }
}

mkrepo "$TMP/bare" ""
mkrepo "$TMP/vpre" "v"
for r in "$TMP/bare" "$TMP/vpre"; do
  want "$r" 1.0.0  app-b-first     # a later release tag also contains this commit
  want "$r" v1.0.0 app-b-first
  want "$r" 1.1.0  app-a-second
  want "$r" v1.1.0 app-a-second    # quoted appVersion in Chart.yaml
done

# The tag prefix is data, never part of a sed program: a git-valid "rel/" broke the old sed and
# would let a crafted prefix inject sed commands.
R="$TMP/slash"; mkdir -p "$R/charts/app"; git -C "$R" init -q
for v in 1.0.0 1.1.0; do
  printf 'apiVersion: v2\nname: app\nversion: %s\nappVersion: %s\n' "$v" "$v" > "$R/charts/app/Chart.yaml"
  git -C "$R" add -A
  git -C "$R" -c user.name=t -c user.email=t@t.invalid commit -qm "r $v"
  git -C "$R" -c user.name=t -c user.email=t@t.invalid tag -a "rel/$v" -m x
done
n=$((n + 1))
span=$(bash "$D" --list-all --repo-path "$R" --tag-prefix rel/ --chart-yaml-path charts/app/Chart.yaml 2>/dev/null | sed -n 's/^SPAN_TO=//p')
[ "$span" = "1.1.0" ] || { fail=$((fail + 1)); echo "FAIL: prefix rel/ -> SPAN_TO='$span', want 1.1.0"; }
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
