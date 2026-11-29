#!/usr/bin/env bash
# smoke-check-test.sh — fixture test that smoke-check's backslash-s rule fires (helmup CI).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SMOKE="${SCRIPT_DIR}/smoke-check.sh"

FAILURES=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# This file is scanned by the rule it tests, so the backslash is never written next to an s.
bs=$(printf '\\')

fail() {
  echo "  FAIL: $*"
  FAILURES=$((FAILURES + 1))
}
ok() { echo "  ok: $*"; }

tree() { # $1 = case name; prints a fresh tree holding every dir smoke-check's find needs
  local t="${TMP}/$1"
  mkdir -p "$t/.claude/skills/t" "$t/.claude/hooks" "$t/deploy"
  printf '%s\n' '#!/usr/bin/env bash' 'echo ok' > "$t/.claude/skills/t/ok.sh"
  printf '%s\n' "$t"
}

run() { # $1 = tree; sets OUT and CODE without tripping set -e
  CODE=0
  OUT="$(cd "$1" && /bin/bash "$SMOKE" 2>&1)" || CODE=$?
}

expect_code() { # $1 = name; $2 = want
  if [ "$CODE" = "$2" ]; then ok "$1"; else fail "$1 — exit $CODE, want $2"; fi
}

expect_out() { # $1 = name; $2 = fixed substring
  if grep -Fq -- "$2" <<<"$OUT"; then
    ok "$1"
  else
    fail "$1 — wanted [$2], got:"
    printf '%s\n' "$OUT" | sed 's/^/      /'
  fi
}

check_fire() { # $1 = name; $2 = rule fragment; $3 = hit text; runs the tree in T
  run "$T"
  expect_code "$1 fails the gate" 1
  expect_out "$1 names its rule" "$2"
  expect_out "$1 names the hit" "$3"
  expect_out "$1 is the only finding" " 1 finding(s)"
}

fire_at() { # $1 = hit text; $2 = name; $3 = rule fragment; $4.. = f.sh lines after the shebang
  local hit="$1" name="$2" frag="$3"
  shift 3
  T=$(tree "$name")
  printf '%s\n' '#!/usr/bin/env bash' "$@" > "$T/.claude/skills/t/f.sh"
  check_fire "$name" "$frag" "$hit"
}

fire() { # $1 = name; $2 = rule fragment; $3.. = f.sh lines; the hit is the first, on line 2
  fire_at "2:$3" "$@"
}

clean() { # $1 = name; $2.. = f.sh lines after the shebang
  local name="$1"
  shift
  T=$(tree "$name")
  printf '%s\n' '#!/usr/bin/env bash' "$@" > "$T/.claude/skills/t/f.sh"
  run "$T"
  expect_code "$name passes the gate" 0
  expect_out "$name reports PASS" "RESULT: PASS"
}

fire_doc() { # $1 = name; $2 = rule fragment; $3.. = SKILL.md bash-block lines; the hit is on line 3
  local name="$1" frag="$2"
  shift 2
  T=$(tree "$name")
  printf '%s\n' '# t' '```bash' "$@" '```' > "$T/.claude/skills/t/SKILL.md"
  check_fire "$name" "$frag" "3:$1"
}

echo "--- 1. sed line in a script ---"
T=$(tree sed-line)
SED_LINE="x=\$(printf a | sed \"s/a:${bs}s*//\")"
printf '%s\n' '#!/usr/bin/env bash' "$SED_LINE" > "$T/.claude/skills/t/sed.sh"
run "$T"
expect_code "sed line fails the gate" 1
expect_out "finding names the sed line" "2:${SED_LINE}"

echo "--- 2. awk body line with no tool token ---"
T=$(tree awk-body)
AWK_LINE="  sub(/x:${bs}s*/, \"\", v)"
printf '%s\n' '#!/usr/bin/env bash' "awk '" '  { v = $0' "$AWK_LINE" '  print v }' "' /dev/null" \
  > "$T/.claude/skills/t/awk.sh"
run "$T"
expect_code "awk body line fails the gate" 1
expect_out "finding names the awk body line" "4:${AWK_LINE}"

echo "--- 3. SKILL.md bash block ---"
T=$(tree skill-doc)
DOC_LINE="sed 's/a${bs}s*//' f"
printf '%s\n' '# t' '```bash' "$DOC_LINE" '```' > "$T/.claude/skills/t/SKILL.md"
run "$T"
expect_code "SKILL.md block fails the gate" 1
expect_out "2b names the SKILL.md" "in .claude/skills/t/SKILL.md:"
expect_out "2b names the block line" "3:${DOC_LINE}"

echo "--- 4. clean input ---"
T=$(tree clean)
printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' "# no ${bs}s here" \
  "x=\$(printf 'a: b' | sed 's/a:[[:space:]]*//')" "echo \"\$x\" # ${bs}s trailing" \
  "awk '{ gsub(/[[:space:]]*\$/, \"\"); print }' /dev/null" > "$T/.claude/skills/t/clean.sh"
