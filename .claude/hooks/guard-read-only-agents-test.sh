#!/usr/bin/env bash
# Behaviour suite for guard-read-only-agents.sh; run by .claude/contract-tests/readonlyguard.test.mjs.
# GUARD_HOOK overrides the hook under test, so a mutated copy can be checked against this suite.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
HOOK="${GUARD_HOOK:-$HERE/guard-read-only-agents.sh}"

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not installed; every payload in this suite is built with jq"
  exit 0
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/guard-ro.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
NL=$'\n'
FAILED=0
CASES=0

AGENT="helm-analyzer"
TASKF=""
TOOL="Bash"

payload() {
  jq -n --arg t "$TOOL" --arg c "$1" --arg a "$AGENT" \
    'if $a == "" then {tool_name: $t, tool_input: {command: $c}}
     else {tool_name: $t, agent_type: $a, tool_input: {command: $c}} end'
}

invoke() {
  local p
  p=$(payload "$1")
  (
    unset TASK_FILE
    [ -n "$TASKF" ] && export TASK_FILE="$TASKF"
    printf '%s' "$p" | bash "$HOOK"
  )
}

fail() {
  FAILED=$((FAILED + 1))
  echo "FAIL: $1"
}

expect_deny() {
  local name="$1" cmd="$2" got
  CASES=$((CASES + 1))
  got=$(invoke "$cmd")
  if ! printf '%s' "$got" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
    fail "$name — want a JSON deny, got: ${got:-<empty>}"
  fi
}

expect_deny_naming() {
  local name="$1" cmd="$2" needle="$3" got
  CASES=$((CASES + 1))
  got=$(invoke "$cmd")
  if ! printf '%s' "$got" | jq -e --arg n "$needle" \
    '.hookSpecificOutput.permissionDecision == "deny" and (.hookSpecificOutput.permissionDecisionReason | contains($n))' \
    >/dev/null 2>&1; then
    fail "$name — want a JSON deny naming [$needle], got: ${got:-<empty>}"
  fi
}

expect_silent() {
  local name="$1" cmd="$2" got
  CASES=$((CASES + 1))
  got=$(invoke "$cmd")
  if [ -n "$got" ]; then
    fail "$name — want no output, got: $got"
  fi
}

for k in chart-diff k8s-compat crd-requirements release-notes values-migrate; do
  printf '{"kind":"%s"}\n' "$k" > "$WORK/$k.json"
done
printf '{"kind":' > "$WORK/malformed.json"

# Must deny: the incident, for every read-only agent.
expect_deny_naming "incident shape" "helm template x ./c > /tmp/old.yaml" "/tmp/old.yaml"
for a in helm-upgrade helm-scout helm-k8s-compat helm-crd-analyzer; do
  AGENT="$a"
  expect_deny "incident shape as $a" "helm template x ./c > /tmp/old.yaml"
done
AGENT="helm-analyzer"

# Must deny: every redirect form.
expect_deny "append" "helm template x ./c >> /tmp/a"
expect_deny "clobber" "echo x >| /tmp/a"
expect_deny "both streams" "echo x &> /tmp/a"
expect_deny "both streams append" "echo x &>> /tmp/a"
expect_deny "stderr to file" "ls 2>/tmp/e"
expect_deny "fd 1 to file" "ls 1>/tmp/a"
expect_deny_naming "glued target" "ls >/tmp/a" "/tmp/a"
expect_deny "dup to a file name" "ls >&/tmp/a"
expect_deny "read-write open" "cat <> /tmp/a"
expect_deny "subshell redirect" "( helm template x ./c ) > f"
expect_deny "group redirect" "{ helm template x ./c; } > f"
expect_deny "exec redirect" "exec > /tmp/log"
expect_deny_naming "double-quoted target" 'helm template x ./c > "/tmp/x"' "/tmp/x"
expect_deny "variable target" 'echo x > "$OUT"'
expect_deny "redirect inside a pipeline" "helm template x ./c > /tmp/a | cat"

# Must deny: tee.
expect_deny "tee in a pipeline" "helm template x ./c | tee /tmp/a"
expect_deny "tee -a" "echo x | tee -a f"
expect_deny "sudo tee" "echo x | sudo tee f"
expect_deny "xargs tee" "echo f | xargs tee f"

