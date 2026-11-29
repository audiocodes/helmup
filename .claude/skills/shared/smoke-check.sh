#!/usr/bin/env bash
# smoke-check.sh — portability + mirror linter for the skill scripts.
#
# Run after editing ANY script under .claude/skills/ or .claude/hooks/ (see
# CLAUDE.md Maintenance Rules). Exits non-zero with a findings list when something is
# wrong.
#
# deploy/ has its own copy of the script rules: deploy/lib/portability-check.sh.
#
# Checks:
#   1. `/bin/bash -n` (macOS bash 3.2) syntax pass on every script
#   2. Forbidden non-portable constructs (comments excluded):
#        declare -A            (bash 4+ associative arrays)
#        mapfile / readarray   (bash 4+)
#        grep -P               (GNU-only; BSD grep has no PCRE)
#        backslash-s in sed/grep/awk (BSD tools treat it literally)
#        case-conversion parameter expansions (bash 4+)
#        sort -V               (GNU-only version sort)
#        sort with -k modifiers plus a separate -r (BSD ignores the -r → sorts ASCENDING)
#        a heredoc inside a command substitution (bash 3.2 mis-parses apostrophes)
#        printf/echo piped into grep -q (SIGPIPE under pipefail reads as no match)
#   3. Top-level `local` (aborts under set -e on ANY bash — crude function-depth scan)
#   4. Mirror drift: .claude/skills must equal .github/skills (kept in sync every change)
#
# Portability: this script itself must run on macOS /bin/bash 3.2 and BSD userland.

set -euo pipefail

FINDINGS=0

note() {
  echo "FINDING: $*"
  FINDINGS=$((FINDINGS + 1))
}

ROOTS=""
for d in .claude/skills .claude/hooks; do
  [ -d "$d" ] || { echo "no $d here — run from the repo root"; exit 1; }
  ROOTS="$ROOTS $d"
done
SCRIPTS=$(find $ROOTS -name '*.sh' | sort)
[ -n "$SCRIPTS" ] || { echo "no scripts found — run from the repo root"; exit 1; }

echo "--- 1. bash 3.2 syntax check (/bin/bash -n) ---"
SYNTAX_FAILS=""
for s in $SCRIPTS; do
  if ! /bin/bash -n "$s" 2>/dev/null; then
    SYNTAX_FAILS="${SYNTAX_FAILS} ${s}"
  fi
done
if [ -n "$SYNTAX_FAILS" ]; then
  note "syntax errors under /bin/bash 3.2:${SYNTAX_FAILS}"
else
  echo "OK"
fi

    # SKILL.md files carry ```bash blocks that agents are instructed to RUN, so they are
# scripts in every sense that matters — a `sort -V` in one fails on BSD exactly as it
# would in a .sh. They used to be invisible here because this gate globs only *.sh, which
# is how a `sort -V` shipped in helm-values-migrate and hard-failed on macOS while
# reporting "no previous values file found".
#
# Each block is extracted with every NON-bash line blanked, so grep -n line numbers still
# point at the real SKILL.md line. bash -n is deliberately NOT run on these: the snippets
# carry <placeholders> and are not valid standalone scripts.
SKILL_DOCS=$(find .claude/skills -name 'SKILL.md' 2>/dev/null | sort)
EXTRACT_DIR=$(mktemp -d) || { echo "mktemp -d failed"; exit 1; }
trap 'rm -rf "$EXTRACT_DIR" 2>/dev/null || true' EXIT INT TERM

DOC_BLOCKS=""
for d in $SKILL_DOCS; do
  out="${EXTRACT_DIR}/$(printf '%s' "$d" | tr '/' '_')"
  awk '
    /^[[:space:]]*```[bB]ash/ { inb=1; print ""; next }
    /^[[:space:]]*```/        { if (inb) { inb=0; print ""; next } }
    { print (inb ? $0 : "") }
  ' "$d" > "$out"
  if grep -q '[^[:space:]]' "$out" 2>/dev/null; then
    DOC_BLOCKS="${DOC_BLOCKS} ${out}|${d}"
  fi
done