printf '%s\n' '# t' '```bash' "sed 's/a[[:space:]]*//' f" '```' > "$T/.claude/skills/t/SKILL.md"
run "$T"
expect_code "clean input passes the gate" 0
expect_out "clean input reports PASS" "RESULT: PASS"

echo "--- 5. a tree with no deploy/ (the helmup repo) ---"
T=$(tree no-deploy)
rmdir "$T/deploy"
run "$T"
expect_code "no deploy/ still passes the gate" 0
expect_out "no deploy/ reports PASS" "RESULT: PASS"

echo "--- 6. a tree with no .claude/hooks ---"
T=$(tree no-hooks)
rmdir "$T/.claude/hooks"
run "$T"
expect_code "missing .claude/hooks fails the gate" 1
expect_out "missing .claude/hooks is named" "no .claude/hooks here"

echo "--- 7. a tree with no scripts ---"
T=$(tree no-scripts)
rm "$T/.claude/skills/t/ok.sh"
run "$T"
expect_code "no scripts fails the gate" 1
expect_out "no scripts is named" "no scripts found"

# Pieces: every rule below scans this file too, so no construct is ever written whole.
D=declare G=grep S=sort M=map R=read H=helm

echo "--- 8. check 1: syntax ---"
fire_at ".claude/skills/t/f.sh" syntax "syntax errors under /bin/bash 3.2:" 'if true; then'

echo "--- 9. check 2: bash-4 and GNU-only constructs ---"
fire assoc "bash-4/GNU-only construct in" "${D} -A seen"
fire mapf "bash-4/GNU-only construct in" "${M}file -t l < f"
fire reada "bash-4/GNU-only construct in" "${R}array -t l < f"
fire pcre "bash-4/GNU-only construct in" "${G} -P x f"
fire pcre2 "bash-4/GNU-only construct in" "${G} -nP x f"
fire upper "bash-4/GNU-only construct in" 'echo "${name'"^^"'}"'
fire lower "bash-4/GNU-only construct in" 'echo "${name'",,"'}"'
clean c-assoc "# ${D} -A x" "${D} -a arr" "${G} -nE x f || true" '# echo "${name'"^^"'}"'

echo "--- 10. check 2: version and reverse ordering ---"
fire sortv "${S} -V is GNU-only (use" "${S} -V f"
fire sortrv "${S} -V is GNU-only (use" "${S} -rV f"
fire sortveol "${S} -V is GNU-only (use" 'v=$(ls | '"$S"' -V)'
fire sortrvn "${S} -V is GNU-only (use" "${S} -rVn f"
fire sortrveol "${S} -V is GNU-only (use" "ls | ${S} -rV"
fire sortrvparen "${S} -V is GNU-only (use" 'v=$(ls | '"$S"' -rV)'
fire sortrvsemi "${S} -V is GNU-only (use" "ls | ${S} -rV; echo"
fire sortrvpipe "${S} -V is GNU-only (use" "ls | ${S} -rV|head"
clean c-sortv "${S} -t. -k1,1nr f" "# ${S} -V f" "${S} -o x-rV.txt f"
fire sortr "-k modifiers AND a separate -r" "${S} -t. -k1,1n -r f"
fire sortreol "-k modifiers AND a separate -r" "ls | ${S} -t. -k1,1n -r"
clean c-sortr "${S} -t. -k1,1nr f" "${S} -k1,1 -r f" "# ${S} -t. -k1,1n -r f"

echo "--- 11. check 2: count fallback, heredoc capture, quiet pipe ---"
fire grepc "-c with a '" 'n=$('"$G"' -c x f || echo 0)'
fire grepnc "-c with a '" 'n=$('"$G"' -nc x f || echo 0)'
fire grepcn "-c with a '" 'n=$('"$G"' -cn x f || echo 0)'
clean c-grepc 'n=$('"$G"' -c x f || true)' '# n=$('"$G"' -c x f || echo 0)'
fire heredoc "heredoc inside a command substitution" 'x=$(cat <''<EOF' 'hi' 'EOF' ')'
clean c-heredoc 'n=$((1 << 2))' 'x=$(cat <<<"$v")' 'cat <''<EOF' 'hi' 'EOF' '# x=$(cat <''<EOF'
fire grepq "piped into ${G} -q" 'echo "$v" | '"$G"' -q x'
fire grepFq "piped into ${G} -q" 'printf %s "$v" | '"$G"' -Fq x'
fire grepquiet "piped into ${G} -q" 'echo "$v" | '"$G"' --quiet x'
fire grepsilent "piped into ${G} -q" 'echo "$v" | '"$G"' --silent x'
fire grepiq "piped into ${G} -q" 'echo "$v" | '"$G"' -i -q x'
clean c-grepq "${G} -q x <<<\"\$v\"" 'echo "$v" | '"$G"' x' '# echo "$v" | '"$G"' -q x'