# Must deny: heredoc into a file.
expect_deny "heredoc to /tmp" "cat > /tmp/x <<'EOF'${NL}body${NL}EOF"

# Must deny: write verbs, one case each.
expect_deny "cp" "cp a /tmp/b"
expect_deny "mv" "mv a b"
expect_deny "rm" "rm -f a"
expect_deny "rmdir" "rmdir d"
expect_deny "mkdir" "mkdir -p /tmp/s"
expect_deny "touch" "touch f"
expect_deny "ln" "ln -s a b"
expect_deny "truncate" "truncate -s 0 f"
expect_deny "install" "install -m 644 a b"
expect_deny "chmod" "chmod +x f"
expect_deny "chown" "chown me f"
expect_deny "mktemp" "mktemp"
expect_deny "mktemp in a substitution" 'x=$(mktemp)'
expect_deny "dd of=" "dd if=a of=/tmp/b"
expect_deny "verb by path" "/bin/rm f"
expect_deny "verb after a wrapper" "env A=1 rm f"
expect_deny "verb after a timeout" "timeout 5 cp a b"
expect_deny "verb after &&" "true && rm f"
expect_deny "verb in a case arm" 'case "$x" in a) rm f;; esac'
expect_deny "verb in a function body" "f() { rm x; }"

# Must deny: in-place editors.
expect_deny "sed -i" "sed -i s/a/b/ f"
expect_deny "sed -i ''" "sed -i '' s/a/b/ f"
expect_deny "sed -i.bak" "sed -i.bak s/a/b/ f"
expect_deny "sed -Ei" "sed -Ei s/a/b/ f"
expect_deny "sed -ni" "sed -ni p f"
expect_deny "sed -I (BSD)" "sed -I '' s/a/b/ f"
expect_deny "sed -I.bak (BSD)" "sed -I.bak s/a/b/ f"
expect_deny "sed --in-place" "sed --in-place s/a/b/ f"
expect_deny "sed continuation" "sed \\${NL}  -i s/a/b/ f"
expect_deny "perl -pi" "perl -pi -e s/a/b/ f"
expect_deny "yq -i" "yq -i .a=1 f"
expect_deny "yq --inplace" "yq --inplace .a=1 f"