echo ""
echo "--- 2. forbidden constructs (comment lines excluded) ---"
CONSTRUCT_OK=true
for s in $SCRIPTS; do
  case "$s" in */smoke-check.sh) continue ;; esac   # skip self — patterns below would self-match
  hits=$(grep -nE 'declare -A|mapfile|readarray|grep -[A-Za-z]*P|\$\{[A-Za-z_][A-Za-z0-9_]*(\^\^|,,)\}' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "bash-4/GNU-only construct in ${s}:
${hits}"
  fi
  hits=$(grep -nE '^[^#]*\\s' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "backslash-s used in sed/grep/awk (BSD treats it literally) in ${s}:
${hits}"
  fi
  # `sort -V` is GNU-only. Worse, `sort -k1,1n ... -r` SILENTLY sorts ascending on BSD:
  # a trailing -r is ignored once any -k carries its own modifiers, so "latest version"
  # comes back as the oldest. Reverse must be a per-key modifier: -k1,1nr.
  hits=$(grep -nE 'sort[[:space:]][^|#]*(-V|-[A-Za-z]*V[A-Za-z]*([[:space:]]|$|[);|]))' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "sort -V is GNU-only (use -t. -k1,1nr -k2,2nr -k3,3nr for semver) in ${s}:
${hits}"
  fi
  hits=$(grep -nE 'sort[[:space:]][^|#]*-k[0-9]+,[0-9]+[a-z]+[^|#]*[[:space:]]-r([[:space:]]|$)' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "sort with -k modifiers AND a separate -r: BSD ignores the -r and sorts ASCENDING.
Use a per-key modifier instead (-k1,1nr). In ${s}:
${hits}"
  fi
  # `grep -c` prints "0" AND exits 1 on no match, so `|| echo 0` fires too and the caller
  # gets "0\n0" — which then breaks any [[ ]] arithmetic or JSON interpolation it feeds.
  # `|| true` is the correct fallback: grep -c has already printed the number.
  hits=$(grep -nE 'grep[[:space:]][^|#]*-[A-Za-z]*c[A-Za-z]*[[:space:]][^|#]*\|\|[[:space:]]*echo' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "grep -c with a '|| echo' fallback yields \"0\\n0\" (grep -c prints 0 AND exits 1).
Use '|| true', or a counter helper. In ${s}:
${hits}"
  fi
  # A heredoc opened INSIDE a command substitution. bash 3.2 mis-parses an apostrophe in
  # such a body: it reads the ' as an opening quote, never finds a closing one, and
  # swallows the rest of the FILE — so the script dies with "unexpected end of file" at
  # its last line, arbitrarily far from the text responsible. That is why this is a
  # forbidden CONSTRUCT and not left to check 1: rule 1 catches it only once the count is
  # already odd, and the count flips on an unrelated edit to a comment.
  #
  # Quoting the delimiter does NOT help (verified on 3.2.57) — the command-substitution
  # scanner runs before the heredoc is recognised. The fix is to stop capturing: redirect
  # the heredoc to a chosen fd, or emit it from a function and pipe that. Both cluster.sh
  # files and clone-remote.sh were converted when this rule was added.
  #
  # \$\([^( excludes arithmetic \$((...)) so a << left-shift is not a finding. The <<
  # must be bounded by a non-< on BOTH sides to exclude the <<< herestring: a trailing
  # [^<] alone is not enough, because ERE backtracking happily matches the 2nd and 3rd
  # < of <<< and reports every herestring in a command substitution.
  hits=$(grep -nE '\$\([^(].*[^<]<<[^<]' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "heredoc inside a command substitution: bash 3.2 reads an apostrophe in the body as
an opening quote and swallows the rest of the file. Redirect the heredoc (exec 3>&1; cat >&3
<<EOF) or emit it from a function and pipe it. Quoting the delimiter does not help. In ${s}:
${hits}"
  fi
  # Variable echoed into grep -q: grep exits early, the producer takes SIGPIPE, pipefail fails.
  hits=$(grep -nE '(printf|echo)[^|#]*\|[[:space:]]*grep[[:space:]]+([^|#]*[[:space:]])?(-[A-Za-z]*q|--quiet|--silent)' "$s" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    CONSTRUCT_OK=false
    note "printf/echo piped into grep -q: under pipefail grep exits on its first match, the producer
takes SIGPIPE and the test reads as no match. Use grep -q PATTERN <<<\"\$VAR\". In ${s}:
${hits}"
  fi
done
[ "$CONSTRUCT_OK" = true ] && echo "OK"

echo ""
echo "--- 2b. forbidden constructs inside SKILL.md bash blocks ---"
DOC_OK=true
for pair in $DOC_BLOCKS; do
  f="${pair%%|*}"; origin="${pair##*|}"
  hits=$(grep -nE 'declare -A|mapfile|readarray|grep -[A-Za-z]*P|\$\{[A-Za-z_][A-Za-z0-9_]*(\^\^|,,)\}' "$f" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    DOC_OK=false
    note "bash-4/GNU-only construct in a runnable block of ${origin}:
${hits}"
  fi
  hits=$(grep -nE 'sort[[:space:]][^|#]*(-V|-[A-Za-z]*V[A-Za-z]*([[:space:]]|$|[);|]))' "$f" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    DOC_OK=false
    note "sort -V is GNU-only and BSD REJECTS it — the block fails outright, and the next
line usually misreports that as 'nothing found'. Use -t. -k1,1nr -k2,2nr -k3,3nr (which
sorts DESCENDING, so pair it with head -1, not tail -1). In ${origin}:
${hits}"
  fi
  hits=$(grep -nE '^[^#]*\\s' "$f" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    DOC_OK=false
    note "backslash-s used in sed/grep/awk (BSD treats it literally) in ${origin}:
${hits}"
  fi
  hits=$(grep -nE '(printf|echo)[^|#]*\|[[:space:]]*grep[[:space:]]+([^|#]*[[:space:]])?(-[A-Za-z]*q|--quiet|--silent)' "$f" \
    | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$hits" ]; then
    DOC_OK=false
    note "printf/echo piped into grep -q: under pipefail grep exits on its first match, the producer
takes SIGPIPE and the test reads as no match. Use grep -q PATTERN <<<\"\$VAR\". In ${origin}:
${hits}"
  fi
done
[ "$DOC_OK" = true ] && echo "OK"

echo ""
echo "--- 2c. unfiltered 'helm search repo' ---"
# `helm search repo X` matches every entry whose name CONTAINS X — a keyword index, not an
# exact lookup, and -r cannot anchor it. Two shapes bite: a shorter alias for the same URL
# returns every version twice, and a sibling chart whose name extends this one leaks in.
# The fix is always to filter each entry on its own "name" field, so a file that searches
# must also mention "name" — or carry the opt-out marker below with a reason.
SEARCH_OK=true
for s in $SCRIPTS; do
  case "$s" in */smoke-check.sh) continue ;; esac
  grep -q 'helm search repo' "$s" 2>/dev/null || continue
  grep -q 'smoke-check: helm-search-unfiltered ok' "$s" 2>/dev/null && continue
  if ! grep -q '"name"' "$s" 2>/dev/null; then
    SEARCH_OK=false
    note "${s} calls 'helm search repo' but never filters results on an entry's exact
\"name\" — a shadow alias doubles every row and a sibling chart leaks in. Filter on \"name\",
or add the comment 'smoke-check: helm-search-unfiltered ok' with a reason."
  fi
done
[ "$SEARCH_OK" = true ] && echo "OK"

echo ""
echo "--- 3. top-level 'local' (crude function-depth scan) ---"
LOCAL_OK=true
for s in $SCRIPTS; do
  case "$s" in */smoke-check.sh) continue ;; esac
  hits=$(awk '
    /^[A-Za-z_][A-Za-z0-9_]*\(\)/ || /^function[[:space:]]/ { infunc = 1 }
    /^\}/                                                    { infunc = 0; next }
    !infunc && /^[[:space:]]*local[[:space:]]/               { print FILENAME ":" NR ": " $0 }
  ' "$s" || true)
  if [ -n "$hits" ]; then
    LOCAL_OK=false
    note "top-level 'local' (aborts under set -e on any bash) in:
${hits}"
  fi
done
[ "$LOCAL_OK" = true ] && echo "OK"

echo ""
echo "--- 4. mirror drift (.claude/skills vs .github/skills) ---"
if [ -d .github/skills ]; then
  drift=$(diff -rq .claude/skills .github/skills 2>/dev/null || true)
  if [ -n "$drift" ]; then
    note "mirror drift — every .claude/skills change must be applied to .github/skills too:
${drift}"
  else
    echo "OK — mirrors identical"
  fi
else
  echo "(no .github/skills mirror — skipped)"
fi

echo ""
if [ "$FINDINGS" -gt 0 ]; then
  echo "RESULT: FAIL — ${FINDINGS} finding(s)"
  exit 1
fi
echo "RESULT: PASS"
exit 0