echo "--- 12. check 2b: SKILL.md bash blocks ---"
fire_doc doc-assoc "runnable block of .claude/skills/t/SKILL.md" "${D} -A seen"
fire_doc doc-mapf "runnable block of .claude/skills/t/SKILL.md" "${M}file -t l < f"
fire_doc doc-reada "runnable block of .claude/skills/t/SKILL.md" "${R}array -t l < f"
fire_doc doc-pcre "runnable block of .claude/skills/t/SKILL.md" "${G} -P x f"
fire_doc doc-pcre2 "runnable block of .claude/skills/t/SKILL.md" "${G} -nP x f"
fire_doc doc-upper "runnable block of .claude/skills/t/SKILL.md" 'echo "${name'"^^"'}"'
fire_doc doc-lower "runnable block of .claude/skills/t/SKILL.md" 'echo "${name'",,"'}"'
fire_doc doc-sortv "BSD REJECTS it" "${S} -V f"
fire_doc doc-sortrv "BSD REJECTS it" "${S} -rV f"
fire_doc doc-sortveol "BSD REJECTS it" 'v=$(ls | '"$S"' -V)'
fire_doc doc-sortrvn "BSD REJECTS it" "${S} -rVn f"
fire_doc doc-sortrveol "BSD REJECTS it" "ls | ${S} -rV"
fire_doc doc-sortrvparen "BSD REJECTS it" 'v=$(ls | '"$S"' -rV)'
fire_doc doc-sortrvsemi "BSD REJECTS it" "ls | ${S} -rV; echo"
fire_doc doc-sortrvpipe "BSD REJECTS it" "ls | ${S} -rV|head"
fire_doc doc-grepq "piped into ${G} -q" 'echo "$v" | '"$G"' -q x'
expect_out "doc-grepq names the SKILL.md" "In .claude/skills/t/SKILL.md:"
fire_doc doc-grepFq "piped into ${G} -q" 'printf %s "$v" | '"$G"' -Fq x'
expect_out "doc-grepFq names the SKILL.md" "In .claude/skills/t/SKILL.md:"
fire_doc doc-grepquiet "piped into ${G} -q" 'echo "$v" | '"$G"' --quiet x'
expect_out "doc-grepquiet names the SKILL.md" "In .claude/skills/t/SKILL.md:"
fire_doc doc-grepsilent "piped into ${G} -q" 'echo "$v" | '"$G"' --silent x'
expect_out "doc-grepsilent names the SKILL.md" "In .claude/skills/t/SKILL.md:"
fire_doc doc-grepiq "piped into ${G} -q" 'echo "$v" | '"$G"' -i -q x'
expect_out "doc-grepiq names the SKILL.md" "In .claude/skills/t/SKILL.md:"

doc_hits() { # $1 = line prefix; prints one line per construct check 2b forbids
  printf "${1}%s\n" "${D} -A x" "${M}file -t l < f" "${R}array -t l < f" "${G} -P x f" \
    "${G} -nP x f" 'echo "${name'"^^"'}"' 'echo "${name'",,"'}"' "${S} -V f" \
    'echo "$v" | '"$G"' -q x'
}

T=$(tree doc-clean)
{
  printf '%s\n' '# t' '```bash'
  doc_hits '# '
  printf '%s\n' "${G} -q x <<<\"\$v\"" "${S} -t. -k1,1nr f" "${S} -o x-rV.txt f" '```' '```yaml'
  doc_hits ''
  printf '%s\n' '```' 'Prose:'
  doc_hits ''
} > "$T/.claude/skills/t/SKILL.md"
run "$T"
expect_code "doc-clean passes the gate" 0
expect_out "doc-clean reports PASS" "RESULT: PASS"

echo "--- 13. check 2c: unfiltered search ---"
fire_at ".claude/skills/t/f.sh" helm "${H} search repo' but never filters" "${H} search repo x -o json"
clean c-helm1 "${H} search repo x -o json" "jq '.[] | select(.\"name\" == \"r/x\")'"
clean c-helm2 "${H} search repo x -o json" "# smoke-check: ${H}-search-unfiltered ok — fixture"

echo "--- 14. check 3: top-level local ---"
fire_at ".claude/skills/t/f.sh:2: local x=1" local "top-level 'local'" 'local x=1'
fire_at ".claude/skills/t/f.sh:5: local x=1" local-after "top-level 'local'" 'f() {' '  :' '}' 'local x=1'
fire_at ".claude/skills/t/f.sh:3:   local x=1" local-indent "top-level 'local'" 'if true; then' '  local x=1' 'fi'
clean c-local 'f() {' '  local x=1' '}' 'function g {' '  local y=2' '}'

echo "--- 15. check 4: mirror drift ---"
T=$(tree mirror-drift)
mkdir -p "$T/.github" && cp -R "$T/.claude/skills" "$T/.github/"
printf '%s\n' 'echo drift' >> "$T/.github/skills/t/ok.sh"
check_fire mirror-drift "mirror drift" ".github/skills/t/ok.sh differ"
T=$(tree mirror-same)
mkdir -p "$T/.github" && cp -R "$T/.claude/skills" "$T/.github/"
run "$T"
expect_code "mirror-same passes the gate" 0
expect_out "mirror-same reports identical" "OK — mirrors identical"

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "every smoke-check rule: $FAILURES failure(s)"
  exit 1
fi
echo "every smoke-check rule: all assertions passed"