# Must deny: in-place decompressors.
expect_deny "gunzip" "gunzip f.gz"
expect_deny "gunzip -c is still refused" "gunzip -c f.gz"
expect_deny "bunzip2" "bunzip2 f.bz2"
expect_deny "bzip2" "bzip2 f"
expect_deny "bzip2 -dc is still refused" "bzip2 -dc f"
expect_deny "gunzip by path" "/usr/bin/gunzip f"
expect_deny "xargs gunzip" "echo f | xargs gunzip"
expect_deny "find -exec gunzip" "find . -exec gunzip {} \\;"
expect_deny "gzip a file" "gzip f"
expect_deny "gzip -d" "gzip -d f.gz"
expect_deny "gzip -df on two files" "gzip -df a.gz b.gz"
expect_deny "gzip -k" "gzip -k f"
expect_deny "gzip -c after --" "gzip -d -- -c"
expect_deny "gzip -c after the first operand" "gzip f.gz -c"
expect_deny "gzip -S eats -c" "gzip -S -c f"
expect_deny "gzip -Sc is suffix c" "gzip -Sc f"
expect_deny "gzip -dSc is suffix c" "gzip -dSc f"
expect_deny "gzip --suffix eats -c" "gzip --suffix -c f"
expect_deny "gzip abbreviated --suf eats -c" "gzip --suf -c f"
expect_deny "gzip abbreviated --stdo is no proof" "gzip --stdo f"
expect_deny "gzip -d on stdin only (accepted over-refusal)" "echo x | gzip -d"
expect_deny "find -exec gzip -d ;" "find . -exec gzip -d {} \\;"
expect_deny "find -exec gzip +" "find . -exec gzip {} +"
expect_deny "gzip -c does not carry to the next command" "gzip -c a; gzip b"
expect_deny "gzip -c does not carry to the next -exec" "find . -exec gzip -c {} \\; -exec gzip {} \\;"
expect_deny_naming "gzip names the stdout remedy" "gzip -d f.gz" "gzip -dc"
expect_deny_naming "gunzip names the stdout remedy" "gunzip f.gz" "gzip -dc"
expect_deny "gzexe" "gzexe f"
expect_deny "znew" "znew f.Z"
expect_deny "zforce" "zforce g"
expect_deny "bzip2recover" "bzip2recover b.bz2"
expect_deny "gzip cluster with an expansion can become -S" "gzip -9\$X -c f"
expect_deny "gzip cluster with a quoted expansion" "gzip -d\"\$X\" -c f"
expect_deny "gzip cluster with \${X}" "gzip -d\${X}c f"
expect_deny "gzip cluster with a substitution" "gzip -d\$(printf S)c xc"
expect_deny "gzip cluster with a \$'' escape for S" "gzip -9\$'\\x53'c f"
expect_deny "gzip -c\$X (accepted over-refusal)" "gzip -c\$X f"
expect_deny "gzip quoted -c (accepted over-refusal)" "gzip \"-c\" f"
expect_deny "gzip -S value from an empty expansion" "gzip -S \$U -c f"
expect_deny "gzip --suffix value from an empty expansion" "gzip --suffix \$U -c f"
expect_deny "gzip --suffix= value that splits" "gzip --suffix=\$X -c f"
expect_deny "gzip -S value that is a [ glob" "gzip -S [ab] -c f"
expect_deny "GZIP assignment prefix" "GZIP=-S gzip -c f"
expect_deny "GZIP exported earlier" "export GZIP=-S; gzip -dc f.gz"
expect_deny "GZIP through env" "env GZIP=-S gzip -c f"
expect_deny "GZIP before find -exec gzip" "GZIP=-S find . -exec gzip -c {} \\;"
expect_deny "GZIP exported after gzip in a loop" "for i in 1 2; do gzip -c f; export GZIP=-S; done"
expect_deny "GZIP read into" "read GZIP; gzip -dc f.gz"
expect_deny "GZIP with zcat" "GZIP=-S zcat f.gz"
expect_deny "GZIP set by for under set -a" "set -a; for GZIP in -S; do gzip -c f; done"
expect_deny "GZIP set by \${:=} under set -a" "set -a; : \${GZIP:=-S}; gzip -c f"
expect_deny "GZIP set by glued printf -v under set -a" "set -a; printf -vGZIP -- -S; gzip -c f"
expect_deny "GZIP set under an -a cluster" "set -ea; : \${GZIP:=-S}; zcat f.gz"
expect_deny "GZIP set under set -o allexport" "set -o allexport; for GZIP in -S; do gzip -c f; done"
expect_deny "GZIP after the operand under set -k" "set -k; gzip -c f GZIP=-S"
expect_deny "GZIP after the operand under set -o keyword" "set -o keyword; gzip -c f GZIP=-S"
expect_deny "GZIP set by glued printf -v" "printf -vGZIP -- -S; gzip -c f"
expect_deny "GZIP brace-expanded export" "export GZ{IP,}=-S; gzip -c f"
expect_deny "printf GZIP word (accepted over-refusal)" "printf '%s\\n' GZIP; zcat f.gz"
expect_deny_naming "GZIP deny names the variable" "GZIP=-S gzip -c f" "sets GZIP"

# Must deny: find.
expect_deny "find -delete" "find . -delete"
expect_deny "find -exec cp" "find . -exec cp {} /tmp \\;"
expect_deny "find -fprint" "find . -fprint /tmp/l"
expect_deny "find -delete after -exec ;" "find . -exec true \\; -delete"
expect_deny "find -delete after -exec {} +" "find . -exec grep -l x {} + -delete"
expect_deny "find -exec wget" "find . -exec wget u \\;"
expect_silent "find -print after -exec ;" "find . -name '*.yaml' -exec grep -l x {} \\; -print"

# Must deny: fetchers that save files.
expect_deny "helm template --output-dir" "helm template x ./c --output-dir /tmp/o"
expect_deny "helm template --dependency-update" "helm template x ./c --dependency-update"
expect_deny "helm pull" "helm pull repo/c --version 1.0.0"
expect_deny "helm package" "helm package ./c"
expect_deny "helm dependency build" "helm dependency build ./c"
expect_deny "helm dep up" "helm dep up ./c"
expect_deny "curl -o" "curl -o /tmp/x u"
expect_deny "curl -sSLo" "curl -sSLo /tmp/x u"
expect_deny "curl -O" "curl -O u"
expect_deny "wget" "wget u"
expect_deny "wget -O file" "wget -O /tmp/x u"

