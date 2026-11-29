#!/usr/bin/env bash
# Fixture test suite for guard-deployed-dirs.sh. Run after editing that hook
# (and as part of `bash .claude/skills/shared/smoke-check.sh`'s portability pass —
# this file lives under .claude/hooks/ so the syntax/construct checks there
# already cover it; this script covers BEHAVIOR).
#
# The hook had no test at all until the symlink floor was added, which is why the
# lexical-containment gap in it went unnoticed: a write to <chartDir>/values-prod.yaml
# where that file is a symbolic link out of the dir was judged GUARDED, collected an
# approval token, and landed outside — the hook's own approval authorizing the write
# it exists to gate.
#
# Each case builds a throwaway project tree with a real profile (the chartDir scrape
# depends on EXACT two/four-space indentation), synthesizes a PreToolUse payload, and
# asserts the resulting permissionDecision under a chosen posture.
#
# Portability: macOS /bin/bash 3.2 and BSD userland, same as every other script
# under .claude/.
set -u

HOOK="$(cd "$(dirname "$0")" && pwd)/guard-deployed-dirs.sh"
FAILED=0
CASES=0

# new_project makes a project dir containing one profile with chartDir
# environments/prod/app, plus that directory on disk. Echoes the project path.
new_project() {
  proj="$(mktemp -d)"
  mkdir -p "$proj/.claude/profiles" "$proj/environments/prod/app"
  # Two-space env key, four-space chartDir: the indentation IS the contract.
  printf 'chart:\n  name: app\nenvironments:\n  prod:\n    chartDir: environments/prod/app\n' \
    > "$proj/.claude/profiles/app.yaml"
  printf 'a: 1\n' > "$proj/environments/prod/app/values-prod.yaml"
  printf '%s' "$proj"
}

# run_file_case NAME WANT PROJECT FILE_PATH [ENV...]
run_file_case() {
  name="$1" want="$2" proj="$3" fpath="$4"
  shift 4
  json="{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"${fpath}\"}}"
  assert_decision "$name" "$want" "$proj" "$json" "$@"
}

# run_bash_case NAME WANT PROJECT COMMAND [ENV...]
run_bash_case() {
  name="$1" want="$2" proj="$3" command="$4"
  shift 4
  json="{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"${command}\"}}"
  assert_decision "$name" "$want" "$proj" "$json" "$@"
}

assert_decision() {
  name="$1" want="$2" proj="$3" json="$4"
  shift 4
  got="$(
    unset HELM_UPGRADE_APPROVAL CLAUDE_PROJECT_DIR
    export CLAUDE_PROJECT_DIR="$proj"
    for assignment in "$@"; do
      export "$assignment"
    done
    cd "$proj" || exit 1
    printf '%s' "$json" | bash "$HOOK"
  )"
  CASES=$((CASES + 1))
  case "$want" in
    none)
      if [ -n "$got" ]; then
        FAILED=$((FAILED + 1))
        echo "FAIL: $name — want no output, got: $got"
      fi
      ;;
    *)
      case "$got" in
        *"\"permissionDecision\":\"${want}\""*) ;;
        *)
          FAILED=$((FAILED + 1))
          echo "FAIL: $name — want decision=$want, got: ${got:-<empty>}"
          ;;
      esac
      ;;
  esac
}

echo "--- 1. the symlink floor holds in EVERY posture ---"
# decide() short-circuits auto→allow and defer→exit on its first line, so a floor that
# only held under enforce would be missing from exactly the postures with no human in
# the loop. All three must deny.
for posture in enforce auto defer; do
  P="$(new_project)"
  OUTSIDE="$(mktemp -d)"
  printf 'precious: true\n' > "$OUTSIDE/victim.yaml"
  ln -s "$OUTSIDE/victim.yaml" "$P/environments/prod/app/values-link.yaml"
  run_file_case "symlinked values target denied under $posture" deny \
    "$P" "$P/environments/prod/app/values-link.yaml" "HELM_UPGRADE_APPROVAL=$posture"
  rm -rf "$P" "$OUTSIDE"
done

echo "--- 2. a symlinked COMPONENT above the target is denied ---"
# The leaf may not exist at all: PreToolUse fires before the write, so a new-file write
# has nothing to Lstat while a directory above it is the link.
P="$(new_project)"
OUTSIDE="$(mktemp -d)"
mkdir -p "$OUTSIDE/nested"
ln -s "$OUTSIDE/nested" "$P/environments/prod/app/sub"
run_file_case "new file under a symlinked dir denied" deny \
  "$P" "$P/environments/prod/app/sub/values-new.yaml" "HELM_UPGRADE_APPROVAL=auto"
rm -rf "$P" "$OUTSIDE"

echo "--- 3. a symlinked chartDir is denied on a Bash mutation ---"
P="$(new_project)"
OUTSIDE="$(mktemp -d)"
rm -rf "$P/environments/prod/app"
mkdir -p "$OUTSIDE/app"
ln -s "$OUTSIDE/app" "$P/environments/prod/app"
run_bash_case "symlinked chartDir denied under auto" deny \
  "$P" "cp new.yaml environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=auto"
# ...and through the file-path branch, which is the likelier route: the target inside a
# symlinked chartDir is an ordinary file, so only the BASE check catches this one.
printf 'a: 1\n' > "$OUTSIDE/app/values-prod.yaml"
run_file_case "file inside a symlinked chartDir denied under auto" deny \
  "$P" "$P/environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=auto"
rm -rf "$P" "$OUTSIDE"