# Must deny: substitutions inside double quotes are still lexed.
expect_deny "redirect in \$( ) in double quotes" 'echo "$(helm template x > /tmp/a)"'
expect_deny "redirect in backticks" 'echo `helm template x > /tmp/a`'

# Must deny: an unquoted-delimiter heredoc body runs its $( ) and backticks.
INCIDENT_SUB='$(helm template x ./c > /tmp/old.yaml)'
NESTED_SUB='$(cat'
QUOTE_IT="<<'EOF'"
expect_deny_naming "unquoted heredoc body substitution" "cat <<EOF${NL}${INCIDENT_SUB}${NL}EOF" "$QUOTE_IT"
expect_deny "unquoted heredoc body backticks" "cat <<EOF${NL}\`rm f\`${NL}EOF"
expect_deny "unquoted heredoc body substitution over lines" "cat <<EOF${NL}\$(${NL}cp a b${NL})${NL}EOF"
expect_deny "unquoted tab-stripped heredoc body" "cat <<-EOF${NL}	\$(rm f)${NL}	EOF"
expect_deny "unquoted heredoc body joins backslash-newline" "cat <<EOF${NL}x \\${NL}EOF${NL}'\$(cp a /tmp/b)'${NL}EOF"
expect_deny "unquoted heredoc body substitution never closes" "cat <<EOF${NL}\$(ls${NL}EOF"
expect_deny "heredoc inside an unquoted heredoc body" "cat <<EOF${NL}${NESTED_SUB} <<X${NL}X${NL})${NL}EOF"
expect_deny "heredoc body read only after the operator line's quote closes" "cat <<EOF; echo \"${NL}\"; cp a /tmp/b${NL}EOF${NL}\""
expect_silent "quoted heredoc body is inert" "cat <<'EOF'${NL}${INCIDENT_SUB}${NL}EOF"
expect_silent "double-quoted heredoc body is inert" "cat <<\"EOF\"${NL}${INCIDENT_SUB}${NL}EOF"
expect_silent "backslash heredoc body is inert" "cat <<\\EOF${NL}${INCIDENT_SUB}${NL}EOF"
expect_silent "unquoted heredoc body: only substitutions are live" "cat <<EOF${NL}a > b; it's \"q\" | tee x${NL}\$(date) \$((1 > 0)) \\\$(cp a b) \\\`rm f\\\`${NL}EOF"
expect_silent "unquoted heredoc body with an even backslash run" "cat <<EOF${NL}x \\\\${NL}EOF"

# Must deny: eval and a shell's -c hand the guard a string it cannot read.
expect_deny_naming "bash -c" 'bash -c "helm template x ./c > /tmp/old.yaml"' "eval or a shell's -c"
expect_deny "sh -c" "sh -c 'echo x > /tmp/a'"
expect_deny "dash -ec" "dash -ec 'x'"
expect_deny "zsh -c by path" "/bin/zsh -c x"
expect_deny "bash -o pipefail -c" "bash -o pipefail -c x"
expect_deny "xargs sh -c" "echo f | xargs sh -c 'x'"
expect_deny "find -exec sh -c" "find . -exec sh -c 'x' \\;"
expect_deny "eval" 'eval "echo x > /tmp/a"'
expect_deny "command eval" "command eval x"
expect_deny_naming "env -S hiding GZIP and gzip" "env -S 'GZIP=-S gzip -c f'" "env -S, eval or a shell's -c"
expect_deny "env -S hiding a verb" "env -S 'rm f'"
expect_deny "env -S glued" "env -S'rm f'"
expect_deny "env -S in a cluster" "env -iS 'rm f'"
expect_deny "env -S by path" "/usr/bin/env -S 'rm f'"
expect_deny "env -S after sudo" "sudo env -S 'rm f'"
expect_deny "env -S after xargs" "echo f | xargs env -S 'rm'"
expect_deny "env -S after -u NAME" "env -u X -S 'rm f'"
expect_deny "env --split-string=" "env --split-string='rm f'"
expect_deny "env abbreviated --split-string" "env --sp 'rm f'"
expect_deny "env single-quoted -S" "env '-S' 'rm f'"
expect_deny "env double-quoted -S" "env \"-S\" 'rm f'"
expect_deny "env escaped -S" "env \\-S 'rm f'"
expect_deny "env -S through an ANSI-C escape" "env -\$'\\x53' 'rm f'"
expect_deny "env option holding an expansion" "env -\$V 'rm f'"
expect_deny "env -P value is not the command" "env -P /bin rm f"
expect_silent "env assignment then a reader" "env A=1 helm template x ./c"
expect_silent "env -i" "env -i PATH=/x cat f"
expect_silent "env -u S" "env -u S cat f"
expect_silent "env -uS unsets S" "env -uS cat f"
expect_silent "env -C dir" "env -C /tmp cat f"
expect_silent "env -P path then a reader" "env -P /bin cat f"
expect_silent "env long option" "env --ignore-environment cat f"
expect_silent "a -c after the script is the script's" "bash x.sh -c foo"
expect_silent "bash -n on a script" "bash -n x.sh"

# Must deny: what the lexer cannot finish.
expect_deny "unterminated quote" "echo 'abc"
expect_deny "unterminated heredoc" "cat <<EOF${NL}body"
expect_deny "unclosed substitution" 'echo $(ls'
expect_deny "redirect with no target" "echo x >"

# Must deny: a target with a quote and a backslash still yields valid JSON.
expect_deny_naming "JSON-hostile target" "echo x > '/tmp/a\"b\\c'" '/tmp/a"b\c'

# CLI scope: the pod allowance must not leak.
expect_deny "CLI result.json" "echo x > upgrade/out/result.json"
expect_deny "CLI report heredoc" "cat > upgrade/out/report.md <<'EOF'${NL}x${NL}EOF"

# Pod scope: every kind refuses /tmp; the allowance is exact.
AGENT=""
for k in chart-diff k8s-compat crd-requirements release-notes; do
  TASKF="$WORK/$k.json"
  expect_deny_naming "pod $k /tmp" "helm template x ./c > /tmp/old.yaml" "upgrade/out/result.json"
done
TASKF="$WORK/chart-diff.json"
expect_deny "pod other file in out" "echo x > upgrade/out/other.json"
expect_deny "pod .tmp suffix" "echo x > upgrade/out/result.json.tmp"
expect_deny "pod dot-dot" "echo x > upgrade/out/../x"
expect_deny "pod dot-dot back in" "echo x > upgrade/out/../out/result.json"
expect_deny "pod mkdir out" "mkdir -p upgrade/out"
expect_deny "pod stderr to result" "echo x 2> upgrade/out/result.json"
expect_deny "pod tee to report" "echo x | tee upgrade/out/report.md"
expect_silent "pod heredoc result.json" "cat > upgrade/out/result.json <<'EOF'${NL}{\"a\": \"b -> c\"}${NL}EOF"
expect_silent "pod dot-slash report" "echo x > ./upgrade/out/report.md"
expect_silent "pod workspace report" "echo x > /workspace/upgrade/out/report.md"
expect_silent "pod append report" "echo x >> upgrade/out/report.md"
expect_silent "pod body line ending in a backslash" "cat > upgrade/out/report.md <<'EOF'${NL}a line \\${NL}EOF"
BIG=$(awk 'BEGIN { for (i = 0; i < 900; i++) printf "| row %d | text -> with > arrows, an apostrophe '"'"' and a \\ backslash |\n", i }')
start=$(date +%s)
expect_silent "pod 50KB heredoc report" "cat > upgrade/out/report.md <<'EOF'${NL}${BIG}${NL}EOF"
elapsed=$(( $(date +%s) - start ))
CASES=$((CASES + 1))
if [ "$elapsed" -gt 5 ]; then
  fail "pod 50KB heredoc took ${elapsed}s; the hook timeout would fail it open"
fi
expect_deny_naming "pod unquoted report heredoc runs a substitution" "cat > upgrade/out/report.md <<EOF${NL}# r${NL}\$(cp a /tmp/b)${NL}EOF" "$QUOTE_IT"
expect_deny "pod unquoted report heredoc runs backticks" "cat > upgrade/out/report.md <<EOF${NL}run \`rm f\` here${NL}EOF"
expect_silent "pod unquoted report heredoc" "cat > upgrade/out/report.md <<EOF${NL}# r -> \"x\" it's \$(date)${NL}EOF"
start=$(date +%s)
expect_silent "pod 50KB unquoted heredoc report" "cat > upgrade/out/report.md <<EOF${NL}${BIG}${NL}EOF"
elapsed=$(( $(date +%s) - start ))
CASES=$((CASES + 1))
if [ "$elapsed" -gt 5 ]; then
  fail "pod 50KB unquoted heredoc took ${elapsed}s; the hook timeout would fail it open"