echo "--- 4. an ordinary file inside a chartDir behaves exactly as before ---"
# The floor must not change the pre-existing verdicts. auto allows, defer stays silent,
# enforce denies without a token.
P="$(new_project)"
run_file_case "real file allowed under auto" allow \
  "$P" "$P/environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=auto"
run_file_case "real file silent under defer" none \
  "$P" "$P/environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=defer"
run_file_case "real file denied under enforce with no token" deny \
  "$P" "$P/environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=enforce"
rm -rf "$P"

echo "--- 5. upgrade/ still falls through to the fail-open exit ---"
# Adding the floor must not extend the hook's jurisdiction to scratch space.
P="$(new_project)"
mkdir -p "$P/upgrade"
run_file_case "upgrade/ draft untouched" none \
  "$P" "$P/upgrade/values-prod.yaml" "HELM_UPGRADE_APPROVAL=enforce"
OUTSIDE="$(mktemp -d)"
printf 'x: 1\n' > "$OUTSIDE/v.yaml"
ln -s "$OUTSIDE/v.yaml" "$P/upgrade/linked.yaml"
run_file_case "a symlink under upgrade/ is not this hook's business" none \
  "$P" "$P/upgrade/linked.yaml" "HELM_UPGRADE_APPROVAL=enforce"
rm -rf "$P" "$OUTSIDE"

echo "--- 6. the rm -rf floor still fires in every posture ---"
P="$(new_project)"
run_bash_case "rm -rf chartDir denied under auto" deny \
  "$P" "rm -rf environments/prod/app" "HELM_UPGRADE_APPROVAL=auto"
rm -rf "$P"

echo "--- 7. the symlink floor holds for a RELATIVE file_path too ---"
# Every case in sections 1-3 passed an ABSOLUTE file_path, which is what the Write/Edit tools
# report -- so the relative arm of the caller's own `case` ("$dir"|"$dir"/*) went unexercised and
# the floor was dead there. symlink_between took an absolute base beside a relative target, the
# prefix strip no-opped, and the walk tested <absdir>/<the whole relative path>: a doubled,
# non-existent path where no component is a link. Leaf AND intermediate were allowed under auto.
P="$(new_project)"
OUTSIDE="$(mktemp -d)"
printf 'precious: true\n' > "$OUTSIDE/victim.yaml"
mkdir -p "$OUTSIDE/nested"
ln -s "$OUTSIDE/victim.yaml" "$P/environments/prod/app/values-link.yaml"
ln -s "$OUTSIDE/nested"      "$P/environments/prod/app/sub"

# The leaf, in every posture: decide() short-circuits auto->allow and defer->exit on its first
# line, so this floor has to be emitted before it for the relative arm exactly as for the absolute.
for posture in enforce auto defer; do
  run_file_case "relative symlinked leaf denied under $posture" deny \
    "$P" "environments/prod/app/values-link.yaml" "HELM_UPGRADE_APPROVAL=$posture"
done
# An intermediate component, with a leaf that does not exist -- the routine new-file write, where
# there is nothing to Lstat at the end of the path and the link is a directory above it.
run_file_case "relative symlinked intermediate denied under auto" deny \
  "$P" "environments/prod/app/sub/values-new.yaml" "HELM_UPGRADE_APPROVAL=auto"
run_file_case "relative symlinked intermediate denied under enforce" deny \
  "$P" "environments/prod/app/sub/tpl/deploy.yaml" "HELM_UPGRADE_APPROVAL=enforce"
# A "./" prefix is the same path and must reach the same verdict; without the normalization it
# matches no chartDir pattern at all and the write is unguarded outright, token included.
run_file_case "dot-slash symlinked leaf denied under auto" deny \
  "$P" "./environments/prod/app/values-link.yaml" "HELM_UPGRADE_APPROVAL=auto"

# ...and the floor must not have become an over-denial: an ORDINARY relative target keeps the
# verdicts section 4 pins for the absolute form. This is what a fail-closed "cannot relate the
# target to the base" arm would break if it were reachable from the normal path.
run_file_case "ordinary relative file allowed under auto" allow \
  "$P" "environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=auto"
run_file_case "ordinary relative file denied under enforce (no token)" deny \
  "$P" "environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=enforce"
run_file_case "ordinary relative file silent under defer" none \
  "$P" "environments/prod/app/values-prod.yaml" "HELM_UPGRADE_APPROVAL=defer"
rm -rf "$P" "$OUTSIDE"

echo "--- 8. the rm -rf floor covers SUBDIRECTORIES of chartDir too ---"
# The floor is a substring glob (*"rm -rf $dir"* etc.), which is what makes it catch a
# subdirectory at all -- a refresh-body body refresh must never delete templates/ wholesale to
# stand in for the sync, and this is the check that keeps that off the table. Deny must fire
# under auto, same as chartDir itself in section 6.
P="$(new_project)"
mkdir -p "$P/environments/prod/app/templates"
run_bash_case "rm -r chartDir/templates denied under auto" deny \
  "$P" "rm -r environments/prod/app/templates" "HELM_UPGRADE_APPROVAL=auto"
# ...and the floor must not have become an over-denial: a single-file rm -f is the shape the
# body-refresh fallback (and an ordinary local-patch deletion) actually needs, and it is
# posture-decided like any other mutating verb -- allowed under auto.
run_bash_case "rm -f a single file under chartDir allowed under auto" allow \
  "$P" "rm -f environments/prod/app/templates/x.yaml" "HELM_UPGRADE_APPROVAL=auto"
rm -rf "$P"

echo
echo "${CASES} case(s), ${FAILED} failure(s)"
[ "$FAILED" -eq 0 ]