fi
TASKF=""
AGENT="helm-analyzer"

# Must pass silently in scope: every bash block of the read-only agents' skills, as the agent runs it.
# helm-chart-extract is absent on purpose: it writes, and the read-only cards prohibit it.
for skill in helm-chart-diff helm-chart-discover helm-version-check helm-validate helm-crd-sources; do
  awk -v dir="$WORK" -v s="$skill" '
    /^```(bash|sh)[[:space:]]*$/ { n++; f = sprintf("%s/block-%s-%02d.sh", dir, s, n); inb = 1; next }
    inb && /^```[[:space:]]*$/ { inb = 0; close(f); next }
    inb { print > f }
  ' "$HERE/../skills/$skill/SKILL.md"
  blocks=0
  for f in "$WORK"/block-"$skill"-*.sh; do
    [ -f "$f" ] || continue
    blocks=$((blocks + 1))
    cmd=$(sed -E 's/<[A-Za-z][A-Za-z0-9_.:-]*>/\/x\/path/g' "$f")
    expect_silent "SKILL.md block $(basename "$f")" "$cmd"
  done
  CASES=$((CASES + 1))
  if [ "$blocks" -eq 0 ]; then
    fail "no bash blocks extracted from $skill SKILL.md"
  fi
done
CASES=$((CASES + 1))
if ! grep -l "scripts/changed-defaults.sh" "$WORK"/block-helm-chart-diff-*.sh >/dev/null 2>&1; then
  fail "the helm-chart-diff Step 2 changed-defaults call was not replayed"
fi
CASES=$((CASES + 1))
if ! grep -l "scripts/silent-noop.sh" "$WORK"/block-helm-chart-diff-*.sh >/dev/null 2>&1; then
  fail "the helm-chart-diff Step 2 silent-noop call was not replayed"
fi
CASES=$((CASES + 1))
if ! grep -l -- "--fallback-values" "$WORK"/block-helm-chart-diff-*.sh >/dev/null 2>&1; then
  fail "the helm-chart-diff Step 4 image-diff block was not replayed"
fi

# Must pass silently in scope: reads, dups, quoted operators.
expect_silent "process substitution" "diff <(helm template a ./o) <(helm template a ./n)"
expect_silent "stderr to null" "helm template x ./c 2>/dev/null"
expect_silent "all to null" "helm template x ./c >/dev/null 2>&1"
expect_silent "both to null" "ls &>/dev/null"
expect_silent "dup into pipe" "helm template x ./c 2>&1 | head"
expect_silent "dup to stderr" "echo x >&2"
expect_silent "fd 1 to 2" "echo x 1>&2"
expect_silent "close fd" "exec 3>&-"
expect_silent "tee to stderr" "echo x | tee /dev/stderr"
expect_silent "quoted gt in grep" "grep '^>' f"
expect_silent "quoted gt in awk" "awk '\$1 > 3' f"
expect_silent "gt in double quotes" 'echo "a > b"'
expect_silent "arithmetic command" "(( n > 3 ))"
expect_silent "arithmetic expansion" 'echo $(( n > 3 ))'
expect_silent "escaped gt in test" '[ "$a" \> "$b" ]'
expect_silent "gt in double brackets" '[[ $a > $b ]]'
expect_deny "redirect after ]]" "[[ -n x ]] > /tmp/a"
expect_silent "input redirect" "grep x < f"
expect_silent "here-string" 'cat <<< "x"'
expect_silent "input from a process substitution" 'while read -r l; do echo "$l"; done < <(git log --oneline)'
expect_deny "write inside an output process substitution" "exec 2> >(tee /tmp/log)"
expect_silent "heredoc body is not a command" "cat <<'EOF'${NL}a > /tmp/x; rm y${NL}EOF"
expect_silent "tab-stripped heredoc" "cat <<-EOF${NL}	a > /tmp/x${NL}	EOF"
expect_silent "sanctioned script" "bash .claude/skills/helm-chart-diff/scripts/image-diff.sh --old-chart a --new-chart b"
expect_silent "git diff" "git diff a..b"
expect_silent "helm show values" "helm show values r/c"
expect_silent "sed -n" "sed -n 1,5p f"
expect_silent "sed expression with an i" "sed -e 's/i/x/' f"
expect_silent "git clone (not refused; A41)" "git clone u upgrade/x"
expect_silent "curl to stdout" "curl -fsSL u"
expect_silent "curl -o /dev/null" "curl -s -o /dev/null -w '%{http_code}' u"
expect_silent "wget to stdout" "wget -qO- u"
expect_silent "command -v" "command -v rm"
expect_silent "comment with an apostrophe" "ls # it's fine > x"
expect_silent "redirect word inside single quotes" "echo 'a > /tmp/b'"

# Must pass silently in scope: decoding to stdout (skill replay blanks placeholders, so it cannot).
expect_silent "bzcat" "bzcat f.bz2"
expect_silent "base64 -d" "base64 -d f"
expect_silent "gzip -dc" "gzip -dc f.gz"
expect_silent "gzip -c" "gzip -c f"
expect_silent "gzip -cd" "gzip -cd f.gz"
expect_silent "gzip --stdout -d" "gzip --stdout -d f.gz"
expect_silent "gzip -d --to-stdout" "gzip -d --to-stdout f.gz"
expect_silent "gzip -9c" "gzip -9c f"
expect_silent "gzip -cd on two files after --" "gzip -cd -- a.gz b.gz"
expect_silent "gzip -S value then -dc" "gzip -S .x -dc f"
expect_silent "gzip -dc on two files" "gzip -dc a.gz b.gz"
expect_silent "zcat (not refused)" "zcat f.gz"
expect_silent "find -exec gzip -dc" "find . -name '*.gz' -exec gzip -dc {} \\;"
expect_silent "crd-sources decode through gzip -dc" "helm template r ./c --include-crds | awk -v cm='x' '{ print \$2 }' | base64 -d | gzip -dc | awk '{ print }'"
expect_silent "crd-sources decode through bzcat" "helm template r ./c --include-crds | awk -v cm='x' '{ print \$2 }' | base64 -d | bzcat | awk '{ print }'"
expect_silent "decoder lookup" "command -v base64 bzcat gzip"
expect_silent "gzip --silent -c" "gzip --silent -c f"
expect_silent "gzip --suffix value then -dc" "gzip --suffix .x -dc f"
expect_silent "gzip --suffix= literal value then -c" "gzip --suffix=.x -c f"
expect_silent "a GZIP-like name is not GZIP" "GZIPX=1 gzip -c f; export GZIP_OPT=1; zcat f.gz"
expect_silent "set -euo pipefail is not allexport" "set -euo pipefail; zcat f.gz"
expect_silent "set +a is not allexport" "set +a; gzip -dc f.gz"
expect_silent "a brace in an exported value" "export PATH=\${PATH}:/x; gzip -dc f.gz"
expect_silent "a brace in a printf word" "printf '%s' \"\${x}\"; zcat f.gz"

# Must be silent: out of scope.
AGENT=""
expect_silent "no agent, no task file" "helm template x > /tmp/a"
AGENT="helm-prepare"
expect_silent "write-capable agent helm-prepare" "helm template x > /tmp/a"
AGENT="helm-update-config"
expect_silent "write-capable agent helm-update-config" "helm template x > /tmp/a"
AGENT=""
TASKF="$WORK/values-migrate.json"
expect_silent "write-capable kind" "helm template x > /tmp/a"
TASKF="$WORK/absent.json"
expect_silent "missing task file" "helm template x > /tmp/a"
TASKF="$WORK/malformed.json"
expect_silent "malformed task file" "helm template x > /tmp/a"
TASKF=""
AGENT="helm-analyzer"
TOOL="Write"
expect_silent "non-Bash tool" "helm template x > /tmp/a"
TOOL="Bash"
CASES=$((CASES + 1))
got=$(printf '%s' '{"tool_name":"Bash","agent_type":"helm-analyzer","tool_input":' | bash "$HOOK")
if [ -n "$got" ]; then
  fail "malformed payload — want no output, got: $got"
fi

echo "guard-read-only-agents: $CASES cases, $FAILED failed"
[ "$FAILED" -eq 0 ]
