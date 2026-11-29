#!/usr/bin/env bash
# PreToolUse hook — Safety Invariant #2: no cluster mutations, ever.
#
# Denies, in EVERY posture (this hook ignores HELM_UPGRADE_APPROVAL entirely):
#   - kubectl, in any form inside an executor pod; outside one, anything but the read-only
#     queries of the lane below (ADR-0008 Amendment 1)
#   - helm install | upgrade | delete | uninstall | rollback
#   - helm status and helm get values | manifest | all | hooks | notes (they print Secret data)
#   - both helm rules also behind a wrapper, a VAR=value prefix, find -exec, eval or bash -c,
#     and inside a subshell, brace group or substitution — see dyn_runs_helm
#   - git push, EXCEPT the Gerrit review shape and the roadmap-only master push below
#   - any helm command carrying cluster-connection flags (--kubeconfig, --kube-context, ...),
#     except helm list | history | get metadata outside an executor pod
#   - tofu / terraform, except `version` and a `fmt` that writes no file (see tf_refusal)
#   - a program named by a variable or substitution ($X, ${X}, $(...), a backtick, or eval, env,
#     sudo, xargs or bash -c given one) — see DYN_LEXER; a variable as an argument is not refused
#   - find -exec {} as the program, and an ANSI-C word ($'...') in a git, helm, kubectl, oc, tofu
#     or terraform command other than a commit message
#   - xargs -I's replace string as the program or inside a reparsed string, and, in a pod,
#     source or . given a process substitution, a variable or stdin
#
# Why a hook and not just prose: CLAUDE.md says these are "prohibited in all agents and
# skills", but prohibition lived only in agent markdown. In the CLI that meant a human
# permission prompt (declining is a choice); inside an executor pod it meant nothing at
# all, because the pod runs with permissionMode=bypassPermissions and no human. A
# PreToolUse deny is evaluated BEFORE the permission mode, so it holds in both runtimes.
#
# The pod additionally has no kubectl binary, no kubeconfig and no service-account token
# (automountServiceAccountToken: false) — but helm IS installed, and "no credentials" is a
# weaker statement than "no capability". This closes the capability.
#
# ---------------------------------------------------------------------------
# ONE NARROW, DOCUMENTED EXCEPTION — see docs/adr/0008-dev-cluster-secret-allowance.md.
# Local dev needs one Secret in one namespace of a throwaway cluster refreshed
# unattended (the kubeconfig this Claude Code session sees other clusters through).
# This hook grants that, and NOTHING else, via an explicit `permissionDecision:
# allow` (never a bare fall-through — a fall-through still prompts interactively,
# which is not unattended) when ALL of the following hold:
#   1. TASK_FILE is UNSET. Every executor run sets TASK_FILE=/config/task.json
#      (internal/agentengine/claudeagent.go), so this allowance provably cannot
#      fire inside an agent executor pod, independent of anything below.
#   2. HELMSMAN_DEV_CONTEXTS names at least one context (env, else read from
#      $CLAUDE_PROJECT_DIR/.env — NEVER sourced, only grepped: sourcing a
#      gitignored file inside a security hook would execute whatever it holds).
#      Unset in both = every check below is skipped; behavior is identical to
#      before this exception existed.
#   3. The command carries an explicit `--context <name>` naming one of those
#      contexts. Ambient current-context is never trusted — that is the whole
#      prod footgun this guards against.
#   4. It carries `-n`/`--namespace` equal to HELMSMAN_DEV_NAMESPACE (default
#      "helmsman").
#   5. It matches one of a small set of EXACT shapes (see is_* functions below):
#      `kubectl config view` (file-only, never contacts a cluster — needs ONLY
#      condition 1, since its safety does not depend on the dev allowlist at
#      all; `config use-context` never matches this and stays denied — helmsman
#      never writes a kubeconfig), a standalone `create secret generic ...
#      --dry-run=client -o yaml` (client-side only, produces YAML on stdout),
#      a standalone `get secret|namespace` (read-only), or the exact two-segment
#      pipeline `create secret ... --dry-run=client -o yaml | kubectl ... apply
#      -f -` — the ONLY mutation this hook ever allows. A bare `apply -f -` is
#      NEVER allowed alone: stdin is invisible to this hook, so only pairing it
#      with the exact left-hand side above lets the pipeline's full effect be
#      determined from the visible command text.
# Known accepted gaps, same spirit as the one below: a dev context name that
# happens to also be a real cluster (mitigated by requiring the SECRET/NAMESPACE
# match too); `bash <script>` remains invisible to this hook (see the existing
# accepted gap at the bottom) — a script containing a denied verb still runs
# undetected, allowance or not.
#
# Portability: bash 3.2 / BSD userland (macOS) and Debian (executor image). No declare -A,
# no mapfile, no grep -P, no \s. jq preferred, python3 then sed as fallbacks.
#
# Fail-open by design: anything unrecognized exits 0 with no opinion, leaving the normal
# flow (a human prompt in the CLI, bypass mode in the pod) to govern. A hook that cannot
# parse its input must not block legitimate work.
#
# Except in an executor pod (TASK_FILE set), where no prompt and no human stand behind this hook:
# there its last pass (pod_shape, at the bottom) is an allowlist, so a command that is not one of
# the program shapes executor agents run is refused, naming what it refused, instead of passing
# with no opinion. That pass only adds denies, and it never runs outside a pod.
set -u

INPUT=$(cat)
[ -n "$INPUT" ] || exit 0

json_field() {
  # $1 = jq path, $2 = python/sed key
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$INPUT" | jq -r "$1 // empty" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    printf '%s' "$INPUT" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
k=sys.argv[1].split(".")
v=d
for p in k:
    if not isinstance(v,dict): sys.exit(0)
    v=v.get(p)
    if v is None: sys.exit(0)
print(v if isinstance(v,str) else "")
' "$2" 2>/dev/null
  else
    printf '%s' "$INPUT" | sed -n 's/.*"'"${2##*.}"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
  fi
}

TOOL_NAME=$(json_field '.tool_name' 'tool_name')
COMMAND=$(json_field '.tool_input.command' 'tool_input.command')

# Only shell commands can touch a cluster.
[ "$TOOL_NAME" = "Bash" ] || exit 0
[ -n "$COMMAND" ] || exit 0
# The executor-pod pass at the bottom judges the text as sent; the continuation block rewrites COMMAND.
POD_SRC="$COMMAND"

# json_reason TEXT
#   TEXT made safe inside a JSON string. A raw control byte, backslash or double quote in a reason
#   makes the whole decision unparseable, and the harness ignores a decision it cannot parse: a
#   deny that does not parse is no deny, and the command runs.
json_reason() {
  printf '%s' "$1" | LC_ALL=C tr '\001-\037\177' ' ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$(json_reason "$1")"
  exit 0
}

# CONT_READINGS=1 (set below) means COMMAND holds several readings of one command, joined: then an
# allow only RETURNS, so every deny after it still runs, and the command ends with no opinion.
CONT_READINGS=0
allow() {
  [ "$CONT_READINGS" -eq 0 ] || return 0
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"%s"}}\n' "$(json_reason "$1")"
  exit 0
}

# ---------------------------------------------------------------------------
# Time limit — executor pod only, before anything parses COMMAND.
#
# A hook that runs past Claude Code's hook timeout is killed, and that is a NON-blocking error: the
# tool call goes ahead as if this hook had said nothing. In a pod nothing else stands behind this
# hook (bypassPermissions), so a command too long to judge in time was a command that ran unjudged:
# a 100 KB heredoc took 19 s here at 1 CPU, 16 KB of `a|a|...` 31 s, and the pod's CPU request is
# 250m. settings.json now sets an explicit timeout on this hook; these two checks keep the hook
# well inside it, failing closed:
#   - GUARD_MAX_BYTES: a longer command is refused unread. Every pass below is at least linear in
#     the command's size, and the awk lexer and the continuation join cannot be interrupted, so the
#     size is what bounds them. Bytes, not characters: wc -c under LC_ALL=C.
#   - GUARD_BUDGET (pod_clock): a command still being judged after that many seconds is refused.
#     It is checked at the head of every per-segment loop, the part whose cost grows with the
#     number of `;&|` and newlines rather than bytes alone, and it covers a throttled CPU too.
# The user's own CLI sessions are not capped: a human permission prompt still stands behind them.
GUARD_MAX_BYTES=65536
GUARD_BUDGET=30
if [ -n "${TASK_FILE:-}" ]; then
  guard_bytes="$(printf '%s' "$COMMAND" | LC_ALL=C wc -c | tr -d ' ')"
  case "$guard_bytes" in
    ''|*[!0-9]*) deny "this guard could not measure the command's size, so it is refused (Safety Invariant #2)." ;;
  esac
  if [ "$guard_bytes" -gt "$GUARD_MAX_BYTES" ]; then
    deny "this command is $guard_bytes bytes; in an executor pod this guard refuses a command over $GUARD_MAX_BYTES bytes (Safety Invariant #2), because judging it could outlast the hook time limit, and a timed-out hook lets the command run unchecked. Split it: write a long file in parts, each under 60 KB, with cat > FILE <<'EOF' for the first and cat >> FILE <<'EOF' for the rest."
  fi
fi

# pod_clock: in a pod, refuse the command once GUARD_BUDGET seconds have passed (see above).
pod_clock() {
  [ -n "${TASK_FILE:-}" ] || return 0
  [ "$SECONDS" -lt "$GUARD_BUDGET" ] && return 0
  deny "this guard could not finish judging the command within ${GUARD_BUDGET}s, so it is refused (Safety Invariant #2): a timed-out hook would let it run unchecked. Split it into shorter commands with fewer ; & | and newlines."
}

# ---------------------------------------------------------------------------
# A program named by a variable or substitution — every posture, ahead of every allow.
#
# Every rule below reads the command as TEXT, so `X=kubectl; $X delete pod x`, `H=he; ${H}lm
# uninstall foo` or `echo delete pod x | xargs $Y` name no kubectl or helm a rule can match, and
# bash ran the mutation with no output from this hook. Matching the binary's name in an
# assignment (what tf_binds_bin does for tofu) does not close it: the name can be split across
# two variables, built by $(printf ...) or decoded from base64. So the program WORD itself is
# refused when it is computed at run time, whatever it would resolve to: a word holding `$` or a
# backtick ($X, "${X}", k$X, $(...), `...`, $'\x6b...'), eval given a word holding one, a wrapper
# that runs its arguments as a command (env, sudo, xargs, timeout, watch, exec, nohup, ...) given
# a non-assignment word holding one, and `bash|sh|zsh -c` given one. `time` and `coproc` count as
# wrappers, and the words after `find -exec|-execdir|-ok|-okdir` are checked as a command of
# their own. eval, `-c`, trap's action and watch's command (watch runs it through sh -c) reparse
# their argument as shell source, so for those a `$` or a
# backtick inside SINGLE quotes counts as well: `eval '$X delete pod x'` runs $X. So do a quoted
# `{` and an escaped `$`, backtick or `{`: `eval '{kubectl,delete} pod x'` and `eval \$X` reparse
# into a brace list or a variable, and a brace word anywhere in a shell's words is refused.
# Everywhere else quoted text stays data, so `xargs awk '{print $1}'` is not refused.
#
# The command is read by DYN_LEXER, a quote-aware awk pass, and never by splitting the raw text
# on `;|&` the way the rules further down do, because those splits cut inside quotes: a deny
# from them on `git commit -m "a; $X b"` or on a backtick in a heredoc'd Markdown report would
# refuse ordinary work everywhere this file is copied. The lexer joins backslash-newline
# continuations as bash does, masks single-quoted and $'...' text, ANSI and locale strings
# included, treats double-quoted text as one word that keeps its `$` (so "$X" as the program is
# still seen), reads $(...), backticks and <(...) as commands of their own, drops comments, keeps
# ${...} as one word while reading the $(...) and backticks inside it as commands of their own
# (`echo ${A:-$(helm uninstall foo)}`), with its own quotes, so `${A:-"}"}` ends at the last }
# (a single quote counts there only outside a double-quoted parent, as bash reads it), and skips
# the body of a heredoc whose delimiter is quoted (<<'EOF') —
# unless the line feeding it names a shell, eval, xargs or ssh (`cat <<'EOF' | bash`), whose body
# is then read as commands. In an UNQUOTED heredoc body only $(...), $((...)), ${...} and
# backticks run, so the whole body is lexed again in state "h", where only those and a backslash
# act: a quoted `)` no longer ends a $( early (`$(echo ')'; helm uninstall foo)`), a $( may span
# lines, and `\$(` stays data. The delimiter is parsed with its quotes, `<<-` strips leading tabs,
# and `<<` inside $((...)) or ((...)) is a shift, not a heredoc: each of those, read wrongly,
# would end a body later than bash does and hide the commands after it. Masking keeps letters,
# digits and `._/-` and marks each quote and backslash as %Q, so a quoted or escaped name ('env',
# "-exec", 'sh' '-c', e\nv) is still read as that name: masking it whole let `find . '-exec' $X`
# and `"env" $X` through. Quote marks are not simply dropped: `''#` would then open a comment.
# $"..." is read as "...". A word whose value cannot be read from its text, an unquoted brace
# list or $'...', is refused where it can name the program or a find/shell operator, and $'...'
# anywhere in a git, helm, kubectl, oc, tofu or terraform command ($'un\151nstall' spells
# uninstall), except as a commit message (-m $'a\nb', --message=$'...'). A quote mark or
# backslash that is itself quoted or escaped is marked %R: eval and -c reparse it as quoting, so
# `bash -c "he'l'm uninstall x"` and `eval he\"l\"m ...` run helm; the helm scan deletes %R there.
# After find -exec|-execdir|-ok|-okdir a program word holding {}, quoted or escaped ('{}', \{\})
# included, runs whatever file find matched (`find /usr/local/bin -name helm -exec {} uninstall
# foo \;`) and is refused. A git subcommand holding $, a substitution or an unquoted glob (`git $V
# origin ...`, `git pu?h ...`) is a verb no text rule sees and is refused; dyn_runs_helm does the
# same for helm's verb and get's subcommand. A program word whose glob matches a name this guard
# keys on (`/usr/local/bin/[h]elm`, `k?bectl`, `b?sh -c`) is refused as the first word, after a
# wrapper or find -exec, and inside an eval or -c string. A quoted * ? [ or ] lexes as %G before
# the char: live once eval or -c reparse it, so a git word with %G in their source is refused,
# and the glob checks read it there. Globs alone make a command lexed. `function f {`
# is read like `f() {`: the keyword and the name are skipped, so the body's program is checked.
# The shells are bash sh zsh dash ksh mksh fish ash yash posh rbash lksh.
# A brace list or range (`k{u,}bectl`, `k{u..u}bectl`, `git pu{s,}h`) spells a name no text
# rule sees, so a command holding `{` is read here too, and a brace word is refused in those
# places and anywhere in a git, helm, kubectl, oc, tofu or terraform command. Only bash's own
# range forms count as ranges ({a..z}, {1..9..2}), so `kubectl get pods -o jsonpath={..image}`
# stays allowed. busybox and toybox are dispatchers: the applet after them is the program.
# xargs -I R, -J R, -i[R] and --replace[=R], alone or in a cluster (-0I{}), put each input line
# wherever R stands, so R in the
# program word, after a nested wrapper (`xargs -I{} env {} uninstall x`), or anywhere after a
# shell, eval, watch, trap or source there is refused (dyn_xargs_word). R and each word compare in
# the lexer's alphabet: every other byte, a quoted one and a quoted quote mark (%R) read as q.
# In a pod, source or . whose file is a process substitution, a variable or stdin
# (`source <(printf 'helm uninstall x')`, `. "$F"`, `. /dev/stdin`), and a shell whose script is a
# process substitution or stdin (`bash <(...)`, `bash -`, `bash -s`), run code no rule reads and
# are refused, as are a shell fed <(...) by a redirection (`bash < <(...)`), a here-string
# (`bash <<< ...`) and generated --rcfile/--init-file code. Long options and -o/-O values are
# skipped first, so `bash --norc <(...)` counts.
#
# What it does NOT refuse, on purpose: a variable as an ARGUMENT (`foo $X`, `helm template x
# "$CHART"`, `cp "$A" "$B"`). foo does not run its argument as a program, and refusing every $
# argument, as the helmup plugin's guard does inside its own skill session, would refuse most
# shell work in every repo this file is copied to. `${CLAUDE_PLUGIN_ROOT}/bin/helmup-*` is read
# as a literal path, as the plugin's guard reads it: the helmup skill runs its helpers that way.
# `command -v|-V $X` only looks a name up and is not refused either.
#
# Known accepted over-refusals: `$X` as the first word of an unquoted heredoc body line is not
# refused (only substitutions are read there), but `timeout $T cmd`, `nice -n $N cmd`,
# `xargs -n $N cmd` and `eval "$(ssh-agent)"` are: once a wrapper is seen this cannot tell its
# option values from the command. Write the value literally. So are `bash -c 'echo $HOME'`,
# `bash -c '{ make; } 2>&1'`, `eval "echo \$HOME"` and `find . -exec sh -c 'cp "$1" x' _ {} \;`,
# whose source this does not parse: a $, backtick or { there may reparse into code. So is an
# unquoted brace list in a guarded command, e.g. `helm template x --set ports={80,443}`: bash
# expands it before helm sees it anyway; quote it. So are `trap 'cleanup $T' EXIT` and
# `watch 'ls | grep $X'` (use a function, or literal values), `xargs -I{} sh -c 'echo {}'`, a
# one-byte replace string beside a program holding q (`xargs -I% jq . %`: use -I{}), and in a pod
# `source "$VENV/bin/activate"` (name the path literally).
# Known accepted gaps: a script run as `bash <script>` (see the bottom of this file), a heredoc
# body fed to a shell the line does not name (`cat <<'EOF' > x;
# bash x`), and a variable that holds a find operator or a shell option (`find . $E $K`,
# `sh $C "$S"`): refusing a $ word there would refuse `find "$DIR" -name x` and `bash "$SCRIPT"`.
#
# Fails closed: when the command holds `$` or a backtick and awk cannot run, it is refused.
#
# Pod mode (awk -v pod=1, run only by the executor-pod pass at the bottom of this file; with pod
# unset every line below prints exactly what it printed before). Each command is printed as its
# lexed words, a GS byte (\035), then the same words as bash will pass them, quotes removed and
# backslashes resolved, each prefixed "x" and split by US (\037), a newline inside one written
# as RS (\036): pod_shape judges a program by the words bash runs, not by their masked form, so
# 'sys''tem' and sy\stem read as system there. `2>&1`, `>&2`, `&>f` and `>|f` stay one word, so
# their target is no command. A case pattern is dropped (`*)` is no glob program), a function
# definition prints `%F NAME` instead of a command NAME, an array literal's words are data, and
# `[[ ... ]]` stays one command whatever && || ( ) it holds. Where this reading and bash's could
# part, it prints `%E` and the pass refuses the command: a quote, $(, ${, backtick or ( still
# open at the end, a heredoc delimiter that is no plain word, a `;` or newline inside a case
# pattern, and a quoted $ or backtick inside ${...} (bash runs `${a['$(cmd)']}`). So do $[...],
# which is not modelled (`$[1<<E ]` read as a heredoc hid the lines after it), @P inside ${...},
# a quote or a lone ) inside $((...)) or ((...)) (bash then reads `$((id) )` as $( (id) ) and
# runs it), and inside backticks a comment, a backslash before $, ` or \, or a backtick inside
# quotes or a nested substitution: bash ends a backtick at its next unescaped backtick and strips
# those backslashes first, so `echo \`perl\`` inside one runs perl. `%V NAME` reports ${NAME:=v}
# and ${NAME[...]}, `%V !` an indirect ${!NAME:=v}, and `%M` the names inside $((...)) and
# ((...)), all of which can assign. Inside $'...' the raw channel keeps each escape as written
# (\x24), so a value whose decoded text is not its text can be refused.
DYN_LEXER='
function flush(k) { if (pod) { podflush(k); return } gsub(/%Q/, "", cur[k]); if (ctx[k] != "m" && ctx[k] != "v" && cur[k] ~ /[^ ]/) print cur[k]; cur[k] = "" }
function push(kind) { d++; ctx[d] = kind; pd[d] = 0; st[d] = "n"; cur[d] = ""; if (pod) { podclear(d); cn[d] = 0; if (kind == "b") nb++ } }
function pop() { if (pod && ctx[d] == "b") nb--; flush(d); d-- }
function addw(t) { cur[d] = cur[d] t; wd[d] = 0 }
function nm(c) { return index("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/-", c) ? c : "q" }
function gap() { if (pod) wend(); if (cur[d] != "" && substr(cur[d], length(cur[d]), 1) != " ") { cur[d] = cur[d] " "; if (pod) { rw[d] = rw[d] us; ws[d] = length(cur[d]) + 1; rws[d] = length(rw[d]) + 1 } } }
function addr(c) { if (c == "\n") c = rsep; else if (index(ctl, c)) c = " "; rw[d] = rw[d] c }
function poddyn(t) { gsub(/[=!<>]=/, "", t); return t ~ /\$[{]?[!#A-Za-z_0-9]*[}]?[ \t]*([-+*\/%&|^]|<<|>>)?=/ || t ~ /\$[{]?[!#A-Za-z_0-9]*[}]?[ \t]*(\+\+|--)/ || t ~ /(\+\+|--)[ \t]*\$/ }
function podclear(k) { cur[k] = ""; rw[k] = ""; ws[k] = 1; rws[k] = 1; cw[k] = 0; wd[k] = 0; dbr[k] = 0; arr[k] = 0; fnx[k] = 0; kl[k] = 0; krl[k] = 0; pp[k] = 0 }
function podflush(k,   a, b, nw, j, w, out, rout) {
  if (ctx[k] == "m") { w = cur[k]; if (poddyn(w)) print "%M %DYN"; gsub(/[^A-Za-z0-9_]+/, " ", w); if (w ~ /[A-Za-z_]/) print "%M " w }
  else if (ctx[k] == "v") { w = cur[k]; gsub(/%Q/, "", w); if (poddyn(w)) print "%M %DYN"; if (w ~ /=|[+][+]|--/) { sub(/^[!#]?[A-Za-z_][A-Za-z0-9_]*/, "", w); gsub(/[^A-Za-z0-9_]+/, " ", w); if (w ~ /[A-Za-z_]/) print "%M " w } }
  else {
    nw = split(cur[k], a, "[ ]"); split(rw[k], b, us); out = ""; rout = ""
    for (j = 1; j <= nw; j++) {
      if (a[j] == "") continue
      w = a[j]; gsub(/%Q/, "", w); if (w == "") w = "%Z"
      out = out (out == "" ? "" : " ") w; rout = rout (rout == "" ? "" : us) "x" b[j]
    }
    if (out != "") print out gs rout
  }
  podclear(k)
}
function cstate() { return cn[d] ? cst[d, cn[d]] : 0 }
# wend: the word just completed at depth d, for the case, function and [[ states (pod only).
function wend(   w, s1) {
  if (wd[d] || arr[d] || ctx[d] == "m" || ctx[d] == "v") return
  if (cur[d] == "" || substr(cur[d], length(cur[d]), 1) == " ") return
  wd[d] = 1; w = substr(cur[d], ws[d]); gsub(/%Q/, "", w); s1 = cstate()
  if (s1 == 2) { if (w == "esac" && ws[d] == 1) { cn[d]--; cw[d] = 1 } return }
  if (s1 == 1) {
    if (w == "in" && csub[d, cn[d]]) { cur[d] = substr(cur[d], 1, ws[d] - 1); rw[d] = substr(rw[d], 1, rws[d] - 1); flush(d); cst[d, cn[d]] = 2 }
    else csub[d, cn[d]] = 1
    return
  }
  if (fnx[d] == 1) { print "%F " w gs "x" substr(rw[d], rws[d]); cur[d] = substr(cur[d], 1, kl[d]); rw[d] = substr(rw[d], 1, krl[d]); fnx[d] = 2; return }
  fnx[d] = 0
  if (dbr[d]) { if (w == "]]") dbr[d] = 0; cw[d]++; return }
  if (cw[d] == 0) {
    if (w == "then" || w == "do" || w == "else" || w == "elif" || w == "if" || w == "while" || w == "until" || w == "{" || w == "!" || w == "time") { kl[d] = length(cur[d]); krl[d] = length(rw[d]); return }
    if (w == "function") { cur[d] = substr(cur[d], 1, kl[d]); rw[d] = substr(rw[d], 1, krl[d]); fnx[d] = 1; return }
    if (w == "case") { cn[d]++; cst[d, cn[d]] = 1; csub[d, cn[d]] = 0 }
    else if (w == "esac" && s1 == 3) cn[d]--
    else if (w == "[[" && substr(cur[d], ws[d]) == "[[") dbr[d] = 1
  }
  cw[d]++
}
function nextclose(j) { j++; while (substr(s, j, 1) == " " || substr(s, j, 1) == "\t") j++; if (substr(s, j, 1) != ")") return 0; nc = j; return 1 }
# podsep(c): ; & | in pod mode; 1 when it consumed the byte.
function podsep(c,   t, s1) {
  t = substr(cur[d], length(cur[d]), 1)
  if (c == "&" && (t == ">" || t == "<" || dbr[d] || (substr(s, i + 1, 1) == ">" && wstart()))) { addw("&"); addr("&"); return 1 }
  if (c == "|" && (t == ">" || dbr[d])) { addw("|"); addr("|"); return 1 }
  wend(); s1 = cstate()
  if (s1 == 2) { if (c == "|") gap(); else print "%E"; return 1 }
  if (s1 == 3 && c == ";" && (substr(s, i + 1, 1) == ";" || substr(s, i + 1, 1) == "&")) {
    flush(d); i++; if (substr(s, i, 1) == ";" && substr(s, i + 1, 1) == "&") i++
    cst[d, cn[d]] = 2; return 1
  }
  return 0
}
function podopen(   s1, lw, rn) {
  wend(); s1 = cstate()
  if (s1 == 2) { if (cur[d] ~ /[^ ]/) { pp[d]++; addw("("); addr("(") } return 1 }
  if (dbr[d]) { addw("("); addr("("); return 1 }
  if (fnx[d] == 2) { fnx[d] = 0; if (nextclose(i)) { i = nc; return 1 } }
  if (!wstart() && substr(cur[d], ws[d]) ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=$/) { arr[d] = 1; al[d] = length(cur[d]); arl[d] = length(rw[d]); aws[d] = ws[d]; arws[d] = rws[d]; return 1 }
  if (cw[d] == 1 && nextclose(i)) {
    lw = substr(cur[d], kl[d] + 1); rn = substr(rw[d], krl[d] + 1); gsub(/%Q/, "", lw); gsub(/ /, "", lw); gsub(us, "", rn)
    if (lw == "") return 0
    print "%F " lw gs "x" rn
    cur[d] = substr(cur[d], 1, kl[d]); rw[d] = substr(rw[d], 1, krl[d]); cw[d] = 0
    if (cur[d] != "") { cur[d] = cur[d] " "; rw[d] = rw[d] us }
    ws[d] = length(cur[d]) + 1; rws[d] = length(rw[d]) + 1; wd[d] = 1; i = nc; return 1
  }
  return 0
}
function podclose(   s1) {
  wend(); s1 = cstate()
  if (s1 == 2) { if (pp[d] > 0) { pp[d]--; addw(")"); addr(")") } else { podclear(d); cst[d, cn[d]] = 3 } return 1 }
  if (dbr[d]) { addw(")"); addr(")"); return 1 }
  if (arr[d]) { cur[d] = substr(cur[d], 1, al[d]); rw[d] = substr(rw[d], 1, arl[d]); ws[d] = aws[d]; rws[d] = arws[d]; arr[d] = 0; return 1 }
  return 0
}
function podnl(   s1) {
  wend(); s1 = cstate()
  if (s1 == 2) { if (cur[d] ~ /[^ ]/) print "%E"; if (nh > 0) i = bodies(i); return 1 }
  if (dbr[d] || arr[d]) { gap(); if (nh > 0) i = bodies(i); return 1 }
  return 0
}
function podv(j,   t) { t = substr(s, j, 80); if (t ~ /^![A-Za-z_][A-Za-z0-9_]*(\[.*\])?:?=/) print "%V !"; else if (match(t, /^[A-Za-z_][A-Za-z0-9_]*/) && substr(t, RLENGTH + 1) ~ /^(:?=|\[)/) print "%V " substr(t, 1, RLENGTH) }
function wstart() { return cur[d] == "" || substr(cur[d], length(cur[d]), 1) == " " }
function rawline(j,   a, b) {
  a = j; while (a > 1 && substr(s, a - 1, 1) != "\n") a--
  b = j; while (b < n && substr(s, b + 1, 1) != "\n") b++
  rla = a; rlb = b
  return substr(s, a, b - a + 1)
}
# feeds(j): whether the line holding j names a shell, cached per line: one line can hold 16k <<.
function feeds(j) {
  if (j >= ra && j <= rb) return rf
  rf = rawline(j) ~ /(^|[^A-Za-z0-9_.-])(bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh|eval|xargs|ssh|source)([^A-Za-z0-9_.-]|$)/
  if (j >= 1 && j <= n && substr(s, j, 1) != "\n") { ra = rla; rb = rlb } else { ra = 1; rb = 0 }
  return rf
}
function heredoc(j,   dash, w, c, q, e) {
  dash = 0
  if (substr(s, j, 1) == "-") { dash = 1; j++ }
  while (j <= n && (substr(s, j, 1) == " " || substr(s, j, 1) == "\t")) j++
  w = ""; q = 0
  while (j <= n) {
    c = substr(s, j, 1)
    if (c == sq || c == "\"") {
      q = 1; e = j + 1
      while (e <= n && substr(s, e, 1) != c) { w = w substr(s, e, 1); e++ }
      j = e + 1; continue
    }
    if (c == "\\") { q = 1; w = w substr(s, j + 1, 1); j += 2; continue }
    if (c == " " || c == "\t" || c == "\n" || c == ";" || c == "&" || c == "|" || c == "(" || c == ")" || c == "<" || c == ">") break
    w = w c; j++
  }
  if (pod && w !~ /^[A-Za-z0-9_.-]+$/) print "%E"
  if (feeds(j - 1)) q = 0
  else q = q ? 2 : 1
  nh++; hd[nh] = w; hq[nh] = q; ht[nh] = dash
  gap()
  return j - 1
}
function bodies(j,   k, e, ln, t, cmp, bd) {
  for (k = 1; k <= nh; k++) {
    if (hq[k] == 0) continue
    bd = ""
    while (j < n) {
      e = index(substr(s, j + 1), "\n")
      if (e == 0) { ln = substr(s, j + 1); t = n } else { ln = substr(s, j + 1, e - 1); t = j + e }
      cmp = ln
      if (ht[k]) sub(/^\t+/, "", cmp)
      j = t
      if (cmp == hd[k]) break
      if (hq[k] == 1) bd = bd ln "\n"
    }
    if (index(bd, "$") || index(bd, bq)) qs[++nq] = bd
  }
  nh = 0
  return j
}
# lexall(top): lex s; top "h" reads it as an unquoted heredoc body, where only \, $ and ` act.
function lexall(top) {
  n = length(s); d = 0; nb = 0
  st[0] = top; ctx[0] = "t"; pd[0] = 0; cur[0] = ""; nh = 0; ra = 1; rb = 0
  if (pod) { podclear(0); cn[0] = 0 }
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1); x = st[d]
    if (x == "h") {
      if (c == "\\") { i++; continue }
      if (c == bq) { push("b"); continue }
      if (c != "$") continue
      e = substr(s, i + 1, 1)
      if (e == "(" && substr(s, i + 2, 1) == "(") { i += 2; push("m") }
      else if (e == "(") { i++; push("p") }
      else if (e == "{") { i++; push("v"); vq[d] = 1; if (pod) podv(i + 1) }
      continue
    }
    if (x == "c") { if (c == "\n") { st[d] = "n"; i-- } continue }
    if (x == "s") { if (c == sq) { st[d] = "n"; addw("%Q"); continue } if (pod) { addr(c); if ((ctx[d] == "v" && (c == "$" || c == bq)) || (c == bq && nb > 0)) print "%E" } addw(c == "$" || c == bq || c == "{" ? "%D" : (c == "\\" || c == "\"" ? "%R" : (c == "*" || c == "?" || c == "[" || c == "]" ? "%G" c : nm(c)))); continue }
    if (x == "a") { if (c == "\\") { if (pod && nb > 0 && index("$\\" bq, substr(s, i + 1, 1))) print "%E"; i++; addw("q"); if (pod) { addr("\\"); addr(substr(s, i, 1)) } continue } if (c == sq) st[d] = "n"; else if (pod) { addr(c); if (c == bq && nb > 0) print "%E" } addw("q"); continue }
    if (c == "\\") { e = substr(s, i + 1, 1); i++; if (pod && nb > 0 && (e == "$" || e == bq || e == "\\")) print "%E"; if (e != "\n") { addw("%Q" (e == "$" || e == bq || e == "{" ? "%D" : (e == "\\" || e == "\"" || e == sq ? "%R" : nm(e)))); if (pod) { if (x == "d" && e != "$" && e != bq && e != "\"" && e != "\\") addr("\\"); addr(e) } } continue }
    if (c == "$") {
      e = substr(s, i + 1, 1)
      if (pod && e == "[") print "%E"
      if (e == "(" && substr(s, i + 2, 1) == "(") { addw("$S"); if (pod) addr("$"); i += 2; push("m"); continue }
      if (e == "(") { addw("$S"); if (pod) addr("$"); i++; push("p"); continue }
      if (e == "{") { addw("$B"); if (pod) addr("$"); i++; push("v"); vq[d] = (x == "d"); if (pod) podv(i + 1); continue }
      if (e == sq && x == "n") { addw("$A"); if (pod) { addr("$"); if (ctx[d] == "v") print "%E" } i++; st[d] = "a"; continue }
      if (e == "\"" && x == "n") { addw("%Q"); i++; st[d] = "d"; continue }
      addw("$"); if (pod) addr("$"); continue
    }
    if (c == bq) { if (ctx[d] == "b") { pop(); continue } if (pod && nb > 0) print "%E"; addw("$S"); if (pod) addr("$"); push("b"); continue }
    if (x == "d") { if (c == "\"") { st[d] = "n"; addw("%Q"); continue } addw(c == "{" ? "%D" : (c == sq ? "%R" : (c == "*" || c == "?" || c == "[" || c == "]" ? "%G" c : nm(c)))); if (pod) addr(c); continue }
    if (ctx[d] == "v") {
      if (c == sq && !vq[d]) { st[d] = "s"; continue }
      if (c == "\"") { st[d] = "d"; continue }
      if (pod && c == "@" && substr(s, i + 1, 1) == "P") print "%E"
      if (pod && (c != "}" || pd[d] > 0)) cur[d] = cur[d] c
      if (c == "{") pd[d]++
      else if (c == "}") { if (pd[d] > 0) pd[d]--; else pop() }
      continue
    }
    if (ctx[d] == "m") {
      if (pod && (c == sq || c == "\"")) print "%E"
      if (c == "(") pd[d]++
      else if (c == ")") { if (pd[d] > 0) pd[d]--; else { if (substr(s, i + 1, 1) == ")") i++; else if (pod) print "%E"; pop() } }
      else addw(c == " " || c == "\t" || c == "\n" ? " " : c)
      continue
    }
    if (c == sq) { st[d] = "s"; addw("%Q"); continue }
    if (c == "\"") { st[d] = "d"; addw("%Q"); continue }
    if (c == "#" && wstart()) { if (pod && (nb > 0 || dbr[d])) print "%E"; st[d] = "c"; continue }
    if (c == " " || c == "\t") { gap(); continue }
    if (c == "\n") { if (pod && podnl()) continue; flush(d); if (nh > 0) i = bodies(i); continue }
    if (c == ";" || c == "&" || c == "|") { if (pod && podsep(c)) continue; flush(d); continue }
    if (c == "(") {
      p = substr(s, i - 1, 1)
      if (p == "<" || p == ">") { addw("q"); if (pod) addr("("); push("p"); continue }
      if (pod && !dbr[d] && p != "" && index("@!+*?", p) && !wstart()) print "%E"
      if (pod && podopen()) continue
      if (substr(s, i + 1, 1) == "(" && wstart()) { flush(d); i++; push("m"); continue }
      flush(d); pd[d]++; continue
    }
    if (c == ")") {
      if (pod && podclose()) continue
      if (pd[d] > 0) { pd[d]--; flush(d); continue }
      if (ctx[d] == "p") { pop(); continue }
      flush(d); continue
    }
    if (c == "<" && substr(s, i + 1, 1) == "<" && substr(s, i + 2, 1) != "<" && substr(s, i - 1, 1) != "<") { if (pod && dbr[d]) print "%E"; i = heredoc(i + 2); continue }
    addw(c); if (pod) addr(c)
  }
  if (pod && (d > 0 || pd[0] > 0 || (top == "n" && st[0] != "n" && st[0] != "c"))) print "%E"
  for (; d >= 0; d--) flush(d)
}
{ s = s (NR > 1 ? "\n" : "") $0 }
END {
  sq = sprintf("%c", 39); bq = "`"; nq = 0
  if (pod) { us = sprintf("%c", 31); gs = sprintf("%c", 29); rsep = sprintf("%c", 30); ctl = ""; for (k = 1; k < 32; k++) if (k != 10) ctl = ctl sprintf("%c", k) }
  lexall("n")
  for (qi = 1; qi <= nq; qi++) { s = qs[qi]; lexall("h") }
}'

# dyn_glob_names PATTERN
#   True iff PATTERN holds a glob and, read as one, matches a program name this guard keys on:
#   /usr/local/bin/[h]elm, k?bectl or b?sh run what no text rule below can name.
dyn_glob_names() {
  local n
  case "$1" in
    *'*'*|*'?'*|*'['*) : ;;
    *) return 1 ;;
  esac
  for n in git helm kubectl oc tofu terraform bash sh zsh dash ksh mksh fish ash yash posh rbash lksh eval env sudo doas builtin exec nice nohup time coproc timeout xargs stdbuf setsid ionice watch command find busybox toybox; do
    case "$n" in
      $1) return 0 ;;
    esac
  done
  return 1
}

# dyn_reparse_globs WORD
#   True iff WORD, a string eval or -c reparses, holds a quoted-glob piece dyn_glob_names matches.
dyn_reparse_globs() {
  local w="$1" p ifs="$IFS"
  case "$w" in
    *%G*) : ;;
    *) return 1 ;;
  esac
  w="${w//[%]G/}"
  w="${w//[%]R/}"
  w="${w//[%]D/q}"
  IFS=q
  for p in $w; do
    IFS="$ifs"
    if dyn_glob_names "${p##*/}"; then
      return 0
    fi
    IFS=q
  done
  IFS="$ifs"
  return 1
}

# dyn_xargs_word WORD
#   One word after xargs, for dyn_runs_variable: reads xargs's options into its xa, xr and xn, then
#   status 1 iff the replace string xr stands where a program or a reparsed string is read.
dyn_xargs_word() {
  local v m o c
  v="${1//[%]D/q}"
  v="${v//[%]R/q}"
  v="${v//[%]G/}"
  m="${v//[!A-Za-z0-9._\/-]/q}"
  if [ -n "$xn" ]; then
    xn=""
    return 0
  fi
  if [ "$xa" -eq 2 ]; then
    xr="$m"
    xa=1
    return 0
  fi
  if [ "$xa" -eq 1 ]; then
    case "$v" in
      --replace|--replace=) xr="qq"; return 0 ;;
      --replace=*) xr="${m#--replaceq}"; return 0 ;;
      --max-args|--max-lines|--max-procs|--max-chars|--delimiter|--eof|--arg-file|--process-slot-var) xn=1; return 0 ;;
      --*) return 0 ;;
      -?*)
        # A cluster (-0I{}, -rn1) is read flag by flag up to the first option that takes a value.
        o="${v#-}"
        while [ -n "$o" ]; do
          c="${o%"${o#?}"}"
          o="${o#?}"
          case "$c" in
            I|J) if [ -n "$o" ]; then xr="${m:$((${#v} - ${#o}))}"; else xa=2; fi; return 0 ;;
            i) if [ -n "$o" ]; then xr="${m:$((${#v} - ${#o}))}"; else xr="qq"; fi; return 0 ;;
            n|L|P|s|d|E|a|R|S) [ -n "$o" ] || xn=1; return 0 ;;
            e|l) return 0 ;;
          esac
        done
        return 0 ;;
    esac
    xa=0
    [ -n "$xr" ] || return 0
    xpos=1
  fi
  [ -n "$xr" ] || return 0
  case "$m" in
    *"$xr"*) [ "$xpos" -eq 0 ] && [ "$xrun" -eq 0 ] || return 1 ;;
  esac
  [ "$xpos" -eq 1 ] || return 0
  case "$v" in
    -u|-g|-C|-n|-s|-k|-c|-p|-f|-o|-U|-h) xn=1; return 0 ;;
    -*|[A-Za-z_]*=*|[0-9]*) return 0 ;;
  esac
  case "${v##*/}" in
    env|sudo|doas|builtin|exec|nice|nohup|time|timeout|stdbuf|setsid|ionice|command|busybox|toybox) : ;;
    bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh|eval|watch|trap|source|.) xpos=0; xrun=1 ;;
    *) xpos=0 ;;
  esac
  return 0
}

# dyn_runs_variable LEXED-COMMAND
#   Status 0 iff one lexed simple command (DYN_LEXER output: words split by single spaces) runs
#   a program its text does not name, 2 iff a brace word may spell one — see the block comment
#   above for what counts; 1 otherwise.
dyn_runs_variable() {
  local w first="" wrapped=0 shell=0 shc=0 reparse=0 find=0 skipnext=0 guarded=0 msgnext=0 gitsub=0 gitskip=0
  local src=0 srcskip=0 xa=0 xr="" xn="" xpos=0 xrun=0
  set -f
  for w in $1; do
    if [ "$skipnext" -eq 1 ]; then
      skipnext=0
      continue
    fi
    # xargs -I R: R becomes each input line, so R where a program is read names an unseen program.
    if [ "$xa" -ne 0 ] || [ -n "$xr" ]; then
      dyn_xargs_word "$w" || { set +f; return 8; }
    fi
    # source <(...), source $F, . /dev/stdin: the code it runs is generated, so no rule reads it.
    if [ "$srcskip" -ne 0 ]; then
      # --rcfile and --init-file name startup code; a < redirection feeds the shell its script.
      if [ -n "${TASK_FILE:-}" ]; then
        case "$srcskip:$w" in
          [23]:'<q'*|2:-|2:/dev/stdin|2:/dev/fd/*|2:/proc/*/fd/*|2:*'$'*|2:*%D*) set +f; return 7 ;;
        esac
      fi
      srcskip=0
    elif [ "$src" -ne 0 ]; then
      case "$w" in
        -o|-O|+o|+O) srcskip=1 ;;
        --rcfile|--init-file) srcskip=2 ;;
        '<'|[0-9]'<') [ "$src" -eq 1 ] || srcskip=3 ;;
        '<<<'*) [ "$src" -eq 1 ] || [ -z "${TASK_FILE:-}" ] || { set +f; return 7; } ;;
        --rcfile=*|--init-file=*)
          if [ -n "${TASK_FILE:-}" ]; then
            case "${w#*=}" in
              '<q'*|-|/dev/stdin|/dev/fd/*|/proc/*/fd/*|*'$'*|*%D*) set +f; return 7 ;;
            esac
          fi ;;
        --*|+*) : ;;
        -*c*) src=0 ;;
        -*s*) [ "$src" -eq 1 ] || [ -z "${TASK_FILE:-}" ] || { set +f; return 7; } ;;
        -?*) : ;;
        *)
          if [ -n "${TASK_FILE:-}" ]; then
            case "$w" in
              '<q'*|-|/dev/stdin|/dev/fd/*|/proc/*/fd/*) set +f; return 7 ;;
              *'$'*|*%D*) [ "$src" -eq 2 ] || { set +f; return 7; } ;;
            esac
          fi
          src=0 ;;
      esac
    fi
    if [ -z "$first" ]; then
      # {sh,-c} expands to sh -c and k{u..u}bectl to kubectl: a brace list or range makes the
      # program word unreadable.
      case "$w" in
        *'{'*,*'}'*|*'{'?..?'}'*|*'{'?..?..*'}'*|*'{'*[0-9]..*[0-9]'}'*) set +f; return 2 ;;
      esac
      # find . -exec {} uninstall foo \; runs each file find matched as the program; so do '{}' and \{\}.
      if [ "$find" -eq 1 ]; then
        case "$w" in
          *'{}'*|*%D*) set +f; return 4 ;;
        esac
      fi
      while :; do
        case "$w" in
          "{"*|"!"*) w="${w#?}" ;;
          *) break ;;
        esac
      done
      [ -n "$w" ] || continue
      case "$w" in
        then|do|else|elif|if|while|until) continue ;;
        function) skipnext=1; continue ;;
        [A-Za-z_]*=*) continue ;;
        '<'|'>'|'>>'|'<>'|'>|'|'&>'|[0-9]'>'|[0-9]'>>'|[0-9]'<') skipnext=1; continue ;;
        '<'*|'>'*|'&>'*|[0-9]'>'*|[0-9]'<'*) continue ;;
        '$') first="$w"; continue ;;
        *'$'*) set +f; return 0 ;;
      esac
      if dyn_glob_names "${w##*/}"; then
        set +f
        return 6
      fi
      first="$w"
      case "${w##*/}" in
        # busybox find / toybox sh: the applet named next is the program.
        busybox|toybox) first="" ;;
        git) guarded=1; gitsub=1 ;;
        helm|kubectl|oc|tofu|terraform) guarded=1 ;;
        command) wrapped=2 ;;
        eval|watch|trap) wrapped=1; reparse=1 ;;
        xargs) wrapped=1; xa=1 ;;
        env|sudo|doas|builtin|exec|nice|nohup|time|coproc|timeout|stdbuf|setsid|ionice) wrapped=1 ;;
        bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh) shell=1; src=2 ;;
        source|.) src=1 ;;
        find) find=1 ;;
      esac
      continue
    fi
    # find -exec|-execdir|-ok|-okdir runs the words after it as a command of its own.
    # find stays set to the end of the segment: clearing it after the first clause let a
    # second one (find . -exec true {} \; -exec $X delete pod {} \;) run a variable unchecked.
    if [ "$find" -eq 1 ]; then
      case "$w" in
        -exec|-execdir|-ok|-okdir) first=""; wrapped=0; shell=0; shc=0; reparse=0; guarded=0; gitsub=0; gitskip=0; continue ;;
      esac
    fi
    # A brace list or $'...' word's value is not its text ({-exec,$X}, $'-exec', sh $'-c'), so
    # where a word can name the program or the operator that runs one, it is refused unread.
    # In a git/helm/kubectl/oc/tofu/terraform command a brace word can spell the subcommand the
    # text rules match (git pu{s,}h, helm un{install,}), so it is refused there anywhere.
    if [ "$guarded" -eq 1 ] || [ "$wrapped" -ne 0 ] || [ "$find" -eq 1 ] || [ "$shell" -eq 1 ]; then
      case "$w" in
        *'{'*,*'}'*|*'{'?..?'}'*|*'{'?..?..*'}'*|*'{'*[0-9]..*[0-9]'}'*) set +f; return 2 ;;
      esac
    fi
    if [ "$find" -eq 1 ] || { [ "$shell" -eq 1 ] && [ "$shc" -eq 0 ]; }; then
      case "$w" in
        *'$A'*) set +f; return 0 ;;
      esac
    fi
    # $'un\151nstall' spells a verb the text rules never see; a commit message is exempt.
    if [ "$guarded" -eq 1 ]; then
      case "$w" in
        -m'$A'*|--message='$A'*) : ;;
        *'$A'*) [ "$msgnext" -eq 1 ] || { set +f; return 3; } ;;
      esac
      msgnext=0
      case "$w" in
        -m|--message) msgnext=1 ;;
      esac
    fi
    # git $V origin ... and git pu?h ...: a subcommand that expands at run time is a verb no text
    # rule sees.
    if [ "$gitsub" -eq 1 ]; then
      if [ "$gitskip" -eq 1 ]; then
        gitskip=0
      else
        case "$w" in
          -C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env) gitskip=1 ;;
          -*) : ;;
          *)
            gitsub=0
            case "$w" in
              *'$'*|*'*'*|*'?'*|*'['*) set +f; return 5 ;;
            esac ;;
        esac
      fi
    fi
    if [ "$wrapped" -eq 2 ]; then
      # command -v / -V only looks a name up; any other command form runs its argument.
      case "$w" in
        -v|-V) set +f; return 1 ;;
      esac
      wrapped=1
    fi
    if [ "$wrapped" -eq 1 ]; then
      case "$w" in
        [A-Za-z_]*=*) : ;;
        *'$'*) set +f; return 0 ;;
        *)
          if dyn_glob_names "${w##*/}"; then
            set +f
            return 6
          fi
          case "${w##*/}" in
            eval|watch|trap) reparse=1 ;;
            xargs) xa=1 ;;
            source|.) src=1 ;;
            bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh) shell=1; src=2 ;;
            find) find=1 ;;
            git) guarded=1; gitsub=1 ;;
            helm|kubectl|oc|tofu|terraform) guarded=1 ;;
          esac ;;
      esac
    fi
    # %D is a quoted { or single-quoted $ or backtick, or an escaped $, backtick or {: data to
    # most programs, code to eval and -c, which reparse it (eval '{kubectl,delete} pod x').
    if [ "$shell" -eq 1 ]; then
      case "$w" in
        --*) : ;;
        -*c*) shc=1 ;;
        *'$'*|*%D*) [ "$shc" -eq 0 ] || { set +f; return 0; } ;;
      esac
    fi
    if [ "$reparse" -eq 1 ]; then
      case "$w" in
        *'$'*|*%D*) set +f; return 0 ;;
      esac
    fi
    # A quoted glob (%G) is live once eval or -c reparse it: git pu*h in their source is refused.
    if [ "$reparse" -eq 1 ] || { [ "$shell" -eq 1 ] && [ "$shc" -eq 1 ]; }; then
      case "$w" in
        *git*%G*|*%G*git*) set +f; return 5 ;;
      esac
      if dyn_reparse_globs "$w"; then
        set +f
        return 6
      fi
    fi
  done
  set +f
  return 1
}

# dyn_runs_helm LEXED-COMMAND
#   Status 0 iff one lexed simple command runs helm, as its program or after a wrapper, with a
#   mutation verb, status, or a get that prints Secret data; DH_WHY then holds the reason.
#   After a wrapper, find -exec, eval, watch or a shell's -c, any later word can be helm. For
#   eval, watch, env -S and -c a word is also split at each masked byte (q): their quoted string is one
#   lexed word that the shell reparses. Verbs count only after the helm word, so
#   `sudo install -m 0755 helm /usr/local/bin/helm` names no verb.
dyn_runs_helm() {
  local w p first="" wrapped=0 shell=0 find=0 reparse=0 envw=0 skipnext=0 helm=0 args="" split ifs="$IFS"
  DH_WHY=""
  set -f
  for w in $1; do
    if [ "$skipnext" -eq 1 ]; then
      skipnext=0
      continue
    fi
    if [ -z "$first" ]; then
      while :; do
        case "$w" in
          "{"*|"!"*) w="${w#?}" ;;
          *) break ;;
        esac
      done
      [ -n "$w" ] || continue
      case "$w" in
        then|do|else|elif|if|while|until) continue ;;
        function) skipnext=1; continue ;;
        [A-Za-z_]*=*) continue ;;
        '<'|'>'|'>>'|'<>'|'>|'|'&>'|[0-9]'>'|[0-9]'>>'|[0-9]'<') skipnext=1; continue ;;
        '<'*|'>'*|'&>'*|[0-9]'>'*|[0-9]'<'*) continue ;;
      esac
      first="$w"
      case "${w##*/}" in
        helm) helm=1 ;;
        busybox|toybox) first="" ;;
        eval|watch|trap) wrapped=1; reparse=1 ;;
        env) wrapped=1; envw=1 ;;
        command|sudo|doas|builtin|exec|nice|nohup|time|coproc|timeout|xargs|stdbuf|setsid|ionice) wrapped=1 ;;
        bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh) shell=1 ;;
        find) find=1 ;;
        *) set +f; return 1 ;;
      esac
      continue
    fi
    if [ "$helm" -eq 0 ] && [ "$wrapped" -eq 0 ]; then
      if [ "$find" -eq 1 ]; then
        case "$w" in
          -exec|-execdir|-ok|-okdir) wrapped=1 ;;
        esac
      elif [ "$shell" -eq 1 ]; then
        case "$w" in
          --*) : ;;
          -*c*) wrapped=1; reparse=1 ;;
        esac
      fi
      continue
    fi
    # env -S'helm uninstall x' and --split-string=... carry the string in the option's own word.
    if [ "$envw" -eq 1 ] && [ "$helm" -eq 0 ]; then
      case "$w" in
        --split-string=?*) w="${w#--split-string=}"; reparse=1 ;;
        --*) : ;;
        -*S?*) w="${w#*S}"; reparse=1 ;;
      esac
    fi
    split="$ifs"
    if [ "$reparse" -eq 1 ]; then
      w="${w//[%]D/q}"
      w="${w//[%]R/}"
      w="${w//[%]G/}"
      split=q
    fi
    IFS="$split"
    for p in $w; do
      IFS="$ifs"
      if [ "$helm" -eq 0 ]; then
        case "${p##*/}" in
          helm) helm=1 ;;
          env) envw=1 ;;
          eval|watch|trap) reparse=1 ;;
          bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh) shell=1 ;;
        esac
        # env -S splits its string into a command line.
        if [ "$envw" -eq 1 ]; then
          case "$p" in
            -S*|--split-string*) reparse=1 ;;
          esac
        fi
        if [ "$shell" -eq 1 ]; then
          case "$p" in
            --*) : ;;
            -*c*) reparse=1 ;;
          esac
        fi
      else
        case "$p" in
          install|upgrade|delete|uninstall|rollback)
            DH_WHY="helm $p is prohibited (Safety Invariant #2: no cluster mutations). This workflow is file-based: produce chart dirs and values files, never touch a release."
            set +f
            return 0 ;;
        esac
        args="$args $p"
      fi
      IFS="$split"
    done
    IFS="$ifs"
  done
  set +f
  [ "$helm" -eq 1 ] || return 1
  helm_parse " helm $args " || return 1
  # helm $V foo, helm get $S x, helm un*stall: the verb expands at run time to one no text rule sees.
  case "$HP_VERB" in
    *'$'*|*'*'*|*'?'*|*'['*) DH_WHY="a helm subcommand named by a variable, substitution or glob (helm \$V, helm get \$S, helm un*stall) is prohibited (Safety Invariant #2): it expands at run time to a verb this guard, reading text, never sees. Write the subcommand literally."; return 0 ;;
  esac
  if [ "$HP_VERB" = get ]; then
    case "$HP_SUB" in
      *'$'*|*'*'*|*'?'*|*'['*) DH_WHY="a helm subcommand named by a variable, substitution or glob (helm \$V, helm get \$S, helm un*stall) is prohibited (Safety Invariant #2): it expands at run time to a verb this guard, reading text, never sees. Write the subcommand literally."; return 0 ;;
    esac
  fi
  case "$HP_VERB" in
    status)
      DH_WHY="helm status is prohibited (Safety Invariant #2): it prints the chart's NOTES, which may echo a Secret value. Use helm list, helm history or helm get metadata."
      return 0 ;;
    get)
      case "$HP_SUB" in
        values|manifest|all|hooks|notes)
          DH_WHY="helm get $HP_SUB is prohibited (Safety Invariant #2): it prints chart-rendered content or user-supplied values, which carry Secret data. Use helm get metadata, helm history or helm list."
          return 0 ;;
      esac ;;
  esac
  return 1
}

# The plugin-root exemption holds only while the command does not assign CLAUDE_PLUGIN_ROOT itself.
dyn_root='s#\${CLAUDE_PLUGIN_ROOT}/bin/helmup-#/plugin-root/bin/helmup-#g;s#\$CLAUDE_PLUGIN_ROOT/bin/helmup-#/plugin-root/bin/helmup-#g'
case "$COMMAND" in
  *CLAUDE_PLUGIN_ROOT=*|*"export CLAUDE_PLUGIN_ROOT"*|*"read CLAUDE_PLUGIN_ROOT"*) dyn_root='s#^##' ;;
esac
# A command that may name helm is lexed too, for the wrapped-helm scan below helm_parse.
dyn_var=0
dyn_helm=0
case "$COMMAND" in
  *'$'*|*'`'*|*'{'*|*'*'*|*'?'*|*'['*) dyn_var=1 ;;
esac
dyn_bare="$(printf '%s' "$COMMAND" | tr -d "\"'\\\\\n")"
case "$dyn_bare" in
  *helm*) dyn_helm=1 ;;
esac
case "$dyn_bare" in
  *xargs*|*trap*|*watch*|*source*|*'<('*|*/dev/*|*/proc/*|*sh[[:space:]]*) dyn_var=1 ;;
esac
dyn_lexed=""
if [ "$dyn_var" -eq 1 ] || [ "$dyn_helm" -eq 1 ]; then
  dyn_lexed="$(printf '%s\n' "$COMMAND" | sed -e "$dyn_root" | awk "$DYN_LEXER" 2>/dev/null)" \
    || deny "this guard could not read a command holding \$, a backtick, a brace, a glob or the word helm (awk failed), so it is refused (Safety Invariant #2)."
fi
case "$dyn_var" in
  1)
    dyn_ifs="$IFS"
    IFS='
'
    set -f
    for dyn_cmd in $dyn_lexed; do
      IFS="$dyn_ifs"
      pod_clock
      dyn_rc=0
      dyn_runs_variable "$dyn_cmd" || dyn_rc=$?
      if [ "$dyn_rc" -eq 2 ]; then
        set +f
        deny "brace expansion ({a,b} or {a..b}) in a program name, after a wrapper, in find, before bash -c, or anywhere in a git, helm, kubectl, oc, tofu or terraform command is prohibited (Safety Invariant #2): bash expands it before running, so k{u,}bectl runs kubectl and this guard, reading text, cannot see that. Write the words out, or quote the braces."
      fi
      if [ "$dyn_rc" -eq 3 ]; then
        set +f
        deny "ANSI-C quoting (\$'...') in a git, helm, kubectl, oc, tofu or terraform command is prohibited (Safety Invariant #2): its value is not its text, so \$'un\\151nstall' spells uninstall where this guard reads none. Write the word out; a commit message (-m \$'...') is exempt."
      fi
      if [ "$dyn_rc" -eq 6 ]; then
        set +f
        deny "a program named by a glob (/usr/local/bin/[h]elm, k?bectl, b?sh) is prohibited (Safety Invariant #2): bash expands it to a name this guard, reading text, never sees. Call the program by its literal name."
      fi
      if [ "$dyn_rc" -eq 5 ]; then
        set +f
        deny "a git subcommand named by a variable, substitution or glob (git \$V ..., git pu?h ...) is prohibited (Safety Invariant #2): it expands at run time to a verb this guard, reading text, never sees. Write the subcommand literally."
      fi
      if [ "$dyn_rc" -eq 7 ]; then
        set +f
        deny "source, . or a shell given a process substitution, a variable or stdin (source <(...), . \$F, bash /dev/stdin) is prohibited in an executor pod (Safety Invariant #2): it runs generated code this guard never reads. Write the script to a file in the workspace and run that file."
      fi
      if [ "$dyn_rc" -eq 8 ]; then
        set +f
        deny "xargs -I, -i, -J or --replace with its replace string as the program, or inside a shell, eval, watch or trap string (xargs -I{} env {} ...) is prohibited (Safety Invariant #2): each input line becomes a program this guard, reading text, never sees. Name the program literally and pass {} as its argument."
      fi
      if [ "$dyn_rc" -eq 4 ]; then
        set +f
        deny "find -exec, -execdir, -ok or -okdir with {} as the program is prohibited (Safety Invariant #2): it runs whatever file find matched, and this guard, reading text, cannot see which. Name the program literally and pass {} as its argument."
      fi
      if [ "$dyn_rc" -eq 0 ]; then
        set +f
        deny "a program named by a variable or substitution (\$X, \${X}, \$(...), a backtick, or eval, env, sudo, xargs, timeout or bash -c given one) is prohibited (Safety Invariant #2): this guard reads commands as text, so it cannot tell what that runs. Call the program by its literal name, and pass a wrapper literal values."
      fi
      IFS='
'
    done
    set +f
    IFS="$dyn_ifs"
    ;;
esac

# ---------------------------------------------------------------------------
# Line continuations — every posture, before anything reads COMMAND.
#
# Bash deletes a backslash-newline before it splits words, so `k\` + newline + `ubectl delete
# pod x` runs kubectl and `helm \` + newline + `uninstall foo` runs uninstall, while every rule
# below saw `k` and `ubectl`, or a helm segment and a separate `uninstall` line, and said
# nothing. The command is therefore judged as up to three READINGS, joined by newlines into
# COMMAND: the naive join (every line ending in an odd run of backslashes joined to the next), a
# quote- and comment-aware join (bash never continues a comment or a single-quoted line), and
# the raw text (any join can hide a line bash runs on its own). Bash's own reading is always
# among them, so a deny that any one of them earns is kept. Extra readings only ever add
# segments, which is why no allow may come of them: CONT_READINGS makes allow() a no-op, and
# such a command ends with a deny or with no opinion. The same two joins as the helmup plugin's
# guard (hooks/guard-cluster.sh). Fails closed: if awk cannot produce a join, the command is
# refused.
cont_nl="$(printf '\n.')"
cont_nl="${cont_nl%.}"
case "$COMMAND" in
  *'\'"$cont_nl"*)
    cont_naive="$(printf '%s\n' "$COMMAND" | awk '{ if (match($0, /\\+$/) && RLENGTH % 2) { printf "%s", substr($0, 1, length($0) - 1) } else print }' 2>/dev/null)" \
      || cont_naive=""
    cont_aware="$(printf '%s\n' "$COMMAND" | awk '
      { s = s (NR > 1 ? "\n" : "") $0 }
      END {
        sq = sprintf("%c", 39); n = length(s); q = ""; com = 0; prev = "\n"; esc = 0; out = ""
        for (i = 1; i <= n; i++) {
          c = substr(s, i, 1)
          if (com) { if (c == "\n") com = 0; out = out c; prev = c; esc = 0; continue }
          if (q == sq) { if (c == sq) q = ""; out = out c; prev = c; esc = 0; continue }
          if (c == "\\") {
            d = substr(s, i + 1, 1); i++
            if (d == "\n") continue
            out = out c d; prev = d; esc = 1; continue
          }
          if (q != "") { if ((q == "\"" && c == "\"") || (q == "$" && c == sq)) q = ""; out = out c; prev = c; esc = 0; continue }
          if (c == sq) q = (prev == "$" && !esc) ? "$" : sq
          else if (c == "\"") q = "\""
          else if (c == "#" && index(" \t\n;|&()<>", prev)) com = 1
          out = out c; prev = c; esc = 0
        }
        print out
      }' 2>/dev/null)" || cont_aware=""
    if [ -z "$cont_naive" ] || [ -z "$cont_aware" ]; then
      deny "this guard could not join a backslash-newline continuation (awk failed), so the command is refused (Safety Invariant #2). Write it on one line."
    fi
    cont_raw="$COMMAND"
    COMMAND="$cont_naive"
    [ "$cont_aware" = "$cont_naive" ] || COMMAND="$COMMAND$cont_nl$cont_aware"
    COMMAND="$COMMAND$cont_nl$cont_raw"
    CONT_READINGS=1
    ;;
esac

# ---------------------------------------------------------------------------
# Dev-cluster Secret allowance (see the header comment for the full contract).

# read_env_or_file NAME
#   NAME's value from the environment if non-empty, else from
#   $CLAUDE_PROJECT_DIR/.env (last matching `export NAME=...` line, quotes
#   stripped) — grepped/sed'd, NEVER sourced. $name is always a hardcoded
#   literal at the two call sites below, never derived from $COMMAND or the
#   JSON input, so the eval indirection here has nothing attacker-controlled
#   to expand — it exists only because `${!name:-default}` combined-operator
#   indirection is bash-4.4+, and this file targets 3.2.
read_env_or_file() {
  local name="$1" val=""
  eval "val=\"\${${name}:-}\""
  if [ -n "$val" ]; then
    printf '%s' "$val"
    return 0
  fi
  if [ -n "${CLAUDE_PROJECT_DIR:-}" ] && [ -f "${CLAUDE_PROJECT_DIR}/.env" ]; then
    sed -n "s/^export[[:space:]]*${name}=//p" "${CLAUDE_PROJECT_DIR}/.env" \
      | tail -1 | sed -e 's/^"//' -e "s/^'//" -e 's/"$//' -e "s/'$//"
  fi
}

DEV_CONTEXTS="$(read_env_or_file HELMSMAN_DEV_CONTEXTS)"
DEV_NAMESPACE="$(read_env_or_file HELMSMAN_DEV_NAMESPACE)"
[ -n "$DEV_NAMESPACE" ] || DEV_NAMESPACE="helmsman"

# segment_norm SEGMENT
#   The same keep-set normalization as $norm below, applied to one segment:
#   " tok1 tok2 ... tokN " with padding so every pattern below matches on word
#   boundaries.
segment_norm() {
  printf ' %s ' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9_./:@=+,-' ' ')"
}

# context_allowed SEGMENT-NORM
#   True iff the segment carries `--context NAME` and NAME is one of the
#   space-separated names in DEV_CONTEXTS. Ambient current-context is never
#   trusted — this must be an explicit, visible flag.
context_allowed() {
  local segnorm="$1" name dc
  case "$segnorm" in
    *" --context "*) name="${segnorm#*" --context "}"; name="${name%% *}" ;;
    *) return 1 ;;
  esac
  [ -n "$DEV_CONTEXTS" ] || return 1
  for dc in $DEV_CONTEXTS; do
    [ "$name" = "$dc" ] && return 0
  done
  return 1
}

# namespace_allowed SEGMENT-NORM
#   True iff the segment carries `-n`/`--namespace` equal to DEV_NAMESPACE.
namespace_allowed() {
  local segnorm="$1" ns
  case "$segnorm" in
    *" -n "*) ns="${segnorm#*" -n "}"; ns="${ns%% *}" ;;
    *" --namespace "*) ns="${segnorm#*" --namespace "}"; ns="${ns%% *}" ;;
    *) return 1 ;;
  esac
  [ "$ns" = "$DEV_NAMESPACE" ]
}

# is_kubectl_config_view SEGMENT-NORM
#   `kubectl config view ...` — reads files only, never contacts a cluster.
#   `config use-context` never matches (different verb) and stays denied by
#   the blanket kubectl rule below; helmsman never writes a kubeconfig.
is_kubectl_config_view() {
  case "$1" in
    *" kubectl config view "*|*"/kubectl config view "*) return 0 ;;
  esac
  return 1
}

# is_create_secret_dry_run SEGMENT-NORM
#   `kubectl ... create secret generic ... --dry-run=client -o yaml` —
#   client-side only, produces YAML on stdout, touches no cluster by itself.
#   THREE SEPARATE case checks, deliberately not one `*A*B*C*` pattern: bash
#   3.2's glob matcher can fail a single case pattern with 3+ star-separated
#   literals (confirmed directly — `case " A B " in *" A "*" B "*)` does NOT
#   match on bash 3.2.57, though each two-literal pair matches fine on its
#   own). Chaining two-segment checks is what actually works on 3.2.
is_create_secret_dry_run() {
  case "$1" in
    *" create secret generic "*) : ;;
    *) return 1 ;;
  esac
  case "$1" in
    *" --dry-run=client "*) : ;;
    *) return 1 ;;
  esac
  case "$1" in
    *" -o yaml "*) return 0 ;;
  esac
  return 1
}

# is_get_secret_or_namespace SEGMENT-NORM
#   `kubectl ... get secret|namespace ...` — read-only preflight/verification.
is_get_secret_or_namespace() {
  case "$1" in
    *" get secret "*|*" get namespace "*) return 0 ;;
  esac
  return 1
}

# is_apply_stdin SEGMENT-NORM
#   `kubectl ... apply -f -` — reads a manifest from stdin. NEVER allowed on
#   its own (stdin is invisible here); only ever checked as the second half of
#   the exact two-segment pipeline below, where the first half already fixes
#   what stdin contains.
is_apply_stdin() {
  case "$1" in
    *" apply -f - "*) return 0 ;;
  esac
  return 1
}

# is_gerrit_review_push COMMAND
#   True iff COMMAND is EXACTLY a Gerrit review push and nothing else:
#   `git <remote> <src>:refs/for/<branch>[%opt,opt]` with the push verb.
#
#   Why this is not a hole in the blanket rule. refs/for/* is Gerrit's magic review
#   ref: it updates NO branch. It opens a change, or adds a patchset to one, which a
#   human still has to review and submit — so it is the one way to ASK for review from
#   the CLI, and it was the step the blanket deny made impossible while the shape that
#   actually lands code (a write to refs/heads/*) was indistinguishable from it. Every
#   landing shape stays denied: a branch push, a force push, a delete, a tag push,
#   --mirror, and %submit.
#
#   Five conditions, each load-bearing:
#     1. TASK_FILE UNSET — checked by the caller. Every executor run sets it
#        (internal/agentengine/claudeagent.go), so this allowance provably cannot fire
#        inside a pod, where there is no operator to review anything and the server owns
#        pushing. runner.ts keeps its own Bash(git push:*) deny rule for that runtime,
#        so the two floors agree rather than diverging. Same condition-1 argument as the
#        dev-cluster allowance above.
#     2. ONE SIMPLE COMMAND. No ';', '&', '|', newline, backtick, '$(', redirection or
#        line continuation: this hook reads only the visible text, so a chained or
#        substituted command could carry a second verb it cannot attribute to a side.
#     3. NO FLAGS AT ALL. --force, --force-with-lease, --delete, --mirror, --all,
#        --tags and -o each change what the push does; refusing every token starting
#        with '-' needs no allowlist and therefore stays complete as git grows new ones.
#     4. Exactly <remote> <refspec>, remote being a NAME. A URL remote would aim the
#        push at a server nobody configured, and "refs/for/" says nothing about which
#        host receives it.
#     5. The destination is refs/for/<branch>, and push options are a METADATA
#        allowlist. %submit LANDS THE CHANGE — precisely the operator decision this
#        exception exists to preserve — and %l=/%label= vote in the pusher's name. Both
#        are refused by not being on the list, as is any option Gerrit adds later that
#        nobody has reasoned about here. An unknown option is a visible deny naming it,
#        which is a one-line fix; the reverse default is a silent capability.
is_gerrit_review_push() {
  local cmd="$1"
  local tok bin key opt src dst branch
  local remote="" refspec="" spec="" opts="" prev_ifs=""
  local pos=0 extra=0
  local nl="$(printf '\n.')"
  nl="${nl%.}"

  # (2) one simple command — nothing chained, substituted or redirected.
  case "$cmd" in
    *";"*|*"&"*|*"|"*|*'`'*|*'$('*|*">"*|*"<"*|*'\'*) return 1 ;;
  esac
  case "$cmd" in
    *"$nl"*) return 1 ;;
  esac

  # Tokenize with globbing OFF: an unquoted '*' would otherwise expand against the
  # working directory and change the token count this validation depends on.
  set -f
  for tok in $cmd; do
    pos=$((pos + 1))
    if [ "$pos" -eq 1 ]; then
      bin="${tok##*/}"
      if [ "$bin" != "git" ]; then set +f; return 1; fi
      continue
    fi
    if [ "$pos" -eq 2 ]; then
      # The verb, kept as a variable comparison rather than a literal pair so this
      # file never contains the two-token phrase its own deny pattern matches.
      if [ "$tok" != "push" ]; then set +f; return 1; fi
      continue
    fi
    # (3) no flags, of any kind.
    case "$tok" in
      -*) set +f; return 1 ;;
    esac
    if [ -z "$remote" ]; then
      remote="$tok"
    elif [ -z "$refspec" ]; then
      refspec="$tok"
    else
      extra=1
    fi
  done
  set +f

  # (4) exactly two operands, and the remote is a name rather than a URL.
  [ "$extra" -eq 0 ] || return 1
  [ -n "$remote" ] || return 1
  [ -n "$refspec" ] || return 1
  case "$remote" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac

  # (5) <src>:<dst>[%opts]. sed rather than ${var%%...} so no pattern here has to
  # quote a literal '%' inside a parameter expansion — unambiguous on bash 3.2.
  spec="$(printf '%s' "$refspec" | sed 's/%.*$//')"
  opts="$(printf '%s' "$refspec" | sed -n 's/^[^%]*%//p')"
  src="$(printf '%s' "$spec" | sed 's/:.*$//')"
  dst="$(printf '%s' "$spec" | sed -n 's/^[^:]*://p')"

  # A refspec with no colon is a branch push by another name, so dst must be present.
  [ -n "$dst" ] || return 1
  [ -n "$src" ] || return 1
  # A leading '+' is a force update; it is excluded by this charset, not by a
  # separate test, so there is one place to get wrong instead of two.
  case "$src" in
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
  case "$dst" in
    refs/for/*) : ;;
    *) return 1 ;;
  esac
  branch="${dst#refs/for/}"
  [ -n "$branch" ] || return 1
  case "$branch" in
    *..*) return 1 ;;
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac

  if [ -n "$opts" ]; then
    prev_ifs="$IFS"
    IFS=',%'
    set -f
    for opt in $opts; do
      key="$(printf '%s' "$opt" | sed 's/=.*$//')"
      case "$key" in
        topic|t|hashtag|wip|ready|private|remove-private|cc|r|m|message|notify|publish-comments|base) : ;;
        *) set +f; IFS="$prev_ifs"; return 1 ;;
      esac
    done
    set +f
    IFS="$prev_ifs"
  fi
  return 0
}

# is_roadmap_file PATH
#   True iff PATH, as git prints it with default quoting, is a file the roadmap layout defines
#   (deployment's docs/roadmap/README.md): the v1 pair at docs/roadmap.{md,html}, the contract
#   and history beside the missions, the archived v1 pair, or a slug-named mission or umbrella
#   directly in missions/ or items/. Nothing else under docs/roadmap/ passes, because a direct
#   push skips review AND the roadmap check that would refuse a stray file: a source file there
#   runs in the next CI build (go test ./... compiles any package, a *.test.ts glob finds any
#   test) with nobody having read it, and a file an agent tool loads as instructions
#   (CLAUDE.md, AGENTS.md, GEMINI.md, matched case-insensitively on a macOS checkout) steers
#   every session that opens a mission beside it. A slug holds only lowercase letters, digits
#   and hyphens, so a nested path, a capital, a dot or a quoted name fails the same test.
#   [:lower:] and not a-z: bash 3.2 matches a range by the locale's collation, and under
#   en_US.UTF-8 [a-z] takes capitals.
is_roadmap_file() {
  local slug=""
  case "$1" in
    docs/roadmap.md|docs/roadmap.html) return 0 ;;
    docs/roadmap/README.md|docs/roadmap/history.md) return 0 ;;
    docs/roadmap/archive/v1/roadmap.md|docs/roadmap/archive/v1/roadmap.html) return 0 ;;
    docs/roadmap/missions/*.md) slug="${1#docs/roadmap/missions/}" ;;
    docs/roadmap/items/*.md) slug="${1#docs/roadmap/items/}" ;;
    *) return 1 ;;
  esac
  slug="${slug%.md}"
  case "$slug" in
    ''|*[![:lower:][:digit:]-]*) return 1 ;;
    claude|agents|gemini) return 1 ;;
  esac
  return 0
}

# is_roadmap_master_push COMMAND DIR
#   True iff COMMAND is EXACTLY `git <remote> <src>:refs/heads/master` with the push verb,
#   run in DIR, and every commit it would land changes only roadmap files (is_roadmap_file) —
#   nothing else.
#
#   Why a branch write is allowed here at all. The repo's standing rule is that a
#   roadmap-only change goes straight to master: no review job can verify it, and asking for
#   review of what nobody can review only queues it. Igor authorised exactly that shape on
#   21 Oct 2026, and on 22 Oct 2026 widened it to the files of the docs/roadmap/ layout, where
#   each repo keeps one file per mission (deployment's docs/roadmap/README.md), so planning
#   edits in different repos never collide. Everything that lands CODE stays denied, because the
#   decision rests on the commits' own file lists, read from git — never on the command text,
#   a commit subject or a branch name, which say what a push is meant to be rather than what
#   it carries.
#
#   Conditions, each load-bearing:
#     1. TASK_FILE UNSET — checked by the caller, the same condition 1 as both allowances
#        above: a pod has no operator who decided anything, and the server owns pushing.
#     2-4. ONE SIMPLE COMMAND, NO FLAGS, exactly a remote NAME and a refspec — the review
#        push's conditions 2-4 for the same reasons. No flags is also what keeps --force,
#        --delete, --tags and -o out; a '+' prefix is refused by the src charset below.
#     5. The destination is exactly refs/heads/master with no push options. Any other
#        branch has no such rule, and a '%' option is meaningless on a branch write.
#     6. DIR is the payload's cwd, and the hook FAILS CLOSED without it. The hook's own
#        working directory is not where the Bash tool runs, so reading git there would
#        judge a different repository's commits than the ones being pushed.
#     7. The range is <remote>'s tracking master..src: src resolves to a commit, descends
#        from the tracking ref (anything else is a rewrite, which the server would only
#        accept as a force), and holds no merge commit — a merge's
#        --name-only list is empty by default, so one would carry a whole branch of code
#        past the file check unseen. A STALE tracking ref only widens the range to commits
#        already on master, whose files then fail the check: it fails closed.
#     8. The range changes at least one path, and every one is a roadmap file. --no-renames, because with
#        rename detection a file moved INTO docs/roadmap.md is listed under its new name
#        only, and the code it came from leaves the tree unseen. Default path quoting stays
#        on, so a crafted name holding a newline cannot split into two allowed names.
is_roadmap_master_push() {
  local cmd="$1" dir="$2"
  local tok bin src dst path merges paths
  local remote="" refspec="" base="" prev_ifs=""
  local pos=0 extra=0
  local nl="$(printf '\n.')"
  nl="${nl%.}"

  # (2) one simple command.
  case "$cmd" in
    *";"*|*"&"*|*"|"*|*'`'*|*'$('*|*">"*|*"<"*|*'\'*) return 1 ;;
  esac
  case "$cmd" in
    *"$nl"*) return 1 ;;
  esac

  set -f
  for tok in $cmd; do
    pos=$((pos + 1))
    if [ "$pos" -eq 1 ]; then
      bin="${tok##*/}"
      if [ "$bin" != "git" ]; then set +f; return 1; fi
      continue
    fi
    if [ "$pos" -eq 2 ]; then
      if [ "$tok" != "push" ]; then set +f; return 1; fi
      continue
    fi
    # (3) no flags.
    case "$tok" in
      -*) set +f; return 1 ;;
    esac
    if [ -z "$remote" ]; then
      remote="$tok"
    elif [ -z "$refspec" ]; then
      refspec="$tok"
    else
      extra=1
    fi
  done
  set +f

  # (4) exactly a remote name and a refspec.
  [ "$extra" -eq 0 ] || return 1
  [ -n "$remote" ] || return 1
  [ -n "$refspec" ] || return 1
  case "$remote" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac

  # (5) <src>:refs/heads/master; the exact compare also refuses a '%' option.
  src="$(printf '%s' "$refspec" | sed 's/:.*$//')"
  dst="$(printf '%s' "$refspec" | sed -n 's/^[^:]*://p')"
  [ -n "$src" ] || return 1
  [ "$dst" = "refs/heads/master" ] || return 1
  case "$src" in
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac

  # (6) the repository the command runs in.
  [ -n "$dir" ] || return 1
  [ -d "$dir" ] || return 1

  # (7) a merge-free range on top of the remote's master.
  base="refs/remotes/${remote}/master"
  git -C "$dir" rev-parse -q --verify "${src}^{commit}" >/dev/null 2>&1 || return 1
  git -C "$dir" rev-parse -q --verify "${base}^{commit}" >/dev/null 2>&1 || return 1
  git -C "$dir" merge-base --is-ancestor "$base" "$src" >/dev/null 2>&1 || return 1
  merges="$(git -C "$dir" rev-list --merges "${base}..${src}" -- 2>/dev/null)" || return 1
  [ -z "$merges" ] || return 1

  # (8) only roadmap files.
  paths="$(git -C "$dir" -c core.quotePath=true log --no-renames --format= --name-only \
    "${base}..${src}" -- 2>/dev/null)" || return 1
  [ -n "$paths" ] || return 1
  prev_ifs="$IFS"
  IFS="$nl"
  set -f
  for path in $paths; do
    is_roadmap_file "$path" || { set +f; IFS="$prev_ifs"; return 1; }
  done
  set +f
  IFS="$prev_ifs"
  return 0
}

# split_cd_push CMD
#   True iff CMD is exactly `cd <dir> && <rest>`; sets CD_PUSH_DIR=<dir> and CD_PUSH_CMD=<rest>.
#   The two push exceptions then judge <rest> as their one simple command, and the roadmap
#   one reads git in <dir> instead of the payload's cwd.
#
#   Why this exists: the Bash tool resets its cwd to the session folder after every call, so
#   a push from another checkout could only be written as `cd <dir> && git push ...`, which
#   condition 2 refuses. The workaround was a wrapper script (`bash push.sh <dir>`), and
#   this hook sees only `bash push.sh` — every push it ran, a direct master push included,
#   skipped the roadmap file check entirely. Admitting the cd form brings those pushes back
#   in front of the checks; it widens nothing else, because cd changes only where the next
#   command runs, and that place is exactly what <dir> now tells the roadmap check.
#
#   Every condition fails closed, and each one is load-bearing:
#     - <dir> is ABSOLUTE. A relative path resolves through the real shell's CDPATH, which
#       this hook cannot see, so the hook could judge one repository while git pushes
#       another. An absolute path never consults CDPATH.
#     - <dir> is plain text: letters, digits and `_ . / @ + , = : -` only. A quote, `$`,
#       `~`, glob or space would make the shell's path differ from the text read here.
#     - <dir> exists as a directory now. A missing one makes the real `cd` fail and `&&`
#       skip the push, but judging a push against nothing is still not a yes.
#     - Exactly ONE `cd`, ONE argument (so no `cd -P`, no `cd -`) and ONE ` && `. <rest>
#       must itself pass condition 2, so a second chain, `||`, `;` or a pipe still denies.
#   Known limit: a `cd` alias or function in the user's shell profile is invisible here.
split_cd_push() {
  local cmd="$1" rest path
  CD_PUSH_DIR=""
  CD_PUSH_CMD=""
  case "$cmd" in
    "cd "*) ;;
    *) return 1 ;;
  esac
  rest="${cmd#cd }"
  path="${rest%% *}"
  rest="${rest#"$path"}"
  case "$rest" in
    " && "*) rest="${rest# && }" ;;
    *) return 1 ;;
  esac
  case "$path" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$path" in
    *[!A-Za-z0-9_./@+,=:-]*) return 1 ;;
  esac
  [ -d "$path" ] || return 1
  CD_PUSH_DIR="$path"
  CD_PUSH_CMD="$rest"
  return 0
}

# git_option_push SEGMENT-NORM
#   True iff SEGMENT-NORM (one command segment, keep-set normalized) holds a git invocation
#   with one or more GLOBAL options — `git -C dir`, `git --git-dir=x`, `git -c k=v`,
#   `git --no-pager` — followed anywhere later in the segment by the word push, or a git
#   carrying an inline alias definition (`-c alias.*`, `--config-env alias.*`).
#
#   Why this exists: the push check below matches the literal text "git push", so any token
#   between the two words walked a direct `refs/heads/master` push straight past it. That is
#   not hypothetical — it is how one landed on 21 Oct 2026, and nothing errored: the push
#   simply succeeded. Both permitted shapes (review push, roadmap push) are flag-free by
#   their own conditions, so a push behind a global option is never one of them and is
#   denied outright rather than handed to those parsers.
#
#   It fails CLOSED past the first option on purpose. Normalization turns quotes into
#   spaces, so `git -C "my dir" push` arrives as `git -C my dir push`: a scan that stopped
#   at the first non-option word would read `dir` as the subcommand and allow the push.
#   So once a git has an option, every later word of that segment is searched for push.
#   The cost is a false deny on `git -C dir log --grep push` or `git -c k=v commit -m push`
#   (cd into the repository instead); the gain is that no quoting of an option value hides
#   a push. The search stays inside the segment (`;`, `&`, `|`, newline), so a push word in
#   a following command is not counted. A bare `git push` (no option) is left to the
#   literal check below, which owns the two exceptions. An inline alias is refused whatever
#   its name, because `-c alias.p=push p` (or `!` for any shell) runs a push under a word
#   this scan never sees. Known limit, same as the rest of this hook: an alias already in a
#   config file, or a script that calls git, is invisible here.
git_option_push() {
  local tok state=0 seen=0 vopt="" prev_ifs="$IFS"
  IFS=$' \t\n'
  set -f
  for tok in $1; do
    case "$state" in
      0)
        case "$tok" in git|*/git) state=1; seen=0 ;; esac ;;
      1)
        case "$tok" in
          --config-env=alias.*) set +f; IFS="$prev_ifs"; return 0 ;;
          -C|-c|--git-dir|--work-tree|--namespace|--config-env) state=2; seen=1; vopt="$tok" ;;
          -*) seen=1 ;;
          git|*/git) seen=0 ;;
          *)
            if [ "$seen" -eq 1 ]; then
              state=3
              case "$tok" in push) set +f; IFS="$prev_ifs"; return 0 ;; esac
            else
              state=0
            fi ;;
        esac ;;
      2)
        case "$vopt:$tok" in
          -c:alias.*|--config-env:alias.*) set +f; IFS="$prev_ifs"; return 0 ;;
        esac
        state=1 ;;
      3)
        case "$tok" in push) set +f; IFS="$prev_ifs"; return 0 ;; esac ;;
    esac
  done
  set +f
  IFS="$prev_ifs"
  return 1
}

# ---------------------------------------------------------------------------
# Read-only cluster queries — docs/adr/0008-dev-cluster-secret-allowance.md, Amendment 1.
#
# Outside an executor pod (TASK_FILE unset, the same condition 1 as both allowances above), a
# kubectl or helm command that only READS cluster state and cannot print Secret content is
# explicitly allowed. Inside a pod nothing changes: kubectl stays denied in every form, helm with
# a connection flag stays denied, and runner.ts keeps its own Bash(kubectl:*) rule, so the two
# floors still agree. The lane is an ALLOW-list of verbs, because almost every kubectl verb that
# is not on it either mutates (apply, delete, edit, patch, scale, rollout, label, annotate, drain,
# cordon, taint), reaches into a workload (exec, cp, attach, port-forward, proxy, run, debug), or
# can print what a Secret holds (logs, cluster-info dump). What it admits:
#   kubectl get | describe | explain | api-resources | api-versions | version | top | events,
#           auth can-i | whoami, config current-context | get-contexts | get-clusters | view,
#           and cluster-info with no subcommand;
#   helm    list | ls | history | hist, and get metadata.
# Refused even on those verbs, because each one reaches Secret data or a credential by another
# road: a Secret named as the type (secret, secrets, secret/x, secrets.v1., a comma list holding
# one, in any case); --raw (an arbitrary API path, and config view's unredacted credentials);
# --flatten (config view inlines the credential data); --as / --as-group / --as-uid
# (impersonation); --token / --username / --password / --client-key / --client-certificate /
# --server / -s (a credential or a server nobody configured); -f / -k (the kinds a manifest names
# are invisible here, Secrets included); helm --kube-token / --kube-as-user / --kube-as-group /
# --kube-apiserver. helm status and helm get values | manifest | all | hooks | notes print
# chart-rendered content — rendered Secrets, user-supplied values, NOTES.txt that may echo a
# password — so they are refused in EVERY posture further down, not only here.
#
# Flags AFTER the verb are a deny-list rather than an allow-list, unlike the verbs: get and
# describe take dozens of output and selection flags, none of which can turn a read into a write,
# and every flag that changes WHAT is read (the type, --raw, -f, impersonation, credentials) is
# named above. A flag BEFORE the verb is an allow-list (namespace, context, cluster, user,
# kubeconfig, request timeout, verbosity), and anything else there is refused by name.
#
# The explicit allow is emitted only when EVERY segment of the command is an admitted query or a
# stdin filter (jq, grep, head, tail, wc, cut, column, tr, sort without -o) and nothing redirects
# to a file: an allow skips the permission prompt for the whole command, so `kubectl get pods &&
# rm -rf x` must not inherit it. Such a command gets no allow, but its kubectl half is no longer
# denied — the rest of this hook still judges the rest, and the CLI still prompts. Any $VAR, $(…)
# or backtick in a command that names kubectl is refused: a substitution runs before this check
# sees its result. kubectl in any position other than a command's first word (after optional
# VAR=value words) is refused too, since `sudo`, `xargs`, `watch` or `bash -c` hide what runs.
#
# Known accepted gaps: a CRD whose objects carry secret material in plain fields is readable (no
# such CRD is named here, and naming one would make the list look complete); a namespace or object
# literally named "secret" is refused as a false positive. helm behind a wrapper (`env helm get
# values`) is caught by the every-posture refusal through dyn_runs_helm, which names what it
# still misses.

# cr_norm SEGMENT
#   tf_norm's rule for this lane: quotes and backslashes are deleted first, because the shell
#   joins `se"c"rets` and `kube''ctl` into one word and a word break there hid both; then every
#   byte outside the keep-set becomes a word break, keeping `<>` so a redirection is a token.
cr_norm() {
  printf ' %s ' "$(printf '%s' "$1" | tr -d "\"'\\\\" | tr -c 'A-Za-z0-9_./:@=+,<>-' ' ')"
}

# names_secret TOKEN
#   True iff TOKEN names the Secret type the way kubectl reads a type argument: some comma part
#   whose type, cut at the first '/' and then at the first '.', is secret or secrets in any case.
names_secret() {
  local part typ prev_ifs="$IFS"
  IFS=','
  set -f
  for part in $1; do
    typ="${part%%/*}"
    typ="${typ%%.*}"
    typ="$(printf '%s' "$typ" | tr 'A-Z' 'a-z')"
    case "$typ" in
      secret|secrets) set +f; IFS="$prev_ifs"; return 0 ;;
    esac
  done
  set +f
  IFS="$prev_ifs"
  return 1
}

# kubectl_read_check SEGMENT-TOKENS (from cr_norm)
#   Returns 1 when the segment never names kubectl. Otherwise returns 0 and sets KR_WHY: empty
#   when the segment is a query this lane admits, else what was refused.
kubectl_read_check() {
  local tok stage=lead skip=0 verb="" sub=""
  KR_WHY=""
  case "$1" in
    *" kubectl "*|*"/kubectl "*) : ;;
    *) return 1 ;;
  esac
  set -f
  for tok in $1; do
    if [ "$skip" -eq 1 ]; then
      skip=0
      continue
    fi
    if [ "$stage" != "lead" ]; then
      case "$tok" in
        --raw|--raw=*|--flatten|--flatten=*)
          KR_WHY="kubectl $tok (it prints Secret data or unredacted credentials)"; break ;;
        --as|--as=*|--as-group|--as-group=*|--as-uid|--as-uid=*)
          KR_WHY="kubectl $tok (impersonation)"; break ;;
        --token|--token=*|--username|--username=*|--password|--password=*|--client-key|--client-key=*|--client-certificate|--client-certificate=*|--server|--server=*|-s|-s=*)
          KR_WHY="kubectl $tok (a credential or an unconfigured server)"; break ;;
        -f|-f=*|--filename|--filename=*|-k|-k=*|--kustomize|--kustomize=*)
          KR_WHY="kubectl $tok (the kinds a manifest names are invisible to this check, Secrets included)"; break ;;
      esac
    fi
    case "$stage" in
      lead)
        case "$tok" in
          kubectl|*/kubectl) stage=pre ;;
          [A-Za-z_]*=*) : ;;
          *) KR_WHY="kubectl behind $tok (only a command that starts with kubectl, after optional VAR=value words, can be checked)"; break ;;
        esac ;;
      pre)
        case "$tok" in
          -n|--namespace|--context|--cluster|--user|--kubeconfig|--request-timeout|-v|--v) skip=1 ;;
          -n*|--namespace=*|--context=*|--cluster=*|--user=*|--kubeconfig=*|--request-timeout=*|-v=*|--v=*|-h|--help) : ;;
          -*) KR_WHY="kubectl global flag $tok"; break ;;
          *) verb="$tok"; stage=post ;;
        esac ;;
      post)
        case "$tok" in
          -n|--namespace|--context|--cluster|--user|--kubeconfig|--request-timeout|-o|--output|-l|--selector|--field-selector|--sort-by|--template|-L|--label-columns|--chunk-size)
            skip=1; continue ;;
          -*) continue ;;
        esac
        [ -n "$sub" ] || sub="$tok"
        case "$verb" in
          get|describe)
            if names_secret "$tok"; then
              KR_WHY="kubectl $verb on Secrets (it prints Secret data)"
              break
            fi ;;
        esac ;;
    esac
  done
  set +f
  [ -z "$KR_WHY" ] || return 0
  case "$verb" in
    ""|get|describe|explain|api-resources|api-versions|version|top|events) : ;;
    auth)
      case "$sub" in
        can-i|whoami) : ;;
        *) KR_WHY="kubectl auth ${sub:-without a subcommand}" ;;
      esac ;;
    config)
      case "$sub" in
        current-context|get-contexts|get-clusters|view) : ;;
        *) KR_WHY="kubectl config ${sub:-without a subcommand}" ;;
      esac ;;
    cluster-info)
      [ -z "$sub" ] || KR_WHY="kubectl cluster-info $sub" ;;
    *) KR_WHY="kubectl $verb" ;;
  esac
  return 0
}

# helm_parse SEGMENT-TOKENS (from cr_norm)
#   Sets HP_FOUND (helm named anywhere), HP_VERB and HP_SUB (the first two positionals after the
#   binary, skipping flag values), HP_CONN (a connection flag present) and HP_BADFLAG (the first
#   credential, impersonation or API-server flag). Returns 0 only when helm is the command's first
#   word after optional VAR=value words.
helm_parse() {
  local tok stage=lead skip=0 indirect=0
  HP_FOUND=0 HP_VERB="" HP_SUB="" HP_CONN=0 HP_BADFLAG=""
  set -f
  for tok in $1; do
    if [ "$stage" = "lead" ]; then
      case "$tok" in
        helm|*/helm) stage=args; HP_FOUND=1 ;;
        [A-Za-z_]*=*) : ;;
        *) indirect=1 ;;
      esac
      continue
    fi
    if [ "$skip" -eq 1 ]; then
      skip=0
      continue
    fi
    case "$tok" in
      --kube-token|--kube-token=*|--kube-as-user|--kube-as-user=*|--kube-as-group|--kube-as-group=*|--kube-apiserver|--kube-apiserver=*)
        [ -n "$HP_BADFLAG" ] || HP_BADFLAG="${tok%%=*}"
        HP_CONN=1 ;;
      --kubeconfig|--kubeconfig=*|--kube-context|--kube-context=*) HP_CONN=1 ;;
    esac
    case "$tok" in
      -n|--namespace|--kube-context|--kubeconfig|--kube-apiserver|--kube-token|--kube-as-user|--kube-as-group|--kube-ca-file|--kube-tls-server-name|--registry-config|--repository-config|--repository-cache|--burst-limit|--qps|-o|--output|--max|--offset|-f|--filter|-l|--selector|--time-format|--revision|--template)
        skip=1; continue ;;
      -*) continue ;;
    esac
    if [ -z "$HP_VERB" ]; then
      HP_VERB="$tok"
    elif [ -z "$HP_SUB" ]; then
      HP_SUB="$tok"
    fi
  done
  set +f
  [ "$HP_FOUND" -eq 1 ] && [ "$indirect" -eq 0 ]
}

# helm_is_read
#   True iff the last helm_parse saw a verb this lane admits.
helm_is_read() {
  case "$HP_VERB" in
    list|ls|history|hist) return 0 ;;
    get) [ "$HP_SUB" = "metadata" ] && return 0 ;;
  esac
  return 1
}

# cr_redirect_safe SEGMENT-TOKENS
#   True iff every redirection in the segment writes to /dev/null and none reads a file.
cr_redirect_safe() {
  local tok pending=0
  set -f
  for tok in $1; do
    if [ "$pending" -eq 1 ]; then
      pending=0
      if [ "$tok" != "/dev/null" ]; then
        set +f
        return 1
      fi
      continue
    fi
    case "$tok" in
      ">"|">>"|[0-9]">"|[0-9]">>") pending=1 ;;
      ">/dev/null"|">>/dev/null"|[0-9]">/dev/null"|[0-9]">>/dev/null") : ;;
      *"<"*|*">"*) set +f; return 1 ;;
    esac
  done
  set +f
  [ "$pending" -eq 0 ]
}

# cr_is_filter SEGMENT-TOKENS
#   True iff the segment is a filter that reads stdin or files and writes only stdout.
cr_is_filter() {
  local first="" tok
  set -f
  for tok in $1; do
    first="$tok"
    break
  done
  set +f
  case "$first" in
    jq|grep|egrep|fgrep|head|tail|wc|cut|column|tr) return 0 ;;
    sort)
      case "$1" in
        *" -o"*|*" --output"*) return 1 ;;
      esac
      return 0 ;;
  esac
  return 1
}

# helm behind a wrapper, a prefix, a substitution or a shell string — every posture, before any
# allow.
#
# The text scans below read helm only as a segment's first word, so `env helm uninstall foo`,
# `timeout 5 helm upgrade x ./c`, `sudo helm rollback x`, `FOO=1 helm uninstall x`,
# `(helm uninstall x)`, `x=$(helm uninstall y)` and `bash -c "helm uninstall foo"` ran with no
# deny, in a pod too: kubectl never had this gap only because a blanket rule refuses any kubectl
# word. This reads DYN_LEXER's commands instead: it skips what dyn_runs_variable skips before
# the program (VAR=value, redirections, `{`, `!`, if/then/do...), knows the same wrappers
# (env sudo doas builtin exec nice nohup time coproc timeout xargs stdbuf setsid ionice watch
# command eval busybox toybox), find -exec|-execdir|-ok|-okdir and a shell's -c, and reparses
# the quoted string eval, watch, env -S and -c hand to a shell. A command is lexed for this
# whenever its text, quotes, backslashes and newlines deleted, holds `helm`, so `env he'l'm` and
# a continuation inside the name are seen. The read-only lane is unchanged: wrapped helm list /
# history / get metadata gets no allow, as wrapped kubectl gets none.
#
# Known accepted over-refusals: after a wrapper any later word can be helm, because an option's
# value cannot be told from the program, and a -c or eval string is split at every masked byte,
# `|`, `;` and `&&` included, so `timeout 60 grep -rn helm upgrade docs/`, `bash -c "echo helm
# upgrade done"`, `bash -c "helm template x ./c | grep upgrade"`, `bash -c "cd deploy/helm &&
# make install"` and `env -C deploy/helm make install` are refused. Quote the pattern (`grep -rn
# "helm upgrade"`), or run the parts as separate commands. An ANSI-C word in a helm command
# (`helm template x --set-string a=$'x'`) is refused too; quote the value instead. So is a git
# command with a quoted glob in an eval or -c string (`bash -c 'git add *.go'`), and a glob after
# a wrapper that could match a guarded name (`sudo ls /tmp/*`, `timeout 9 ls *`).
# Known accepted gaps: a wrapper neither this nor dyn_runs_variable knows (ssh, su -c, flock,
# chroot, nsenter, strace, ...), a program or a shell fed on stdin (`echo helm uninstall x |
# bash`, `bash <<< "..."`, `printf 'helm\0uninstall\0x' | xargs -0 env`), and a script (`bash
# <script>`, see the bottom of this file).
if [ "$dyn_helm" -eq 1 ]; then
  dyn_ifs="$IFS"
  IFS='
'
  set -f
  for dyn_cmd in $dyn_lexed; do
    IFS="$dyn_ifs"
    pod_clock
    case "${dyn_cmd//[%]R/}" in
      *helm*)
        if dyn_runs_helm "$dyn_cmd"; then
          set +f
          deny "$DH_WHY"
        fi ;;
    esac
    IFS='
'
  done
  set +f
  IFS="$dyn_ifs"
fi

KUBECTL_OK=0
HELM_FLAGS_OK=0
CR_ALLOW=0

if [ -z "${TASK_FILE:-}" ]; then
  # Segment on ';', '&' and '|' so a verb on one side of a boundary this hook
  # cares about cannot be attributed to the other side. Same blind spot the
  # keep-set normalization below already accepts for quoting (a literal ';'
  # inside a quoted string would be mis-split) — not new here, just reused.
  segments="$(printf '%s' "$COMMAND" | tr ';&|' '\n\n\n')"
  seg_count=0
  seg1="" seg2=""
  old_ifs="$IFS"
  IFS='
'
  for seg in $segments; do
    IFS="$old_ifs"
    if [ -n "$seg" ]; then
      seg_count=$((seg_count + 1))
      [ "$seg_count" -eq 1 ] && seg1="$seg"
      [ "$seg_count" -eq 2 ] && seg2="$seg"
    fi
    IFS='
'
  done
  IFS="$old_ifs"

  if [ "$seg_count" -eq 1 ]; then
    seg1norm="$(segment_norm "$seg1")"
    if is_kubectl_config_view "$seg1norm" && kubectl_read_check "$(cr_norm "$seg1")" && [ -z "$KR_WHY" ] && cr_redirect_safe "$(cr_norm "$seg1")"; then
      allow "kubectl config view is read-only (file-only, contacts no cluster, credentials redacted) — see docs/adr/0008-dev-cluster-secret-allowance.md"
    fi
    if [ -n "$DEV_CONTEXTS" ] && context_allowed "$seg1norm" && namespace_allowed "$seg1norm"; then
      if is_create_secret_dry_run "$seg1norm" || is_get_secret_or_namespace "$seg1norm"; then
        allow "dev-cluster kubeconfig Secret operation in an allowlisted context/namespace — see docs/adr/0008-dev-cluster-secret-allowance.md"
      fi
    fi
  elif [ "$seg_count" -eq 2 ] && [ -n "$DEV_CONTEXTS" ]; then
    seg1norm="$(segment_norm "$seg1")"
    seg2norm="$(segment_norm "$seg2")"
    if is_create_secret_dry_run "$seg1norm" && context_allowed "$seg1norm" && namespace_allowed "$seg1norm" \
      && is_apply_stdin "$seg2norm" && context_allowed "$seg2norm" && namespace_allowed "$seg2norm"; then
      allow "dev-cluster kubeconfig Secret refresh pipeline in an allowlisted context/namespace — see docs/adr/0008-dev-cluster-secret-allowance.md"
    fi
  fi

  # The read-only lane (Amendment 1). fd dups are dropped first: `2>&1` would otherwise split on
  # its '&' into a stray segment and cost the allow for nothing.
  cr_dynamic=0
  case "$COMMAND" in
    *'$'*|*'`'*) cr_dynamic=1 ;;
  esac
  # Each line is cr_norm of one segment, unpadded: one pipeline for the whole command, because
  # cr_norm forked per segment and a long command has thousands of segments (see Time limit).
  cr_lines="$(printf '%s' "$COMMAND" | sed -E 's/[0-9]*>&[0-9-]+//g' | tr ';&|' '\n\n\n' \
    | tr -d "\"'\\\\" | tr -c 'A-Za-z0-9_./:@=+,<>\n-' ' ')"
  cr_reads=0
  cr_kubectl=0
  CR_ALLOW=1
  HELM_FLAGS_OK=1
  old_ifs="$IFS"
  IFS='
'
  set -f
  for crtoks in $cr_lines; do
    IFS="$old_ifs"
    set +f
    crtoks=" $crtoks "
    cr_blank=1
    case "$crtoks" in
      *[!\ ]*) cr_blank=0 ;;
    esac
    if [ "$cr_blank" -eq 1 ]; then
      :
    elif kubectl_read_check "$crtoks"; then
      if [ -n "$KR_WHY" ]; then
        deny "$KR_WHY is not a read-only query (Safety Invariant #2). Outside an executor pod kubectl may get, describe, explain, top, list events and API resources, and ask auth can-i, but never touch Secrets, impersonate, pass a credential or read a manifest file."
      fi
      if [ "$cr_dynamic" -eq 1 ]; then
        deny "shell expansion (\$VAR, \$(...) or a backtick) in a command that runs kubectl is prohibited (Safety Invariant #2): a substitution runs before this guard sees its result. Pass literal arguments."
      fi
      cr_kubectl=1
      cr_reads=$((cr_reads + 1))
      cr_redirect_safe "$crtoks" || CR_ALLOW=0
    elif helm_parse "$crtoks" && helm_is_read; then
      if [ -n "$HP_BADFLAG" ]; then
        deny "helm $HP_BADFLAG is prohibited (Safety Invariant #2): it passes a credential, impersonates or names an API server nobody configured. Use --kube-context with a context from your kubeconfig."
      fi
      if [ "$cr_dynamic" -eq 1 ]; then
        CR_ALLOW=0
        [ "$HP_CONN" -eq 0 ] || HELM_FLAGS_OK=0
      else
        cr_reads=$((cr_reads + 1))
        cr_redirect_safe "$crtoks" || CR_ALLOW=0
      fi
    elif [ "$HP_FOUND" -eq 1 ]; then
      CR_ALLOW=0
      [ "$HP_CONN" -eq 0 ] || HELM_FLAGS_OK=0
    elif cr_is_filter "$crtoks"; then
      cr_redirect_safe "$crtoks" || CR_ALLOW=0
    else
      CR_ALLOW=0
    fi
    IFS='
'
  done
  set +f
  IFS="$old_ifs"
  [ "$cr_reads" -gt 0 ] || CR_ALLOW=0
  [ "$cr_dynamic" -eq 0 ] || CR_ALLOW=0
  KUBECTL_OK="$cr_kubectl"
fi

# ---------------------------------------------------------------------------
# Everything below is the pre-existing, unconditional denial surface.

# Normalize so quoting, subshells, pipes and newlines cannot hide a verb:
#   $(helm upgrade x)  ->  " helm upgrade x "
# Everything outside the keep-set collapses to a space. HYPHENS ARE KEPT ON PURPOSE — that
# is what stops the repo path `helm-upgrade-configuration` from ever looking like the
# space-separated pair `helm upgrade`. Leading/trailing spaces let every pattern below
# match on word boundaries.
#
# A second form follows, after a `|` no pattern can span: quotes and backslashes DELETED, as
# cr_norm and tf_norm do, because the shell joins `he'l'm`, `kube''ctl`, `h\elm` and `g'i't` into
# the real program name while the quote-to-space form reads two words. Runs of spaces are then
# squeezed: `git "push"` and `git  push` left two spaces between the words and missed every
# `" git push "` pattern below.
norm=" $(printf '%s' "$COMMAND" | tr -c 'A-Za-z0-9_./:@=+,-' ' ') | $(printf '%s' "$COMMAND" | tr -d "\"'\\\\" | tr -c 'A-Za-z0-9_./:@=+,-' ' ') "
norm="$(printf '%s' "$norm" | tr -s ' ')"

# Glob metacharacters inside $norm are data, not pattern — `case` only treats the
# right-hand side as a pattern, so the command text cannot inject one.
# KUBECTL_OK is set only outside a pod, and only when every segment naming kubectl passed the
# read-only lane above; a segment that failed it was already denied there with its reason.
if [ "$KUBECTL_OK" -ne 1 ]; then
  case "$norm" in
    *" kubectl "*|*"/kubectl "*)
      deny "kubectl is prohibited here (Safety Invariant #2: no cluster mutations). Inside an executor pod it is denied in every form; read cluster state from the materialized workspace instead." ;;
  esac
fi

# Per-segment, not whole-string: a flag between the binary and the verb
# (`helm -n ns upgrade`) used to defeat the immediate-adjacency match this used
# to be. Segmenting first (same split as the allowance above) is what keeps
# this precise in the other direction too — `helm template … && cd upgrade`
# must not be denied just because "upgrade" appears somewhere in the string.
helm_segments="$(printf '%s' "$COMMAND" | tr ';&|' '\n\n\n')"
# The same segments with quotes and backslashes deleted, for the second form of $norm above.
q_segments="$(printf '%s' "$COMMAND" | tr -d "\"'\\\\" | tr ';&|' '\n\n\n')"
# The loops below read these: line N is segment_norm (or, in qcr_lines, cr_norm) of segment N,
# unpadded. One pipeline each, because a fork per segment is what made a long command outlast the
# hook timeout (see Time limit). tr maps byte for byte and keeps the newlines, so each line is
# exactly what the per-segment call returned, and a segment is empty iff its line is.
seg_lines="$(printf '%s' "$helm_segments" | tr -c 'A-Za-z0-9_./:@=+,\n-' ' ')"
q_lines="$(printf '%s' "$q_segments" | tr -c 'A-Za-z0-9_./:@=+,\n-' ' ')"
qcr_lines="$(printf '%s' "$q_segments" | tr -c 'A-Za-z0-9_./:@=+,<>\n-' ' ')"
old_ifs="$IFS"
set -f
IFS='
'
for segnorm in $seg_lines; do
  IFS="$old_ifs"
  pod_clock
  segnorm=" $segnorm "
  ft="${segnorm# }"
  case "${ft%% *}" in
    helm|*/helm)
      for verb in install upgrade delete uninstall rollback; do
        case "$segnorm" in
          *" $verb "*)
            deny "helm $verb is prohibited (Safety Invariant #2: no cluster mutations). This workflow is file-based: produce chart dirs and values files, never touch a release." ;;
        esac
      done
      ;;
  esac
  IFS='
'
done
IFS="$old_ifs"

# Again on the quote-deleted segments: `he'l'm uninstall foo` and `h\elm uninstall foo` run helm.
IFS='
'
for segnorm in $q_lines; do
  IFS="$old_ifs"
  pod_clock
  case "$segnorm" in
    *helm*)
      segnorm=" $segnorm "
      ft="${segnorm# }"
      case "${ft%% *}" in
        helm|*/helm)
          for verb in install upgrade delete uninstall rollback; do
            case "$segnorm" in
              *" $verb "*)
                deny "helm $verb is prohibited (Safety Invariant #2: no cluster mutations). This workflow is file-based: produce chart dirs and values files, never touch a release." ;;
            esac
          done ;;
      esac ;;
  esac
  IFS='
'
done
IFS="$old_ifs"
set +f

# helm commands that print chart-rendered content are refused in EVERY posture (Amendment 1): a
# rendered manifest carries every Secret the chart creates, user-supplied values carry the
# passwords an operator set, and NOTES.txt may echo either. helm status prints the notes too.
# cr_norm of a segment is cr_norm of its quote-deleted form, so qcr_lines serves; only a line that
# holds the letters helm can make helm_parse succeed.
old_ifs="$IFS"
set -f
IFS='
'
for crtoks in $qcr_lines; do
  IFS="$old_ifs"
  pod_clock
  case "$crtoks" in
    *helm*) helm_ok=1 ;;
    *) helm_ok=0 ;;
  esac
  if [ "$helm_ok" -eq 1 ] && helm_parse " $crtoks "; then
    case "$HP_VERB" in
      status)
        deny "helm status is prohibited (Safety Invariant #2): it prints the chart's NOTES, which may echo a Secret value. Use helm list, helm history or helm get metadata." ;;
      get)
        case "$HP_SUB" in
          values|manifest|all|hooks|notes)
            deny "helm get $HP_SUB is prohibited (Safety Invariant #2): it prints chart-rendered content or user-supplied values, which carry Secret data. Use helm get metadata, helm history or helm list." ;;
        esac ;;
    esac
  fi
  IFS='
'
done
IFS="$old_ifs"
set +f

# OpenTofu / Terraform. An ALLOW-list where the binary is certainly running, because nearly
# every subcommand reaches something Invariant #2 forbids: plan and refresh read the live
# cloud, AKS and Vault through the state backend (and the state itself holds secrets), init
# pulls backend credentials and providers, apply/destroy/import/taint mutate, console reads
# state. What remains is `version` and a `fmt` that writes no file — -check, -write=false or
# the stdin form `fmt -` — which is all the tf-helm skills use; the tfvars edit itself is
# helmsman-tfcheck's surgical rewrite, never a tofu command. An unrecognised global flag or
# subcommand is refused BY NAME: a one-line fix here, where the reverse default would be a
# silent capability. Where tofu/terraform is only a word inside a longer command (an env or
# sudo prefix, a $(...)), the binary may or may not run, so there a DENY-list of the known
# state-touching verbs applies instead — an allow-list there would refuse `grep -rn
# terraform .`, which is how an agent reads an IaC repo at all.
#
# tf_refusal TOKENS-AFTER-THE-BINARY
#   Prints nothing if the invocation may run, otherwise what was refused.
tf_refusal() {
  local tok sub="" fmt_args=""
  set -f
  for tok in $1; do
    if [ -z "$sub" ]; then
      case "$tok" in
        -version|--version|-v|-help|--help|-h|-chdir=*) : ;;
        -*) set +f; printf '%s' "global flag $tok"; return 0 ;;
        *) sub="$tok" ;;
      esac
      continue
    fi
    fmt_args="$fmt_args $tok"
  done
  set +f
  case "$sub" in
    ""|version) return 0 ;;
    fmt) tf_fmt_refusal "$fmt_args"; return 0 ;;
  esac
  printf '%s' "$sub"
}

# tf_fmt_refusal TOKENS-AFTER-FMT
#   Prints nothing if this `fmt` provably writes no file, otherwise why it may. The arguments are
#   parsed the way Go's flag package parses them, because a membership test over the tokens (the
#   first version of this rule) waved through `fmt -write=false -write=true x.tfvars` — the later
#   flag wins and the file is rewritten — and `fmt x.tfvars -`, where `-` is not the first input
#   and x.tfvars is formatted in place. The rules: `--flag` is `-flag`; the last `-write`/`-check`
#   wins; the first token that is not a flag ends flag parsing, `-` included; `--` ends it too.
#   Safe is `-check`, or `-write=false`, or stdin mode with `-` as the ONLY input — and an
#   explicit `-write`/`-write=true` refuses outright, whatever else is set, rather than relying on
#   how a given tofu/terraform version resolves `-check -write=true`. Shell redirections (`<`,
#   `>`, `2>` and their targets) are skipped, not counted as inputs, so `fmt - < before.tfvars`
#   stays the one-input stdin form it is. The tokens must come from tf_norm, which keeps `<>`.
tf_fmt_refusal() {
  local tok f flags=1 npos=0 stdin=0 check=0 write=unset skip=0
  set -f
  for tok in $1; do
    if [ "$skip" -eq 1 ]; then
      skip=0
      continue
    fi
    case "$tok" in
      "<"|"<<"|"<<<"|">"|">>"|[0-9]">"|[0-9]">>") skip=1; continue ;;
      "<"*|">"*|[0-9]">"*) continue ;;
    esac
    if [ "$flags" -eq 1 ]; then
      case "$tok" in
        --) flags=0; continue ;;
        -) : ;;
        --*) f="-${tok#--}" ;;
        -*) f="$tok" ;;
        *) : ;;
      esac
      case "$tok" in
        -|[!-]*) flags=0 ;;
        *)
          case "$f" in
            -check|-check=true) check=1 ;;
            -check=false) check=0 ;;
            -write=false) write=0 ;;
            -write|-write=true) write=1 ;;
          esac
          continue ;;
      esac
    fi
    npos=$((npos + 1))
    if [ "$npos" -eq 1 ] && [ "$tok" = "-" ]; then
      stdin=1
    fi
  done
  set +f
  if [ "$write" = "1" ]; then
    printf '%s' "fmt with -write enabled"
    return 0
  fi
  [ "$check" -eq 1 ] && return 0
  [ "$write" = "0" ] && return 0
  [ "$stdin" -eq 1 ] && [ "$npos" -eq 1 ] && return 0
  printf '%s' "fmt that rewrites files (use fmt -check, -write=false or fmt - as the only input)"
}

# tf_redirect_refusal TOKENS
#   Prints nothing if every OUTPUT redirection in TOKENS (from tf_norm) goes to /dev/null, the
#   std streams or scratch (/tmp, upgrade/), otherwise the refused target. The shell truncates a
#   `>` target before tofu starts, so `tofu fmt -check prod.tfvars > prod.tfvars` destroyed the
#   file while every tofu-level check above passed it. An operator whose target was cut off by
#   the segment split (`2>&1`, `>|`) is allowed only as the fd-dup form `>&`.
tf_redirect_refusal() {
  local tok target pending=0
  set -f
  for tok in $1; do
    target=""
    if [ "$pending" -eq 1 ]; then
      target="$tok"
      pending=0
    else
      case "$tok" in
        ">"|">>"|[0-9]">"|[0-9]">>") pending=1; continue ;;
        ">>"*) target="${tok#>>}" ;;
        ">"*) target="${tok#>}" ;;
        [0-9]">>"*) target="${tok#?>>}" ;;
        [0-9]">"*) target="${tok#?>}" ;;
        *) continue ;;
      esac
    fi
    case "$target" in
      *..*) set +f; printf '%s' "$target"; return 0 ;;
      /dev/null|/dev/stdout|/dev/stderr|/tmp/*|/private/tmp/*|upgrade/*|./upgrade/*) : ;;
      *) set +f; printf '%s' "$target"; return 0 ;;
    esac
  done
  set +f
  if [ "$pending" -eq 1 ]; then
    case "$COMMAND" in
      *">&"*) : ;;
      *) printf '%s' "a redirection whose target is not visible" ;;
    esac
  fi
}

# tf_norm SEGMENT
#   segment_norm, but keeping `<` and `>` so tf_fmt_refusal can tell a redirection from an input,
#   and DELETING quotes and backslashes first. The shell joins adjacent quoted fragments into one
#   word, so `to""fu output -json` and `'ter'raform apply` run the binary; turning each quote into
#   a word break (segment_norm's rule) split them into `to` `fu` and every check here missed it.
#   Deleting them reproduces the joined word. A quoted phrase with spaces still splits, which only
#   ever adds tokens for the deny scan to see.
tf_norm() {
  printf ' %s ' "$(printf '%s' "$1" | tr -d "\"'\\\\" | tr -c 'A-Za-z0-9_./:@=+,<>-' ' ')"
}

# tf_state_verb TOKEN
#   True iff TOKEN is a state-touching or mutating tofu/terraform subcommand.
tf_state_verb() {
  case "$1" in
    apply|destroy|import|refresh|plan|state|taint|untaint|force-unlock|workspace|init|console|test|get|login|logout|metadata|providers|output|show|graph|validate) return 0 ;;
  esac
  return 1
}

# tf_is_bin TOKEN
#   True iff TOKEN names the tofu/terraform binary, bare or by any path (`/usr/local/bin/tofu`).
#   Matching the literal word alone let `env /usr/local/bin/tofu apply` through the prefixed scan.
tf_is_bin() {
  case "$1" in
    tofu|terraform|*/tofu|*/terraform) return 0 ;;
  esac
  return 1
}

# tf_prefixed_rest SEGMENT-NORM
#   When the segment runs tofu/terraform behind only wrapper commands (env, sudo, timeout, xargs,
#   ...), their flags, numeric arguments and VAR=value assignments, prints the tokens after the
#   binary and returns 0; otherwise returns 1. Such a segment certainly RUNS the binary, so it
#   gets tf_refusal's allow-list rather than the verb deny-list: under the deny-list alone,
#   `env tofu output -json` / `env tofu show -json` printed state secrets and `env tofu fmt`
#   rewrote IaC files, because none of output/show/fmt is a mutating verb. A wrapper option that
#   takes a word argument (`sudo -u root`) stops the scan here and falls to the deny-list below,
#   which is why that list also carries the state readers and the fmt write check.
tf_prefixed_rest() {
  local tok found=0 rest=""
  set -f
  for tok in $1; do
    if [ "$found" -eq 1 ]; then
      rest="$rest $tok"
      continue
    fi
    if tf_is_bin "$tok"; then
      found=1
      continue
    fi
    if tf_is_wrapper "$tok"; then
      continue
    fi
    case "$tok" in
      -*|*=*|[0-9]*) : ;;
      *) break ;;
    esac
  done
  set +f
  [ "$found" -eq 1 ] || return 1
  printf '%s' "$rest"
}

# tf_is_wrapper TOKEN
#   True iff TOKEN is a command that runs its arguments as a command (env, sudo, timeout, ...).
tf_is_wrapper() {
  case "$1" in
    env|*/env|sudo|*/sudo|doas|*/doas|command|builtin|exec|nice|*/nice|nohup|*/nohup) return 0 ;;
    time|*/time|timeout|*/timeout|xargs|*/xargs|stdbuf|*/stdbuf|setsid|*/setsid|ionice|*/ionice) return 0 ;;
  esac
  return 1
}

# tf_dynamic_command RAW-SEGMENT
#   True iff the segment's command word is computed at run time: `$cmd`, `"$cmd"`, `$(...)`,
#   a backtick, or `eval`. Every other rule here reads the command as TEXT, so `cmd=tofu; $cmd
#   plan` names no tofu token in command position and ran plan against the live backend. This is
#   only consulted when the command mentions tofu/terraform somewhere, so an ordinary `"$HOOK"`
#   invocation elsewhere is untouched. Flags, numbers and VAR=value words before the command word
#   are skipped. Once a WRAPPER has been seen, the scan cannot know which following words are its
#   option arguments (`timeout --signal INT 30 $cmd apply` — INT is timeout's, not the command),
#   so from there on ANY dynamic word counts: stopping at the first plain word read INT as the
#   command and let `$cmd apply` through. That fails closed on `sudo -u root echo $HOME` in a
#   command that also mentions tofu, which is the intended direction.
tf_dynamic_command() {
  local w wrapped=0
  set -f
  for w in $1; do
    while :; do
      case "$w" in
        "("*|"{"*|"!"*) w="${w#?}" ;;
        *) break ;;
      esac
    done
    [ -n "$w" ] || continue
    case "$w" in
      '$'*|'"$'*|'`'*|'"`'*|eval|*/eval) set +f; return 0 ;;
    esac
    [ "$wrapped" -eq 1 ] && continue
    case "$w" in
      then|do|else|elif|if|while|until) continue ;;
      -*|[0-9]*) continue ;;
      [A-Za-z_]*=*) continue ;;
    esac
    if tf_is_wrapper "$w"; then
      wrapped=1
      continue
    fi
    set +f
    return 1
  done
  set +f
  return 1
}

# tf_binds_bin NORM
#   True iff some word assigns the binary to a name: `cmd=tofu`, `alias t=terraform`, `X="/usr/local/bin/tofu"`.
#   A flag (`--x=tofu`) is not an assignment and is not counted.
tf_binds_bin() {
  local tok
  set -f
  for tok in $1; do
    case "$tok" in
      -*) continue ;;
      *=*)
        if tf_is_bin "${tok#*=}"; then
          set +f
          return 0
        fi ;;
    esac
  done
  set +f
  return 1
}

# tf_mentions_bin NORM
#   True iff any word names the binary, bare or by path, or as an assignment's value.
tf_mentions_bin() {
  local tok
  set -f
  for tok in $1; do
    if tf_is_bin "$tok" || tf_is_bin "${tok#*=}"; then
      set +f
      return 0
    fi
  done
  set +f
  return 1
}

tf_segments="$(printf '%s' "$COMMAND" | tr ';&|' '\n\n\n')"

# tf_fmt_deny TOKENS-AFTER-FMT
#   Denies (and exits) when a `fmt` found by the text scan below may write a file.
tf_fmt_deny() {
  local why
  why="$(tf_redirect_refusal "$1")"
  if [ -n "$why" ]; then
    deny "redirecting tofu/terraform output to ${why} is prohibited (Safety Invariant #2): the shell truncates the target before tofu runs. Redirect to /dev/null, /tmp or upgrade/."
  fi
  why="$(tf_fmt_refusal "$1")"
  if [ -n "$why" ]; then
    deny "tofu/terraform ${why} is prohibited (Safety Invariant #2), including behind a prefix such as env, sudo or \$(...). Use fmt -check, -write=false or fmt - as the only input."
  fi
}

tf_all="$(tf_norm "$COMMAND")"
if tf_binds_bin "$tf_all"; then
  deny "binding tofu/terraform to a name (cmd=tofu, alias t=tofu) is prohibited (Safety Invariant #2): this guard reads commands as text, so a renamed binary would run unchecked. Call tofu by name."
fi
tf_mentioned=0
if tf_mentions_bin "$tf_all"; then
  tf_mentioned=1
fi

# Every check in the loop below needs a tofu/terraform word, and tf_all's words are the union of
# the segments' words, so a command that mentions neither skips the loop and its per-segment forks.
[ "$tf_mentioned" -eq 1 ] || tf_segments=""

old_ifs="$IFS"
IFS='
'
for seg in $tf_segments; do
  IFS="$old_ifs"
  pod_clock
  if [ -n "$seg" ]; then
    if [ "$tf_mentioned" -eq 1 ] && tf_dynamic_command "$seg"; then
      deny "a dynamically named command (\$cmd, \$(...), a backtick or eval) in a command that mentions tofu/terraform is prohibited (Safety Invariant #2): this guard cannot tell what it runs. Call tofu by name with literal arguments."
    fi
    # Without a quote or backslash to delete, only a segment holding the letters tofu or
    # terraform can name the binary; any other has nothing below to find.
    case "$seg" in
      *tofu*|*terraform*|*[\"\'\\]*) : ;;
      *) continue ;;
    esac
    tfseg="$(tf_norm "$seg")"
    # The binary in command position, bare or behind wrappers: the allow-list, on literal text only.
    if tf_rest="$(tf_prefixed_rest "$tfseg")"; then
      case "$seg" in
        *'$'*|*'`'*)
          deny "shell expansion (\$VAR, \$(...) or a backtick) inside a tofu/terraform command is prohibited (Safety Invariant #2): a substitution runs before the allow-list sees its result, so tofu version \$(tofu apply) would run apply. Pass literal arguments." ;;
      esac
      refused="$(tf_redirect_refusal "$tf_rest")"
      if [ -n "$refused" ]; then
        deny "redirecting tofu/terraform output to ${refused} is prohibited (Safety Invariant #2): the shell truncates the target before tofu runs, so fmt -check x.tfvars > x.tfvars destroys the file. Redirect to /dev/null, /tmp or upgrade/."
      fi
      refused="$(tf_refusal "$tf_rest")"
      if [ -n "$refused" ]; then
        deny "tofu/terraform ${refused} is prohibited (Safety Invariant #2): plan/refresh/init/state/output/show read the live cloud and state secrets, apply/destroy/import mutate. Only tofu version and a non-writing tofu fmt are allowed; edit tfvars with helmsman-tfcheck set-app."
      fi
    fi
    # Every segment, allowed ones included: a tofu word inside $(...), <(...) or after a wrapper
    # option this scan cannot parse may still run, so its verb is checked wherever it appears.
    after_tf=0
    fmt_pending=0
    fmt_rest=""
    set -f
    for tok in $tfseg; do
      if tf_is_bin "$tok"; then
        if [ "$fmt_pending" -eq 1 ]; then
          set +f
          tf_fmt_deny "$fmt_rest"
          set -f
          fmt_pending=0
          fmt_rest=""
        fi
        after_tf=1
        continue
      fi
      if [ "$after_tf" -eq 1 ]; then
        case "$tok" in
          -*) continue ;;
        esac
        if tf_state_verb "$tok"; then
          set +f
          deny "tofu/terraform $tok is prohibited (Safety Invariant #2), including behind a prefix such as env, sudo or \$(...). Only tofu version and a non-writing tofu fmt are allowed."
        fi
        after_tf=0
        if [ "$tok" = "fmt" ]; then
          fmt_pending=1
          fmt_rest=""
          continue
        fi
      fi
      if [ "$fmt_pending" -eq 1 ]; then
        fmt_rest="$fmt_rest $tok"
      fi
    done
    set +f
    if [ "$fmt_pending" -eq 1 ]; then
      tf_fmt_deny "$fmt_rest"
    fi
  fi
  IFS='
'
done
IFS="$old_ifs"

# Ahead of the literal-text check below, in every posture, one segment at a time (the same
# split as the helm loop above): see git_option_push.
set -f
IFS='
'
for segnorm in $seg_lines; do
  IFS="$old_ifs"
  pod_clock
  if git_option_push " $segnorm "; then
    deny "git with a global option (-C, --git-dir, --work-tree, -c, --no-pager ...) followed by push, or an inline git alias, is prohibited — it is a direct push the review and roadmap exceptions never cover. cd into the repository and run the flag-free git push <remote> HEAD:refs/for/<branch> instead."
  fi
  IFS='
'
done
IFS="$old_ifs"
# And on the quote-deleted segments, where `g'i't -C dir push` names git.
IFS='
'
for segnorm in $q_lines; do
  IFS="$old_ifs"
  pod_clock
  case "$segnorm" in
    *git*)
      if git_option_push " $segnorm "; then
        deny "git with a global option (-C, --git-dir, --work-tree, -c, --no-pager ...) followed by push, or an inline git alias, is prohibited — it is a direct push the review and roadmap exceptions never cover. cd into the repository and run the flag-free git push <remote> HEAD:refs/for/<branch> instead."
      fi ;;
  esac
  IFS='
'
done
IFS="$old_ifs"
set +f

case "$norm" in
  *" git push "*|*"/git push "*)
    # The one permitted shape: a Gerrit REVIEW push, outside an executor pod. An
    # explicit allow rather than a bare fall-through, for the same reason the
    # dev-cluster allowance gives — a fall-through still prompts interactively, which
    # is not unattended, and the whole point is that publishing a patchset needs no
    # human keystroke while SUBMITTING it still does.
    # `cd <dir> && <push>` is judged as <push> run in <dir>: see split_cd_push.
    push_cmd="$COMMAND"
    push_dir="$(json_field '.cwd' 'cwd')"
    if split_cd_push "$COMMAND"; then
      push_cmd="$CD_PUSH_CMD"
      push_dir="$CD_PUSH_DIR"
    fi
    if [ -z "${TASK_FILE:-}" ] && is_gerrit_review_push "$push_cmd"; then
      allow "Gerrit review push (refs/for/*): this updates no branch — it opens a change, or adds a patchset to one, that a human still has to review and submit. Direct branch pushes, force pushes, deletes, tag pushes and %submit stay denied."
    fi
    # The second permitted shape, same pod condition: see is_roadmap_master_push.
    if [ -z "${TASK_FILE:-}" ] && is_roadmap_master_push "$push_cmd" "$push_dir"; then
      allow "roadmap-only push to master: every commit in the range changes only docs/roadmap.md, docs/roadmap.html or the roadmap layout's files under docs/roadmap/ (README.md, history.md, the v1 archive, and slug-named Markdown directly in missions/ or items/). Any other file, a merge, a force, another branch or a push option stays denied."
    fi
    deny "a direct git push is prohibited — it would land code with no review, and the platform pushes write-back branches server-side with its own credentials. Ask for review instead: git push <remote> HEAD:refs/for/<branch>, which opens a change an operator still has to submit." ;;
esac

# A helm subcommand that is otherwise read-only still reaches a cluster if pointed at one.
# HELM_FLAGS_OK is set only outside a pod, when every helm segment carrying such a flag is a
# query the read-only lane admitted.
if [ "$HELM_FLAGS_OK" -ne 1 ]; then
  case "$norm" in
    *" helm "*|*"/helm "*)
      case "$norm" in
        *" --kubeconfig"*|*" --kube-context"*|*" --kube-apiserver"*|*" --kube-token"*|*" --kube-as-user"*)
          deny "helm with cluster-connection flags is prohibited here (Safety Invariant #2). Outside an executor pod only helm list, history and get metadata may name a cluster; render locally with helm template instead." ;;
      esac ;;
  esac
fi

# Every deny above has had its chance, so an admitted read-only query may now skip the prompt.
if [ "$CR_ALLOW" -eq 1 ]; then
  allow "read-only cluster query (kubectl get/describe/explain/top/events/auth can-i, helm list/history/get metadata) that cannot print Secret content — see docs/adr/0008-dev-cluster-secret-allowance.md Amendment 1"
fi

# ---------------------------------------------------------------------------
# Executor pod: an allowlist of program shapes — TASK_FILE set only, after every rule above.
#
# Every rule above is a deny-list: it names a construct that can run kubectl, helm, git push or
# tofu and refuses it, so a construct nobody has named yet runs with no opinion from this hook,
# and inside an executor pod nothing else stands behind it (bypassPermissions, no human). Each
# review of those lists found more (a wrapper this file did not know, find -exec {}, env -S, a
# nested xargs -I, source /dev/./stdin). So in a pod this last pass turns the question round:
# every simple command DYN_LEXER reads in pod mode, including those inside $(...), backticks,
# <(...), function bodies, if/for/while/case bodies and unquoted heredoc substitutions, must
# name a program on the list below by its literal name, and each listed program that can run
# another program or reparse a string has a validator for its options and operands. Anything
# else is refused by name: an unknown program, a relative program path (a copied helm runs under
# any name), a wrapper this pass does not model, an option a validator does not know. A wrong
# reading of WHICH program runs is therefore a refusal, never a capability; a refusal costs a
# one-line allowlist fix, the reverse costs a silent capability. Compound commands and
# substitutions are read, not refused wholesale: the executor's own skills use them.
#
# GNU tools take any unambiguous prefix of a long option (tar --to-com=sh, git clone
# --upload-p=x, sort --compress-p=sh), so every validator that refuses a long option refuses each
# prefix of it too (pod_lbad), and one that lists the options it admits resolves the prefix
# first (pod_lopt). awk and sed are judged on the program text bash will pass them (the raw
# words), scanned by POD_AWKSCAN and POD_SEDSCAN, which refuse where they cannot tell what awk or
# sed will read: a / inside a regex bracket expression, a / that could be division or a regex.
#
# What it rests on, and what it leaves open:
#   - DYN_LEXER's split of code from data: quoting, heredoc bodies, comments. A lexer error that
#     hides code inside what it reads as data still lets that code run unjudged; %E refuses the
#     places where the two readings are known to part.
#   - The content of files: bash <relative script>, source <relative file>, git hooks and config,
#     a kubeconfig exec plugin in ~/.kube/config, a program file replaced in a PATH directory the
#     pod user can write, and a symlink to /dev/stdin made by cp -s, -P, -d, -a or -r, mv or
#     rsync -a, which bash ./link then reads like any file written before it runs.
#   - Data bash evaluates again at run time: $((x)), ${s:x} or [[ x -eq y ]] on a variable whose
#     value holds a[$(...)], declare a=$x on an array whose value is ( $(...) ), and a variable or
#     substitution that expands to an option at run time (tar -xf a.tar "$X", helm template x c
#     $(cat o)); a literal value that starts with - is refused (X=--config=...). Only such a value written whole in one word is
#     refused (x='a[$(id)]', x='($(id))'); one assembled from several words or variables
#     (x=a[; x+='$(id)]'; (( x ))) or arriving by read, printf -v, for or a program's output is not.
#     The same holds for a refused name beside = in such a value (x=PATH=1; (( x ))).
#   - An option that only exists at run time: a glob that matches a file named like one
#     (touch -- --compress-program=x; sort *).
#   - helm's downloader and getter plugins already installed in its plugin directory (helm pull
#     scheme://...), which are file content like a git hook.
#   - This file itself: the pod's agent owns its workspace copy of .claude/hooks, so a write to
#     it disables every floor here for the rest of the run (backend:pod-guard-immutable).
# It only adds denies, and a deny above still wins with its own, more specific reason.

POD_FUNCS=""
POD_CD=0
POD_SCRIPT=""
POD_WHY=""
POD_REPL=""
POD_IN=""
POD_N=0
POD_GS="$(printf '\035')"
POD_US="$(printf '\037')"
POD_RS="$(printf '\036')"

# pod_no WHAT FIX: set POD_WHY to the refusal of WHAT; status 1.
pod_no() {
  POD_WHY="$1 is refused: in an executor pod this guard admits only the program shapes executor agents use (Safety Invariant #2). $2"
  return 1
}

# pod_show WORD: WORD cut to 60 bytes, for a reason text.
pod_show() {
  local w="$1"
  [ "${#w}" -le 60 ] || w="${w:0:60}..."
  printf '%s' "$w"
}

# pod_env_bad NAME: NAME changes which program runs or what one loads.
pod_env_bad() {
  case "$1" in
    GIT_TERMINAL_PROMPT|GIT_DIR|GIT_WORK_TREE|GIT_AUTHOR_*|GIT_COMMITTER_*|GIT_OPTIONAL_LOCKS|GIT_TRACE|GIT_LFS_SKIP_SMUDGE|GIT_CEILING_DIRECTORIES) return 1 ;;
    PATH|BASH_ENV|ENV|PS4|PROMPT_COMMAND|SHELLOPTS|BASHOPTS|BASH_LOADABLES_PATH|HOME|XDG_CONFIG_HOME|GCONV_PATH) return 0 ;;
    PAGER|EDITOR|VISUAL|SSH_ASKPASS|TAR_OPTIONS|RSYNC_RSH|RSYNC_CONNECT_PROG|HELM_PLUGINS|AWKPATH|AWKLIBPATH) return 0 ;;
    BASH_CMDS|BASH_ALIASES|HELM_DATA_HOME|XDG_DATA_HOME) return 0 ;;
    GREP|TAPE|KUBECONFIG|SHELL|MANPAGER|BROWSER|POSIXLY_CORRECT|BASH_COMPAT|EXECIGNORE|NODE_OPTIONS|LOCPATH) return 0 ;;
    LD_*|DYLD_*|BASH_FUNC_*|GIT_*|PERL*|PYTHON*|RUBY*|LESS*|OPENSSL_*|RSYNC_*|TF_CLI_*|TF_PLUGIN_*|HELM_KUBE*) return 0 ;;
  esac
  return 1
}

# pod_isdata NAME: no option or operand of NAME runs another program.
pod_isdata() {
  case "$1" in
    ls|cat|head|tail|wc|cut|tr|uniq|grep|egrep|fgrep|diff|cmp|comm|paste|column|nl|fold|od|tac|rev) return 0 ;;
    stat|file|basename|dirname|realpath|readlink|pwd|cd|pushd|popd|dirs|mkdir|rmdir|cp|mv|rm|touch|chmod) return 0 ;;
    tee|mktemp|date|sleep|seq|expr|uname|id|whoami|nproc|printenv|which|type|true|false|:|echo|test|'[') return 0 ;;
    jq|yq|base64|sha256sum|sha1sum|md5sum|shasum|gzip|gunzip|zcat|bzip2|bunzip2|bzcat) return 0 ;;
    helmsman-commentcheck|helmsman-chartcheck|helmsman-tfcheck|set|unset|shift|shopt|umask|return|exit) return 0 ;;
    break|continue|wait|getopts) return 0 ;;
  esac
  return 1
}

# pod_isbuiltin NAME: a bash 5.2 builtin or keyword (compgen -bk).
pod_isbuiltin() {
  case "$1" in
    .|:|'['|alias|bg|bind|break|builtin|caller|cd|command|compgen|complete|compopt|continue|declare|dirs|disown) return 0 ;;
    echo|enable|eval|exec|exit|export|false|fc|fg|getopts|hash|help|history|jobs|kill|let|local|logout) return 0 ;;
    [m]apfile|popd|printf|pushd|pwd|read|[r]eadarray|readonly|return|set|shift|shopt|source|suspend|test|times) return 0 ;;
    trap|true|type|typeset|ulimit|umask|unalias|unset|wait) return 0 ;;
    if|then|else|elif|fi|case|esac|for|select|while|until|do|done|in|function|time|'{'|'}'|'!'|'[['|']]'|coproc) return 0 ;;
  esac
  return 1
}

# pod_lopt WORD "LONGOPTS": POD_LO is the long option WORD names, a GNU-style prefix resolved.
pod_lopt() {
  local x="${1#--}" o m="" c=0
  x="${x%%=*}"
  POD_LO=""
  for o in $2; do
    if [ "$o" = "$x" ]; then
      POD_LO="$o"
      return 0
    fi
    case "$o" in
      "$x"*) m="$o"; c=$((c + 1)) ;;
    esac
  done
  [ "$c" -eq 1 ] || return 1
  POD_LO="$m"
  return 0
}

# pod_lbad WORD "REFUSED" "SAFE": WORD is a refused long option or a GNU prefix of one (POD_LO).
pod_lbad() {
  local x="${1#--}" o
  x="${x%%=*}"
  for o in $3; do
    [ "$o" != "$x" ] || return 1
  done
  for o in $2; do
    case "$o" in
      "$x"*) POD_LO="$o"; return 0 ;;
    esac
  done
  return 1
}

# pod_cluster WORD NOARG ARG: read a short-option cluster; POD_CV takes a value, POD_CA its rest.
pod_cluster() {
  local o="${1#[-+]}" c
  POD_CV=""
  POD_CA=""
  POD_CL=""
  while [ -n "$o" ]; do
    c="${o%"${o#?}"}"
    o="${o#?}"
    case "$2" in
      *"$c"*) continue ;;
    esac
    case "$3" in
      *"$c"*) POD_CV="$c"; POD_CA="$o"; return 0 ;;
    esac
    POD_CL="$c"
    return 1
  done
  return 0
}

# pod_relpath PATH: a literal path inside the working directory: no /, -, .. or // start or part.
pod_relpath() {
  local p="$1" c rest first=1
  case "$p" in
    ''|.|/*|-*|*//*|*/) return 1 ;;
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
  rest="$p"
  while :; do
    c="${rest%%/*}"
    case "$c" in
      ..) return 1 ;;
      .) [ "$first" -eq 1 ] || return 1 ;;
    esac
    first=0
    [ "$rest" != "${rest#*/}" ] || break
    rest="${rest#*/}"
  done
  return 0
}

# pod_scriptpath PATH: a pod_relpath with no dev, proc, fd, self or std* part and no all-digit name.
pod_scriptpath() {
  pod_relpath "$1" || return 1
  case "/$1/" in
    */dev/*|*/proc/*|*/fd/*|*/self/*|*/thread-self/*|*/stdin/*|*/stdout/*|*/stderr/*) return 1 ;;
  esac
  case "${1##*/}" in
    *[!0-9]*) return 0 ;;
  esac
  return 1
}

# pod_slashed PATH: PATH holds a /, so bash, source and . read it there and never search PATH.
pod_slashed() {
  case "$1" in
    */*) return 0 ;;
  esac
  return 1
}

# pod_subval VALUE I: word I's value has no quoted code subscript or array literal, nor $'\x'.
# pod_arith_word TEXT: TEXT names no refused variable beside =, ++ or --.
#   Bash evaluates a variable's value, a [[ -eq ]] operand, a subscript and ${s:...} as
#   arithmetic, and arithmetic assigns: x=PATH=1; (( x )) set PATH with no deny, since only
#   the name x was checked, and a later bare program name then ran from the new PATH.
pod_arith_word() {
  local t w
  case "$1" in
    *=*|*++*|*--*) : ;;
    *) return 0 ;;
  esac
  t="${1//[!A-Za-z0-9_]/ }"
  set -f
  for w in $t; do
    case "$w" in
      [0-9]*) continue ;;
    esac
    if pod_env_bad "$w"; then
      set +f
      pod_no "the word $(pod_show "$1"), which arithmetic reads as an assignment to $w," "Bash evaluates a variable's value, a [[ -eq ]] operand, a subscript and \${s:...} as arithmetic, where $w=... sets $w: keep $w out of such a word."
      return
    fi
  done
  set +f
  return 0
}

# pod_arith_inner WORD: the text inside each [...] of WORD passes pod_arith_word (the lexer
#   reports a ${...} body as %M names).
pod_arith_inner() {
  local s="$1"
  while :; do
    case "$s" in
      *'['*) s="${s#*\[}"; pod_arith_word "${s%%\]*}" || return ;;
      *) break ;;
    esac
  done
  return 0
}

pod_subval() {
  pod_arith_word "$1" || return
  case "$1" in
    -|--|-[0-9]*) : ;;
    -*) pod_no "the value $(pod_show "$1")" "A value that starts with - only matters as an option, and a variable passed to git, helm, curl, tar or rsync can then switch on one that runs a program (X=--config=core.sshCommand=...; git clone \$X): write the option in the command."; return ;;
  esac
  case "${FW[$2]}" in
    *'$A'*)
      case "$1" in
        *'\'[xuUc0-7]*) pod_no "the ANSI-C value $(pod_show "$1")" "A numeric escape can spell \$( or a subscript this guard cannot read in the text: write the value with plain quotes."; return ;;
      esac
      pod_arrval "${1#\$}" || return ;;
  esac
  case "${FW[$2]}" in
    *%D*|*'$A'*) : ;;
    *)
      case "$1" in
        '('*'<('*|'('*'>('*) pod_arrval "$1"; return ;;
      esac
      return 0 ;;
  esac
  case "$1" in
    *'['*'$('*|*'['*'`'*) pod_no "the value $(pod_show "$1")" "Bash evaluates a subscript in a value it reads as arithmetic ((( x )), \${s:x}, declare -i), which runs the \$(...) in it: keep \$( and backticks out of a quoted subscript."; return ;;
  esac
  pod_arrval "$1"
}

# pod_arrval VALUE: VALUE is no ( ... ) holding $, a backtick, <( or >( (declare a=$x reparses it).
pod_arrval() {
  case "$1" in
    '('*'$'*|'('*'`'*|'('*'<('*|'('*'>('*) pod_no "the value $(pod_show "$1")" "Bash reparses a value that starts with ( as an array literal when it is assigned with declare, local or export to an array, and runs the \$(...), backtick or <(...) in it: write the array unquoted, a=(x y)."; return ;;
  esac
  return 0
}

# pod_lit I: word I reaches bash as written: no expansion, no quoted punctuation, not empty.
pod_lit() {
  [ "${FW[$1]}" = "${FR[$1]}" ] || return 1
  case "${FR[$1]}" in
    ''|*'$'*) return 1 ;;
  esac
  return 0
}

# pod_sub I: word I is no array subscript holding a quoted $ or backtick (bash evaluates it).
pod_sub() {
  case "${FW[$1]}" in
    *%D*)
      case "${FR[$1]}" in
        *'['*) pod_no "$(pod_show "${FR[$1]}")" "Bash evaluates an array subscript as arithmetic, which runs any \$(...) or backtick in it: write the subscript without a quoted \$ or backtick."; return ;;
      esac ;;
  esac
  case "${FW[$1]}" in
    *'$A'*)
      case "${FR[$1]}" in
        *'['*|*'\'[xuUc0-7]*) pod_no "the ANSI-C word $(pod_show "${FR[$1]}")" "Bash evaluates a subscript in it as arithmetic ([[ \$'a[\$(id)]' -eq 1 ]], test -v), and a numeric escape can spell one: write the word with plain quotes and no \$( in a subscript."; return ;;
      esac ;;
  esac
  return 0
}

# pod_name_ok NAME WHAT: NAME is a plain variable name WHAT may set.
pod_name_ok() {
  case "$1" in
    ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) pod_no "$2 $(pod_show "$1")" "Assign to a plain variable name ([A-Za-z_][A-Za-z0-9_]*): bash evaluates an array subscript as arithmetic, which runs any \$(...) in it."; return ;;
  esac
  if pod_env_bad "$1"; then
    pod_no "$2 $1" "$1 changes which program runs or what it loads; use another variable name."
    return
  fi
  return 0
}

# pod_value I END: POD_V is word I (empty past END), for an option that takes the next word.
pod_value() {
  POD_V=""
  [ "$1" -ge "$2" ] || POD_V="${FR[$1]}"
}

# pod_func NAME-LINE: a %F line; record the function, or refuse a name that runs something else.
pod_func() {
  local l="${1%%"$POD_GS"*}" r="${1#*"$POD_GS"}" p
  r="${r#x}"
  case "$r" in
    ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) pod_no "the function name $(pod_show "$r")" "Name a function [A-Za-z_][A-Za-z0-9_]*."; return ;;
  esac
  if [ "$l" != "$r" ]; then
    pod_no "the quoted function name $r" "Write the name unquoted."
    return
  fi
  if pod_isbuiltin "$r"; then
    pod_no "a function named $r" "$r is a bash builtin or keyword, which runs instead wherever the definition is not in effect: rename the function."
    return
  fi
  p="$(type -P "$r" 2>/dev/null)"
  if [ -n "$p" ] && ! pod_isdata "$r"; then
    pod_no "a function named $r" "$p runs instead wherever the definition is not in effect (inside \$(...), a pipeline, a branch not taken): rename the function."
    return
  fi
  POD_FUNCS="$POD_FUNCS $r"
  return 0
}

# POD_AWKSCAN: print why an awk program (ENVIRON POD_T, RS bytes for newlines) can run a command.
POD_AWKSCAN='
function die(m) { print m; exit }
function scanre(   b, c, q, e) {
  b = 0
  for (i++; i <= n; i++) {
    c = substr(t, i, 1)
    if (c == "\n") die("a regex that does not end on its line")
    if (c == "\\") { i++; continue }
    if (b) {
      if (c == "/") die("a / inside a regex bracket expression (write \\/)")
      if (c == "[" && substr(t, i + 1, 1) ~ /[:.=]/) {
        q = substr(t, i + 1, 1); e = index(substr(t, i + 2), q "]")
        if (!e || index(substr(t, i + 2, e - 1), "/") || index(substr(t, i + 2, e - 1), "\n")) die("a regex bracket expression this guard cannot read")
        i += e + 2; continue
      }
      if (c == "]") b = 0
      continue
    }
    if (c == "[") { b = 1; if (substr(t, i + 1, 1) == "^") i++; if (substr(t, i + 1, 1) == "]") i++; continue }
    if (c == "/") return
  }
  die("a regex that does not end")
}
BEGIN {
  t = ENVIRON["POD_T"]; gsub(sprintf("%c", 30), "\n", t); n = length(t); prev = "("
  for (i = 1; i <= n; i++) {
    c = substr(t, i, 1)
    if (c == " " || c == "\t" || c == "\r") continue
    if (c == "\n") { prev = ";"; continue }
    if (c == "\\") { if (substr(t, i + 1, 1) == "\n") { i++; continue } die("a backslash outside a string") }
    if (c == "#") { while (i < n && substr(t, i + 1, 1) != "\n") i++; continue }
    if (c == "\"") {
      for (i++; i <= n; i++) { c = substr(t, i, 1); if (c == "\\") { i++; continue } if (c == "\"") break; if (c == "\n") die("a string that does not end on its line") }
      if (i > n) die("a string that does not end")
      prev = "\""; continue
    }
    if (c == "/") {
      if (index("(,~!{;&|}", prev)) { scanre(); prev = "/"; continue }
      if (prev == "a") { prev = "/"; continue }
      die("a / that could be a division or a regex here")
    }
    if (c == "|") { if (substr(t, i + 1, 1) == "|") { i++; prev = "|"; continue } die("a pipe (| or |&), which runs a command") }
    if (c == "@") die("@ (gawk @load, @include or an indirect function call)")
    if (c ~ /[A-Za-z_]/) {
      j = i; while (j <= n && substr(t, j, 1) ~ /[A-Za-z0-9_]/) j++
      w = substr(t, i, j - i); i = j - 1
      if (w == "system" || w == "getline") die(w)
      prev = (w ~ /^(print|printf|return|case|do|else|exit|in|delete)$/) ? "(" : "a"; continue
    }
    if (c ~ /[0-9.]/ || c == "]") { prev = "a"; continue }
    prev = c
  }
}'

# POD_SEDSCAN: print why a GNU sed script (ENVIRON POD_T) can run a command, or cannot be read.
POD_SEDSCAN='
function die(m) { print m; exit }
function ch(k) { return substr(t, k, 1) }
function blanks() { while (i <= n && (ch(i) == " " || ch(i) == "\t")) i++ }
function re(dl,   b, c, q, e) {
  b = 0
  for (; i <= n; i++) {
    c = ch(i)
    if (c == "\n") die("a regex that does not end on its line")
    if (c == "\\") { i++; continue }
    if (b) {
      if (c == dl) die("the delimiter " dl " inside a bracket expression")
      if (c == "[" && ch(i + 1) ~ /[:.=]/) {
        q = ch(i + 1); e = index(substr(t, i + 2), q "]")
        if (!e || index(substr(t, i + 2, e - 1), dl) || index(substr(t, i + 2, e - 1), "\n")) die("a bracket expression this guard cannot read")
        i += e + 2; continue
      }
      if (c == "]") b = 0
      continue
    }
    if (c == "[") { b = 1; if (ch(i + 1) == "^") i++; if (ch(i + 1) == "]") i++; continue }
    if (c == dl) { i++; return }
  }
  die("a regex that does not end")
}
function part(dl,   c) {
  for (; i <= n; i++) { c = ch(i); if (c == "\\") { i++; continue } if (c == "\n") die("an s or y part that does not end on its line"); if (c == dl) { i++; return } }
  die("an s or y command that does not end")
}
function delim(   c) {
  c = ch(i)
  if (c == "" || c == "\n" || c == "\\") die("a delimiter this guard cannot read")
  i++; return c
}
function addr(   dl) {
  if (ch(i) ~ /[0-9]/) { while (ch(i) ~ /[0-9]/) i++; if (ch(i) == "~") { i++; while (ch(i) ~ /[0-9]/) i++ } return 1 }
  if (ch(i) == "$") { i++; return 1 }
  if (ch(i) == "/") { i++; re("/"); while (ch(i) == "I" || ch(i) == "M") i++; return 1 }
  if (ch(i) == "\\") { i++; dl = delim(); re(dl); while (ch(i) == "I" || ch(i) == "M") i++; return 1 }
  return 0
}
BEGIN {
  t = ENVIRON["POD_T"]; gsub(sprintf("%c", 30), "\n", t); n = length(t); i = 1
  while (i <= n) {
    c = ch(i)
    if (c == " " || c == "\t" || c == ";" || c == "\n" || c == "}") { i++; continue }
    if (c == "#") { while (i <= n && ch(i) != "\n") i++; continue }
    if (addr()) {
      blanks()
      if (ch(i) == ",") { i++; blanks(); if (ch(i) == "+" || ch(i) == "~") { i++; while (ch(i) ~ /[0-9]/) i++ } else if (!addr()) die("an address range with no end") }
    }
    blanks(); while (ch(i) == "!") { i++; blanks() }
    c = ch(i); i++
    if (c == "") die("an address with no command")
    if (c == "{") continue
    if (c == "e") die("the e command, which runs a shell command")
    if (c == "s") {
      dl = delim(); re(dl); part(dl)
      while (i <= n) {
        c = ch(i)
        if (c == "e") die("the s///e flag, which runs the result as a shell command")
        if (c == "w") { while (i <= n && ch(i) != "\n") i++; break }
        if (c !~ /[gpiImM0-9]/) break
        i++
      }
    }
    else if (c == "y") { dl = delim(); part(dl); part(dl) }
    else if (c == "a" || c == "i" || c == "c") { while (i <= n && ch(i) != "\n") { if (ch(i) == "\\") i++; i++ } }
    else if (c == "b" || c == "t" || c == "T" || c == ":") { blanks(); while (i <= n && ch(i) !~ /[; \t\n}]/) i++ }
    else if (c == "r" || c == "R" || c == "w" || c == "W") { while (i <= n && ch(i) != "\n") i++ }
    else if (c == "q" || c == "Q" || c == "l" || c == "L") { blanks(); while (ch(i) ~ /[0-9]/) i++ }
    else if (c == "v") { while (i <= n && ch(i) !~ /[;\n}]/) i++ }
    else if (!index("=dDgGhHnNpPxzF", c)) die("the sed command " c)
    blanks(); c = ch(i)
    if (i <= n && c != ";" && c != "\n" && c != "}" && c != "#") die("text after a sed command")
  }
}'

# pod_scan PROGRAM WORD WHAT: refuse WHAT when the awk/sed scan of WORD names a reason.
pod_scan() {
  local why
  why="$(POD_T="$2" awk "$1" 2>/dev/null)" || why="a scan this guard could not run (awk failed)"
  [ -n "$why" ] || return 0
  pod_no "$3 with $why" "Print with awk or sed and redirect the shell's output; run other programs from the shell, where this guard judges them."
}

pod_v_awk() {
  local i="$1" end="$2" prog="$3" j
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      --) i=$((i + 1)); break ;;
      -v|-F) i=$((i + 2)); continue ;;
      -v?*|-F?*) : ;;
      -*) pod_no "$prog $(pod_show "${FR[$i]}")" "awk is admitted with -F and -v only: -f, -W (mawk), -e, -i and -l (gawk) load or run a program text this guard does not read."; return ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$end" ] || { pod_no "$prog with no program text in the command" "Write the awk program in the command (awk '{ print \$1 }' f): a program read from input runs unread."; return; }
  case "${FW[$i]}" in
    *'$'*) pod_no "an awk program built at run time" "Write the program in single quotes; pass values with -v NAME=VALUE."; return ;;
  esac
  if [ -n "$POD_REPL" ]; then
    j="$1"
    while [ "$j" -le "$i" ]; do
      case "${FR[$j]}" in
        *"$POD_REPL"*) pod_no "$POD_REPL in $prog's options or program" "The replaced word becomes program text or an option: pass it as a file operand or -v NAME=$POD_REPL."; return ;;
      esac
      j=$((j + 1))
    done
  fi
  pod_scan "$POD_AWKSCAN" "${FR[$i]}" "an awk program"
}

pod_v_sed() {
  local i="$1" end="$2" w script="" have=0 first="" dd=0 o c
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    if [ "$dd" -eq 0 ]; then
      case "$w" in
        --) dd=1; i=$((i + 1)); continue ;;
        --*)
          pod_lopt "$w" "expression file in-place line-length null-data zero-terminated quiet silent sandbox separate unbuffered regexp-extended posix debug follow-symlinks help version" \
            || { pod_no "sed $(pod_show "$w")" "Use sed's documented options."; return; }
          case "$POD_LO" in
            expression)
              case "$w" in
                *=*) o="${w#*=}" ;;
                *) i=$((i + 1)); pod_value "$i" "$end"; o="$POD_V" ;;
              esac
              case "${FW[$i]:-}" in *'$'*) pod_no "a sed script built at run time" "Write the script in single quotes."; return ;; esac
              script="$script$POD_RS$o"; have=1 ;;
            file) pod_no "sed --file" "A script read from a file runs unread: write it in the command."; return ;;
            line-length) case "$w" in *=*) : ;; *) i=$((i + 1)) ;; esac ;;
          esac
          i=$((i + 1)); continue ;;
        -?*)
          o="${w#-}"
          while [ -n "$o" ]; do
            c="${o%"${o#?}"}"
            o="${o#?}"
            case "$c" in
              n|E|r|s|u|z) continue ;;
              i) o=""; break ;;
              l) [ -n "$o" ] || i=$((i + 1)); o=""; break ;;
              e)
                if [ -z "$o" ]; then i=$((i + 1)); pod_value "$i" "$end"; o="$POD_V"; fi
                case "${FW[$i]:-}" in *'$'*) pod_no "a sed script built at run time" "Write the script in single quotes."; return ;; esac
                script="$script$POD_RS$o"; have=1; o=""; break ;;
              f) pod_no "sed -f" "A script read from a file runs unread: write it in the command."; return ;;
              *) pod_no "sed -$c" "Use sed's documented options."; return ;;
            esac
          done
          i=$((i + 1)); continue ;;
      esac
    fi
    [ -n "$first" ] || first="$i"
    i=$((i + 1))
  done
  if [ "$have" -eq 0 ]; then
    [ -n "$first" ] || { pod_no "sed with no script" "Write the sed script in the command."; return; }
    case "${FW[$first]}" in *'$'*) pod_no "a sed script built at run time" "Write the script in single quotes."; return ;; esac
    script="${FR[$first]}"
  fi
  if [ -n "$POD_REPL" ]; then
    case "$script" in
      *"$POD_REPL"*) pod_no "$POD_REPL in a sed script" "The replaced word becomes script text: pass it as a file operand."; return ;;
    esac
  fi
  pod_scan "$POD_SEDSCAN" "$script" "a sed script"
}

pod_v_printf() {
  local i="$1" end="$2" f re
  [ "$i" -lt "$end" ] || return 0
  case "${FW[$i]}:${FR[$i]}" in
    *'$A'*:'$%'*) : ;;
    *'$A'*) pod_no "printf $(pod_show "${FR[$i]}")" "An ANSI-C first word can spell -v (\$'-v' PATH): start the format with %, or write it with plain quotes."; return ;;
  esac
  case "${FR[$i]}" in
    -v) pod_value "$((i + 1))" "$end"; pod_name_ok "$POD_V" "printf -v" || return; i=$((i + 2)) ;;
    -v?*) pod_name_ok "${FR[$i]#-v}" "printf -v" || return; i=$((i + 1)) ;;
  esac
  [ "${FR[$i]:-}" != -- ] || i=$((i + 1))
  [ "$i" -lt "$end" ] || return 0
  f="${FR[$i]}"
  case "${FW[$i]}" in
    *'$A'*)
      case "$f" in
        *'\'[xuUc0-7]*) pod_no "printf's format $(pod_show "$f")" "A numeric escape can spell %n: write the format with plain quotes."; return ;;
      esac ;;
    *'$'*) pod_no "printf's format $(pod_show "$f")" "A format built at run time can hold %n, which writes into the variable its argument names: write the format literally."; return ;;
  esac
  case "${FW[$i]}" in
    *[*?[{]*) pod_no "printf's format $(pod_show "$f")" "Bash expands a glob or brace list in the format into a file name or words this guard never reads, %n among them: quote the format."; return ;;
  esac
  re='%[-+ #0-9.*$'"'"']*[hlLqjzt]*n'
  if [[ $f =~ $re ]]; then
    pod_no "printf %n" "%n writes the count of bytes printed into the variable its argument names (printf 'x%n' PATH sets PATH): print the count another way."
    return
  fi
  return 0
}

# pod_v_names START END PROG NOARG ARG NAMEOPT: an assigning builtin's options, then its names.
pod_v_names() {
  local i="$1" end="$2" prog="$3"
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      --) i=$((i + 1)); break ;;
      -?*)
        pod_cluster "${FR[$i]}" "$4" "$5" || { pod_no "$prog -$POD_CL" "Use $prog's documented options."; return; }
        if [ "$POD_CV" = C ]; then
          pod_no "$prog -C" "Its callback is a string bash runs as code: loop over the lines instead."
          return
        fi
        if [ -n "$POD_CV" ] && [ -z "$POD_CA" ]; then
          i=$((i + 1))
          pod_value "$i" "$end"
          POD_CA="$POD_V"
        fi
        if [ -n "$POD_CV" ] && [ "$POD_CV" = "$6" ]; then
          pod_name_ok "$POD_CA" "$prog -$6" || return
        fi ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  while [ "$i" -lt "$end" ]; do
    pod_name_ok "${FR[$i]}" "$prog" || return
    i=$((i + 1))
  done
  return 0
}

pod_v_declare() {
  local i="$1" end="$2" prog="$3" w an ab fmode=0 xmode=0
  [ "$prog" != export ] || xmode=1
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) i=$((i + 1)); break ;;
      -*n*|+*n*) pod_no "$prog $w" "A nameref makes later uses of the name read or set another variable, which this guard cannot follow: assign the variable itself."; return ;;
      [-+]?*)
        pod_cluster "$w" "aAfFgilrtuxpI" "" || { pod_no "$prog -$POD_CL" "Use $prog's documented options."; return; }
        case "$w" in *[fF]*) fmode=1 ;; esac
        case "$w" in -*x*) xmode=1 ;; esac ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  if [ "$fmode" -eq 1 ] && [ "$xmode" -eq 1 ]; then
    pod_no "$prog with -f and -x" "An exported function runs in every script this command starts, in place of the program of that name: call the function in this command only."
    return
  fi
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    an="${w%%=*}"
    an="${an%+}"
    ab="${an%%[[]*}"
    if [ "$fmode" -eq 1 ] && [ "$an" != "$w" ]; then
      pod_no "$prog -f $(pod_show "$w")" "Define a function with NAME() { ...; }."
      return
    fi
    if [ "$ab" != "$an" ]; then
      pod_sub "$i" || return
    fi
    if [ "$an" != "$w" ]; then
      pod_arrval "${w#*=}" || return
      pod_subval "${w#*=}" "$i" || return
    fi
    pod_name_ok "$ab" "$prog" || return
    i=$((i + 1))
  done
  return 0
}

pod_v_subscript() {
  local i="$1" end="$2"
  while [ "$i" -lt "$end" ]; do
    pod_sub "$i" || return
    i=$((i + 1))
  done
  return 0
}

pod_v_wait() {
  local i="$1" end="$2"
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      --) : ;;
      -?*)
        pod_cluster "${FR[$i]}" "nf" "p" || { pod_no "wait -$POD_CL" "Use wait, wait -n or wait -f."; return; }
        if [ "$POD_CV" = p ]; then
          if [ -z "$POD_CA" ]; then
            i=$((i + 1))
            pod_value "$i" "$end"
            POD_CA="$POD_V"
          fi
          pod_name_ok "$POD_CA" "wait -p" || return
        fi ;;
      *) pod_sub "$i" || return ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# The shell options a pod command may turn on (-) or off (+), as set letters and -o names. Each
# one left out changes how bash parses later words or which program they run: -k (keyword) moves
# every later NAME=VALUE word into the program's environment past every name refusal here, -a
# (allexport) exports each function defined after it into the scripts the command runs, where it
# replaces the program of that name, -H and history re-read the text, and posix mode expands
# aliases. shopt's names follow the same rule: extglob makes a ( in a word a pattern that DYN_LEXER
# reads as a subshell, nullglob drops an unmatched word so the next takes its place (helm -n x*
# template plugin install ./p runs helm plugin install), and expand_aliases runs aliases.
POD_SET_ON="befhmnuvxBCEPT"
POD_SET_OFF="abefhmnuvxBCEPTH"
POD_SETO_ON=" braceexpand errexit errtrace functrace hashall monitor noclobber noexec noglob notify nounset physical pipefail verbose xtrace "
POD_SETO_OFF="$POD_SETO_ON allexport histexpand history posix "
POD_SHOPT_ON=" dotglob globstar failglob nocaseglob nocasematch lastpipe inherit_errexit globasciiranges "
POD_SHOPT_OFF="$POD_SHOPT_ON nullglob extglob expand_aliases sourcepath "

# pod_optname NAME ON|OFF: NAME is a set -o option a pod command may turn on (ON) or off (OFF).
pod_optname() {
  local l="$POD_SETO_ON"
  [ "$2" = ON ] || l="$POD_SETO_OFF"
  case "$l" in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# pod_v_set START END: set's options, read up to --, - or its first operand, which must be plain.
pod_v_set() {
  local i="$1" end="$2" w o c ok on
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --|-) return 0 ;;
      -*) ok="$POD_SET_ON"; on=ON ;;
      +*) ok="$POD_SET_OFF"; on=OFF ;;
      *[!A-Za-z0-9_./=:@%^,-]*) pod_no "set $(pod_show "$w")" "An expansion, glob or brace list in set's first operand can expand to an option (a file named -k): write options literally and put values after --, set -- \"\$@\"."; return ;;
      *) return 0 ;;
    esac
    o="${w#?}"
    while [ -n "$o" ]; do
      c="${o%"${o#?}"}"
      o="${o#?}"
      if [ "$c" = o ]; then
        i=$((i + 1))
        [ "$i" -lt "$end" ] || return 0
        if ! pod_optname "${FR[$i]}" "$on"; then
          pod_no "set ${w%"${w#?}"}o $(pod_show "${FR[$i]}")" "set -o admits errexit, nounset, pipefail, xtrace, verbose, noglob, noclobber, errtrace, functrace, hashall, monitor, noexec, notify and physical; keyword, allexport, histexpand, history, posix, vi and emacs change how later words are parsed or which program runs."
          return
        fi
        continue
      fi
      case "$ok" in
        *"$c"*) : ;;
        *) pod_no "set ${w%"${w#?}"}$c" "set admits -e -u -x -v -f -n -b -h -m -B -C -E -P -T and +a, +H: -k moves every later NAME=VALUE word into the program's environment, and -a exports the functions defined after it into the scripts this command runs."; return ;;
      esac
    done
    i=$((i + 1))
  done
  return 0
}

# pod_v_shopt START END: shopt may read any option, and set or unset only the listed ones.
pod_v_shopt() {
  local i="$1" end="$2" w o s="" so=0 l
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      *[!A-Za-z0-9_-]*) pod_no "shopt $(pod_show "$w")" "Name shopt's options literally (shopt -s dotglob): an expansion, glob or brace list can expand to -s and a name."; return ;;
    esac
    i=$((i + 1))
  done
  i="$1"
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) i=$((i + 1)); break ;;
      -?*)
        o="${w#-}"
        case "$o" in
          *[!supqo]*) pod_no "shopt $w" "Use shopt -s, -u, -p, -q or -o."; return ;;
        esac
        case "$o" in *s*) s=ON ;; esac
        case "$o" in *u*) s=OFF ;; esac
        case "$o" in *o*) so=1 ;; esac ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ -n "$s" ] || return 0
  l="$POD_SHOPT_ON"
  [ "$s" = ON ] || l="$POD_SHOPT_OFF"
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    if [ "$so" -eq 1 ]; then
      pod_optname "$w" "$s" || { pod_no "shopt -o $(pod_show "$w")" "shopt -o sets a set -o option: errexit, nounset, pipefail, xtrace and the others set -o admits."; return; }
    else
      case "$l" in
        *" $w "*) : ;;
        *) pod_no "shopt $(pod_show "$w")" "shopt may set dotglob, globstar, failglob, nocaseglob, nocasematch, lastpipe, inherit_errexit and globasciiranges, and unset those, nullglob, extglob, expand_aliases and sourcepath: nullglob drops an unmatched word and shifts the next into its place (helm -n x* template plugin install), extglob changes how a ( in a word is parsed, and expand_aliases runs aliases."; return ;;
      esac
    fi
    i=$((i + 1))
  done
  return 0
}

# pod_v_unset START END: unset's options, then literal names that are not refused variables.
pod_v_unset() {
  local i="$1" end="$2" w b
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      -[fvn]|-[fvn][fvn]) : ;;
      --) : ;;
      *)
        b="${w%%\[*}"
        case "$b" in
          ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) pod_no "unset $(pod_show "$w")" "Name the variable literally: a variable, glob or brace list can expand to PATH or an option."; return ;;
        esac
        pod_sub "$i" || return
        if pod_env_bad "$b"; then
          pod_no "unset $b" "With PATH unset bash searches the current directory for a program, and the other refused names change which program runs or what it loads: leave $b as it is."
          return
        fi ;;
    esac
    i=$((i + 1))
  done
  return 0
}

pod_v_shell() {
  local i="$1" end="$2" prog="$3" w
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) i=$((i + 1)); break ;;
      --norc|--noprofile|--posix) : ;;
      --rcfile|--init-file)
        i=$((i + 1))
        if [ "$i" -ge "$end" ] || ! pod_lit "$i" || ! pod_scriptpath "${FR[$i]}"; then
          pod_no "$prog $w with no literal relative file" "Name the startup file by a literal relative path in the workspace."
          return
        fi ;;
      -|--*) pod_no "$prog $w" "A shell is admitted with -e -u -x -v -n -o NAME, --norc, --noprofile, --posix, --rcfile FILE and one script file: write the code to a workspace file and run bash <relative path>."; return ;;
      [-+]?*)
        pod_cluster "$w" "euxvn" "o" || { pod_no "$prog -$POD_CL" "-c runs a string, -s and -i read stdin, -l and -O change startup: write the code to a workspace file and run bash <relative path>."; return; }
        if [ "$POD_CV" = o ] && [ -z "$POD_CA" ]; then
          i=$((i + 1))
          if [ "$i" -ge "$end" ] || ! pod_lit "$i"; then
            pod_no "$prog $w with no literal option name" "Name the option literally (-o pipefail)."
            return
          fi
          POD_CA="${FR[$i]}"
        fi
        if [ "$POD_CV" = o ]; then
          case "$w" in
            -*) POD_V=ON ;;
            *) POD_V=OFF ;;
          esac
          if ! pod_optname "$POD_CA" "$POD_V"; then
            pod_no "$prog ${w%"${w#?}"}o $(pod_show "$POD_CA")" "A shell is admitted with the -o options set admits (errexit, nounset, pipefail, xtrace ...): keyword, allexport, histexpand and posix change how the script's words are parsed or which program they run."
            return
          fi
        fi ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  if [ "$i" -lt "$end" ]; then
    if pod_lit "$i" && pod_scriptpath "${FR[$i]}" && pod_slashed "${FR[$i]}"; then
      POD_SCRIPT="$prog"
      return 0
    fi
    pod_no "$prog $(pod_show "${FR[$i]}")" "A shell runs only a script named by a literal relative path in the workspace with a / in it (bash scripts/x.sh, bash ./x.sh): a bare name is looked up on PATH, and a variable, an absolute path, ../, a dev, proc or fd part or an all-digit name can name code this guard never sees."
    return
  fi
  if [ "$POD_IN" = lit ]; then
    POD_SCRIPT="$prog"
    return 0
  fi
  pod_no "$prog with no script file" "A shell reading a pipe, heredoc or here-string runs code this guard never reads: write it to a workspace file and run bash <relative path>."
}

pod_v_source() {
  local i="$1" end="$2" prog="$3"
  if [ "$i" -lt "$end" ] && [ "${FR[$i]}" = -- ]; then
    i=$((i + 1))
  fi
  if [ "$i" -lt "$end" ] && pod_lit "$i" && pod_scriptpath "${FR[$i]}" && pod_slashed "${FR[$i]}"; then
    POD_SCRIPT="$prog"
    return 0
  fi
  pod_value "$i" "$end"
  pod_no "$prog $(pod_show "$POD_V")" "source and . read only a file named by a literal relative path in the workspace with a / in it (source ./lib.sh): a bare name is looked up on PATH, and /dev/stdin, /proc, fd/0, <(...), a variable or ../ can be code this guard never sees."
}

pod_v_trap() {
  local i="$1" end="$2"
  [ "$i" -lt "$end" ] || return 0
  case "${FR[$i]}" in
    -l|-p|-lp|-pl) return 0 ;;
    --) i=$((i + 1)) ;;
  esac
  [ $((i + 1)) -lt "$end" ] || return 0
  [ "${FW[$i]}" != %Z ] || return 0
  [ "${FR[$i]}" != - ] || return 0
  if pod_lit "$i"; then
    case " $POD_FUNCS " in
      *" ${FR[$i]} "*) return 0 ;;
    esac
  fi
  pod_no "trap $(pod_show "${FR[$i]}")" "trap's action is a string bash parses again when the signal comes: define a function in the same command and name it (f() { ...; }; trap f EXIT)."
}

pod_v_command() {
  local i="$1" end="$2"
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      -v|-V|-pv|-pV|-vp|-Vp) return 0 ;;
      -p) : ;;
      --) i=$((i + 1)); break ;;
      -*) pod_no "command $(pod_show "${FR[$i]}")" "Use command -v NAME, or command PROGRAM ..."; return ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$end" ] || return 0
  pod_prog "$i" "$end" wrap
}

pod_v_env() {
  local i="$1" end="$2" w
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      -) pod_no "env -" "Use env -i for an empty environment."; return ;;
      --) i=$((i + 1)); break ;;
      --*)
        pod_lopt "$w" "ignore-environment null unset chdir split-string block-signal default-signal ignore-signal list-signal-handling debug help version" \
          || { pod_no "env $(pod_show "$w")" "Use env's documented options."; return; }
        case "$POD_LO" in
          ignore-environment|null) : ;;
          unset|chdir)
            case "$w" in
              *=*) POD_V="${w#*=}" ;;
              *) i=$((i + 1)); pod_value "$i" "$end" ;;
            esac
            [ "$POD_LO" != unset ] || pod_name_ok "$POD_V" "env --unset" || return ;;
          *) pod_no "env --$POD_LO" "--split-string reparses its string into a command line, and the signal options are no shape executor agents use: run the program plainly."; return ;;
        esac ;;
      -?*)
        pod_cluster "$w" "i0" "uCS" || { pod_no "env -$POD_CL" "Use env -i, -u NAME or -C DIR."; return; }
        if [ "$POD_CV" = S ]; then
          pod_no "env -S" "It reparses its string into a command line this guard does not read: run the program plainly."
          return
        fi
        if [ -n "$POD_CV" ] && [ -z "$POD_CA" ]; then
          i=$((i + 1))
          pod_value "$i" "$end"
          POD_CA="$POD_V"
        fi
        [ "$POD_CV" != u ] || pod_name_ok "$POD_CA" "env -u" || return ;;
      *=*) pod_name_ok "${w%%=*}" env || return ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$end" ] || return 0
  pod_prog "$i" "$end" wrap
}

pod_v_timeout() {
  local i="$1" end="$2" w
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) i=$((i + 1)); break ;;
      -s|-k) i=$((i + 1)) ;;
      -s?*|-k?*|-v) : ;;
      --*)
        pod_lopt "$w" "signal kill-after preserve-status foreground verbose help version" \
          || { pod_no "timeout $(pod_show "$w")" "Use timeout's documented options."; return; }
        case "$POD_LO" in
          signal|kill-after) case "$w" in *=*) : ;; *) i=$((i + 1)) ;; esac ;;
          preserve-status|foreground|verbose) : ;;
          *) pod_no "timeout --$POD_LO" "Use timeout's documented options."; return ;;
        esac ;;
      -*) pod_no "timeout $(pod_show "$w")" "Use timeout -s SIG, -k DURATION, --preserve-status, --foreground or -v."; return ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  pod_value "$i" "$end"
  case "$POD_V" in
    ''|*[!0-9.smhd]*|[smhd]*|*[smhd]?*) pod_no "timeout with the duration $(pod_show "$POD_V")" "Write the duration literally (timeout 30 ..., timeout 2m ...)."; return ;;
  esac
  i=$((i + 1))
  [ "$i" -lt "$end" ] || { pod_no "timeout with no program" "Name the program to run."; return; }
  pod_prog "$i" "$end" wrap
}

pod_v_xargs() {
  local i="$1" end="$2" w o c r=""
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) i=$((i + 1)); break ;;
      --*)
        pod_lopt "$w" "null arg-file delimiter eof replace max-lines max-args max-procs max-chars interactive process-slot-var no-run-if-empty open-tty verbose exit show-limits help version" \
          || { pod_no "xargs $(pod_show "$w")" "Use xargs's documented options."; return; }
        case "$POD_LO" in
          null|no-run-if-empty|verbose|exit|show-limits|eof|max-lines) : ;;
          replace) case "$w" in *=?*) r="${w#*=}" ;; *) r='{}' ;; esac ;;
          arg-file|delimiter|max-args|max-procs|max-chars) case "$w" in *=*) : ;; *) i=$((i + 1)) ;; esac ;;
          *) pod_no "xargs --$POD_LO" "--interactive and --open-tty need a terminal the pod has not, and --process-slot-var sets a variable: drop the option."; return ;;
        esac ;;
      -?*)
        o="${w#-}"
        while [ -n "$o" ]; do
          c="${o%"${o#?}"}"
          o="${o#?}"
          case "$c" in
            0|r|t|x) continue ;;
            I|J) if [ -n "$o" ]; then r="$o"; else i=$((i + 1)); pod_value "$i" "$end"; r="$POD_V"; fi; break ;;
            i) r="$o"; [ -n "$r" ] || r='{}'; break ;;
            e|l) break ;;
            a|d|E|L|n|P|s|R|S) [ -n "$o" ] || i=$((i + 1)); break ;;
            *) pod_no "xargs -$c" "-p and -o need a terminal the pod has not; use xargs's documented options."; return ;;
          esac
        done ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$end" ] || return 0
  if [ -n "$r" ]; then
    case "${FR[$i]}" in
      *"$r"*) pod_no "xargs with its replace string in the program word" "Name the program literally and pass $r as its argument."; return ;;
    esac
  fi
  case "$r" in
    *[*?[]*) pod_no "xargs with the replace string $(pod_show "$r")" "A glob can expand to another word, the program among them: write the replace string literally ({})."; return ;;
  esac
  POD_REPL="$r"
  pod_prog "$i" "$end" xargs
}

pod_v_find() {
  local i="$1" end="$2" w j k
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      -H|-L|-P|-E|-X|-s|-x|-O[0-9]*) : ;;
      -D|-f) i=$((i + 1)) ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      -*|'('|')'|'!'|',') break ;;
    esac
    i=$((i + 1))
  done
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      -name|-iname|-path|-ipath|-wholename|-iwholename|-regex|-iregex|-lname|-ilname|-type|-xtype|-maxdepth|-mindepth) i=$((i + 2)) ;;
      -mtime|-mmin|-atime|-amin|-ctime|-cmin|-newer|-anewer|-cnewer|-newer[aBcmt][aBcmt]|-perm|-size|-user|-group) i=$((i + 2)) ;;
      -uid|-gid|-links|-inum|-samefile|-used|-fstype|-fprint|-fprint0|-fls|-printf|-context|-regextype) i=$((i + 2)) ;;
      -files0-from) pod_no "find -files0-from" "Its starting points can begin with -, so {} after -exec can be an option of the program it runs: name the starting points in the command."; return ;;
      -fprintf) i=$((i + 3)) ;;
      -print|-print0|-ls|-prune|-quit|-delete|-depth|-empty|-executable|-readable|-writable|-true|-false) i=$((i + 1)) ;;
      -nouser|-nogroup|-xdev|-mount|-follow|-noleaf|-daystart|-ignore_readdir_race|-noignore_readdir_race) i=$((i + 1)) ;;
      -warn|-nowarn|-not|-a|-and|-o|-or|'!'|'('|')'|',') i=$((i + 1)) ;;
      -exec|-execdir)
        j=$((i + 1))
        k="$j"
        while [ "$k" -lt "$end" ]; do
          [ "${FR[$k]}" != ';' ] || break
          if [ "${FR[$k]}" = + ] && [ "$k" -gt "$j" ] && [ "${FR[$((k - 1))]}" = '{}' ]; then
            break
          fi
          k=$((k + 1))
        done
        [ "$k" -lt "$end" ] || { pod_no "find $w with no ; or + ending it" "End it with \\; or {} +."; return; }
        [ "$j" -lt "$k" ] || { pod_no "find $w with no program" "Name the program."; return; }
        POD_REPL='{}'
        pod_prog "$j" "$k" exec || return
        POD_REPL=""
        i=$((k + 1))
        continue ;;
      -ok|-okdir) pod_no "find $w" "It asks on a terminal the pod has not: use -exec."; return ;;
      *) pod_no "the find primary $(pod_show "$w")" "Use find's documented tests and actions; -exec runs a program, which is judged in turn."; return ;;
    esac
    [ "$i" -le "$end" ] || { pod_no "find $w with no argument" "Give the test its argument."; return; }
  done
  return 0
}

pod_v_git() {
  local i="$1" end="$2" w sub
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      -C|--git-dir|--work-tree) i=$((i + 2)); continue ;;
      --git-dir=*|--work-tree=*|--no-pager|-P|--literal-pathspecs|--no-optional-locks) : ;;
      -*) pod_no "git $(pod_show "$w")" "A global option other than -C, --git-dir, --work-tree, --no-pager, -P, --literal-pathspecs and --no-optional-locks can run a configured program (-c core.pager=..., --exec-path)."; return ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$end" ] || return 0
  sub="${FR[$i]}"
  i=$((i + 1))
  case "$sub" in
    status|log|diff|show|tag|branch|remote|rev-parse|rev-list|ls-files|ls-tree|cat-file|describe|shortlog|blame) : ;;
    grep|fetch|clone|ls-remote|checkout|switch|restore|merge-file|merge-base|config|init|add|commit|reset|stash|apply) : ;;
    *) pod_no "git $(pod_show "$sub")" "That subcommand (or an alias) can run another program, or is no shape executor agents use; helm-side work uses status, log, diff, show, clone, fetch, checkout and friends."; return ;;
  esac
  case "$sub" in
    clone) pod_git_opts "$i" "$end" clone "upload-pack config template" uc ;;
    fetch) pod_git_opts "$i" "$end" fetch "upload-pack" "" ;;
    ls-remote) pod_git_opts "$i" "$end" ls-remote "upload-pack" u ;;
    grep) pod_git_opts "$i" "$end" grep "open-files-in-pager" O ;;
    config) pod_git_config "$i" "$end" ;;
  esac
}

# pod_git_opts START END SUB LONG SHORT: refuse SUB's options that name a program to run.
pod_git_opts() {
  local i="$1" end="$2" w
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) return 0 ;;
      --*)
        if pod_lbad "$w" "$4" ""; then
          pod_no "git $3 --$POD_LO" "It names a program or a template git runs: drop it."
          return
        fi ;;
      -?*)
        if [ -n "$5" ]; then
          case "${w#-}" in
            *["$5"]*) pod_no "git $3 $(pod_show "$w")" "It names a program or a config git runs: drop it."; return ;;
          esac
        fi ;;
    esac
    i=$((i + 1))
  done
  return 0
}

pod_git_config() {
  local i="$1" end="$2" w read=0 first=1
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --get|--get-all|--get-regexp|--list|-l) read=1 ;;
      --global|--local|--system|--show-origin|--show-scope|--name-only|-z|--null|--includes|--no-includes) : ;;
      -*) pod_no "git config $(pod_show "$w")" "git config is admitted as a read only (--get, --get-all, --get-regexp, --list): a written core.pager or alias runs a program."; return ;;
      get|list) [ "$first" -eq 0 ] || read=1; first=0 ;;
      *) first=0 ;;
    esac
    i=$((i + 1))
  done
  [ "$read" -eq 0 ] || return 0
  pod_no "git config without --get or --list" "git config is admitted as a read only: a written core.pager or alias runs a program."
}

POD_CURL_OK="silent show-error location fail fail-with-body output remote-name remote-name-all create-dirs output-dir retry retry-delay retry-max-time retry-connrefused retry-all-errors max-time connect-timeout compressed head include insecure verbose write-out user-agent header range continue-at http1.1 http2 ipv4 ipv6 proto proto-redir max-redirs no-progress-meter progress-bar max-filesize"

# pod_v_curl START END: curl as a download only: allowlisted options, headers from a short list.
pod_v_curl() {
  local i="$1" end="$2" w o c k h=0
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    if [ -n "$POD_REPL" ]; then
      case "$w" in
        *"$POD_REPL"*) pod_no "$POD_REPL as a word of curl" "The replaced word can be an option (a file named -T): run curl with its words written out."; return ;;
      esac
    fi
    if [ "$h" -eq 1 ]; then
      h=0
      pod_curl_header "$w" || return
      i=$((i + 1))
      continue
    fi
    case "$w" in
      --) break ;;
      --header) h=1 ;;
      --header=*) pod_curl_header "${w#--header=}" || return ;;
      --*)
        o="${w#--}"
        o="${o%%=*}"
        case " $POD_CURL_OK " in
          *" $o "*) o="" ;;
        esac
        if [ -n "$o" ]; then
          pod_no "curl $(pod_show "${w%%=*}")" "In a pod curl only downloads, with -s -S -L -f -o -O -I -i -k -v -w -A -H -C -r and their long forms, --retry*, --max-time, --connect-timeout, --compressed, --create-dirs, --proto: no upload, method, data, query, cookie, proxy, config file or credentials."
          return
        fi ;;
      -?*)
        o="${w#-}"
        k=0
        while [ -n "$o" ]; do
          c="${o%"${o#?}"}"
          o="${o#?}"
          case "$c" in
            s|S|L|f|O|I|i|k|v|4|6|'#') : ;;
            H) [ -n "$o" ] && { pod_curl_header "$o" || return; } || h=1; break ;;
            o|w|A|m|C|r) break ;;
            *) pod_no "curl -$c" "In a pod curl only downloads, with -s -S -L -f -o -O -I -i -k -v -w -A -H -C -r and their long forms: no upload, method, data, query, cookie, proxy, config file or credentials."; return ;;
          esac
        done ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# pod_curl_header VALUE: a literal header from a short list that carries no credential.
pod_curl_header() {
  local l
  l="$(printf '%s' "${1%%:*}" | tr 'A-Z' 'a-z')"
  case "$1" in
    *'$'*|*'`'*) pod_no "the curl header $(pod_show "$1")" "A header built at run time can carry a secret: write the header literally."; return ;;
  esac
  case "$l" in
    accept|accept-encoding|accept-language|user-agent|range|if-none-match|if-modified-since|cache-control) return 0 ;;
  esac
  pod_no "the curl header $(pod_show "$1")" "In a pod curl sends only Accept*, User-Agent, Range, If-None-Match, If-Modified-Since and Cache-Control headers: no credential or API-key header."
}

# pod_v_tf START END NAME: tofu/terraform with literal words only, judged by tf_refusal.
#   The CLI scans read the command text, where find -exec's {} and xargs input are not the words
#   tofu receives: find apply -exec tofu {} -auto-approve \; ran tofu apply with no deny. So in a
#   pod every word must be written out (no variable, substitution, glob or replaced word) and the
#   words themselves must pass tf_refusal: version, or a fmt that writes no file.
pod_v_tf() {
  local i="$1" end="$2" name="$3" w words="" why
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    if ! pod_lit "$i"; then
      pod_no "$name $(pod_show "$w")" "Write $name's words out literally: a variable, substitution or quoted word can name any subcommand."
      return
    fi
    case "$w" in
      *[*?[]*) pod_no "the glob $(pod_show "$w") after $name" "A glob can expand to a file named like a flag (-write=true): name the files."; return ;;
    esac
    if [ -n "$POD_REPL" ]; then
      case "$w" in
        *"$POD_REPL"*) pod_no "$POD_REPL as a word of $name" "The replaced word can name any subcommand (a file named apply): run $name with its words written out."; return ;;
      esac
    fi
    words="$words $w"
    i=$((i + 1))
  done
  why="$(tf_refusal "$words")"
  [ -n "$why" ] || return 0
  pod_no "$name $(pod_show "$why")" "Only $name version and a fmt that writes no file (fmt -check, -write=false, fmt -) run here."
}

pod_v_helm() {
  local i="$1" end="$2" w sub
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      -n|--namespace|--registry-config|--repository-config|--repository-cache|--burst-limit|--qps) i=$((i + 2)); continue ;;
      -n?*|--namespace=*|--registry-config=*|--repository-config=*|--repository-cache=*|--burst-limit=*|--qps=*|--debug) : ;;
      -*) pod_no "helm $(pod_show "$w")" "A global flag other than -n, --debug and the registry, repository and rate-limit flags is no shape executor agents use."; return ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$end" ] || return 0
  sub="${FR[$i]}"
  case "$sub" in
    template|lint|show|inspect|pull|fetch|dependency|dep|repo|search|version|env|list|ls|history|hist|get|package|create|verify|completion) : ;;
    *) pod_no "helm $(pod_show "$sub")" "helm runs an unknown subcommand as a plugin binary, and plugin, push, registry and test reach outside the workspace: render with helm template, read with helm show."; return ;;
  esac
  i=$((i + 1))
  while [ "$i" -lt "$end" ]; do
    case "${FR[$i]}" in
      --post-renderer|--post-renderer=*|--post-renderer-args|--post-renderer-args=*) pod_no "helm --post-renderer" "It runs a program on the rendered manifests: post-process the output of helm template in the shell instead."; return ;;
    esac
    i=$((i + 1))
  done
  return 0
}

pod_v_tar() {
  local i="$1" end="$2" w first=1 force=0 j fv=0 v
  j="$i"
  while [ "$j" -lt "$end" ]; do
    [ "${FR[$j]}" != --force-local ] || force=1
    j=$((j + 1))
  done
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    v=""
    if [ "$fv" -eq 1 ]; then
      fv=0
      v="$w"
      w=""
    fi
    case "$w" in
      '') : ;;
      --*)
        if [ "$w" != -- ] && pod_lbad "$w" "to-command use-compress-program checkpoint-action info-script new-volume-script rsh-command rmt-command" checkpoint; then
          pod_no "tar --$POD_LO" "It runs a program for each member or volume: extract to files and process them in the shell."
          return
        fi
        case "$w" in
          --file) fv=1 ;;
          --fi*=*) v="${w#*=}" ;;
        esac ;;
      -*)
        case "$w" in
          *[IF]*) pod_no "tar $(pod_show "$w")" "-I and -F run a program: use -z, -j or -J, and extract to files."; return ;;
          *f*) v="${w#*f}"; [ -n "$v" ] || fv=1 ;;
        esac ;;
      *)
        if [ "$first" -eq 1 ]; then
          case "$w" in
            *[IF]*) pod_no "tar $(pod_show "$w")" "-I and -F run a program: use -z, -j or -J, and extract to files."; return ;;
            *f*) fv=1 ;;
          esac
        fi
        if [ "$force" -eq 0 ]; then
          case "$w" in
            *:*) pod_no "tar with $(pod_show "$w")" "tar reads HOST:PATH as a remote archive over rsh: name a local file, or add --force-local."; return ;;
          esac
        fi ;;
    esac
    if [ "$force" -eq 0 ]; then
      case "$v" in
        *:*) pod_no "tar with the archive $(pod_show "$v")" "tar reads HOST:PATH as a remote archive over rsh: name a local file, or add --force-local."; return ;;
      esac
    fi
    first=0
    i=$((i + 1))
  done
  return 0
}

pod_v_rsync() {
  local i="$1" end="$2" w dd=0
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    if [ "$dd" -eq 0 ]; then
      case "$w" in
        --) dd=1; i=$((i + 1)); continue ;;
        --*)
          if pod_lbad "$w" "rsh rsync-path daemon" ""; then
            pod_no "rsync --$POD_LO" "It runs a remote shell or program: copy between local paths."
            return
          fi
          if pod_lbad "$w" "files-from" ""; then
            case "$w" in
              *=*) POD_V="${w#*=}" ;;
              *) pod_value "$((i + 1))" "$end" ;;
            esac
            case "$POD_V" in
              *:*) pod_no "rsync --files-from $(pod_show "$POD_V")" "HOST:PATH runs a remote shell: name a local file."; return ;;
            esac
          fi
          i=$((i + 1)); continue ;;
        -?*)
          case "${w#-}" in
            *e*) pod_no "rsync $(pod_show "$w")" "-e runs a remote shell: copy between local paths."; return ;;
          esac
          i=$((i + 1)); continue ;;
      esac
    fi
    case "$w" in
      *:*) pod_no "rsync to or from $(pod_show "$w")" "HOST:PATH runs a remote shell: copy between local paths."; return ;;
    esac
    i=$((i + 1))
  done
  return 0
}

pod_v_sort() {
  local i="$1" end="$2" w
  while [ "$i" -lt "$end" ]; do
    w="${FR[$i]}"
    case "$w" in
      --) return 0 ;;
      --*)
        if pod_lbad "$w" "compress-program" ""; then
          pod_no "sort --$POD_LO" "It runs a program on sort's temporary files: drop it."
          return
        fi ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# pod_prog I END MODE: judge word I as the program of words I..END-1. MODE first is a command's
# own program; wrap, xargs and exec are run by env/timeout/command, xargs and find -exec, which
# reach PATH, never a function; builtin is builtin's operand.
pod_prog() {
  local i="$1" end="$2" mode="$3" p name j who
  case "$mode" in
    xargs) who=xargs ;;
    exec) who="find -exec" ;;
    *) who="a wrapper" ;;
  esac
  p="${FR[$i]}"
  if ! pod_lit "$i"; then
    pod_no "the program word $(pod_show "$p")" "A program named by a variable, substitution, glob, quoted punctuation or an empty word runs what this guard cannot read: call the program by its literal name."
    return
  fi
  case "$p" in
    '['|':') : ;;
    *[!A-Za-z0-9_./+-]*) pod_no "the program word $(pod_show "$p")" "Call the program by its literal name."; return ;;
  esac
  name="$p"
  case "$p" in
    */*)
      name="${p##*/}"
      case "${p%/*}" in
        /bin|/usr/bin|/usr/local/bin|/opt/homebrew/bin) : ;;
        *) pod_no "the program path $(pod_show "$p")" "Run a program by its name or from /bin, /usr/bin or /usr/local/bin (a copy elsewhere can be any binary under that name); run a workspace script with bash <relative path>."; return ;;
      esac
      [ -n "$name" ] || { pod_no "the program path $(pod_show "$p")" "Name a program."; return; } ;;
  esac
  case " $POD_FUNCS " in
    *" $name "*)
      case "$mode" in
        first) [ "$name" != "$p" ] || return 0 ;;
        builtin) : ;;
        *) pod_no "the function $name as the program $who runs" "$who runs the program on PATH, not the function: call the function directly."; return ;;
      esac ;;
  esac
  case "$mode" in
    wrap|xargs|exec)
      case "$name" in
        env|timeout|command|builtin|time|xargs|exec|nice|nohup|sudo|bash|sh|zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh|source|.|eval|trap|find|watch)
          pod_no "$name as the program $who runs" "Run one program per wrapper, by its literal name: a nested wrapper, shell or find runs a program this guard cannot see."
          return ;;
      esac ;;
  esac
  j=$((i + 1))
  if pod_isdata "$name"; then
    case "$name" in
      cd|pushd|popd) POD_CD=1 ;;
      wait|getopts|test|'[')
        while [ "$j" -lt "$end" ]; do
          case "$name:${FW[$j]}" in
            test:*|'[:'*) : ;;
            *'$A'*) pod_no "an ANSI-C word (\$'...') after $name" "It can spell an option this guard cannot read (\$'-p' PATH): write the word with plain quotes."; return ;;
          esac
          case "${FW[$j]}" in
            *'{'*','*'}'*|*'{'*'..'*'}'*) pod_no "the brace list $(pod_show "${FR[$j]}") after $name" "Bash expands it into words this guard never reads, an option among them (wait -n {-p,PATH}): write the words out."; return ;;
          esac
          j=$((j + 1))
        done
        j=$((i + 1)) ;;
    esac
    case "$mode:$name" in
      xargs:yq) pod_no "xargs yq" "xargs appends its input to yq's words, which can enable its system operator: run yq with its words written out."; return ;;
    esac
    case "$name" in
      test|'[') pod_v_subscript "$j" "$end" ;;
      unset) pod_v_unset "$j" "$end" ;;
      set) pod_v_set "$j" "$end" ;;
      shopt) pod_v_shopt "$j" "$end" ;;
      wait) pod_v_wait "$j" "$end" ;;
      getopts) pod_value "$((j + 1))" "$end"; pod_name_ok "$POD_V" getopts ;;
      yq)
        while [ "$j" -lt "$end" ]; do
          case "${FR[$j]}" in
            --security-enable*) pod_no "yq $(pod_show "${FR[$j]}")" "It lets the expression run programs (system): read and write YAML with yq's default security."; return ;;
          esac
          j=$((j + 1))
        done ;;
      *) return 0 ;;
    esac
    return
  fi
  if [ "$mode" = xargs ]; then
    case "$name" in
      awk|gawk|mawk|nawk) : ;;
      *) pod_no "xargs $name" "xargs appends its input as more words, and $name reads options among them (sort --compress-program, sed -e, git --upload-pack): run $name directly, or give xargs a program whose options run nothing."; return ;;
    esac
  fi
  case "$name" in
    git|helm) : ;;
    *)
      while [ "$j" -lt "$end" ]; do
        case "$name:${FW[$j]}" in
          printf:*) : ;;
          *'$A'*) pod_no "an ANSI-C word (\$'...') after $name" "Its value is not its text, so this guard cannot read the option it spells: write the word with plain quotes."; return ;;
        esac
        if [ "$name" != printf ] || [ "$j" -eq $((i + 1)) ]; then
          case "${FW[$j]}" in
            *'{'*','*'}'*|*'{'*'..'*'}'*) pod_no "the brace list $(pod_show "${FR[$j]}") after $name" "Bash expands it into words this guard never reads, an option among them ({--to-command=x,f}): write the words out."; return ;;
          esac
        fi
        j=$((j + 1))
      done
      j=$((i + 1)) ;;
  esac
  case "$name" in
    printf) pod_v_printf "$j" "$end" ;;
    read) pod_v_names "$j" "$end" read rse adinNptu a ;;
    [m]apfile|[r]eadarray) pod_v_names "$j" "$end" "$name" t cdnOsuC "" ;;
    declare|typeset|local|export|readonly) pod_v_declare "$j" "$end" "$name" ;;
    hash)
      while [ "$j" -lt "$end" ]; do
        case "${FR[$j]}" in
          -*p*) pod_no "hash -p" "It binds a name to any file, which then runs under that name."; return ;;
        esac
        j=$((j + 1))
      done ;;
    bash|sh) pod_v_shell "$j" "$end" "$name" ;;
    source|.) pod_v_source "$j" "$end" "$name" ;;
    exec) [ "$j" -ge "$end" ] || { pod_no "exec $(pod_show "${FR[$j]}")" "exec is admitted with redirections only (exec 2>&1): run the program plainly."; return; } ;;
    trap) pod_v_trap "$j" "$end" ;;
    command) pod_v_command "$j" "$end" ;;
    builtin) [ "$j" -ge "$end" ] || pod_prog "$j" "$end" builtin ;;
    env) pod_v_env "$j" "$end" ;;
    timeout) pod_v_timeout "$j" "$end" ;;
    xargs) pod_v_xargs "$j" "$end" ;;
    find) pod_v_find "$j" "$end" ;;
    git) pod_v_git "$j" "$end" ;;
    helm) pod_v_helm "$j" "$end" ;;
    curl) pod_v_curl "$j" "$end" ;;
    tofu|terraform) pod_v_tf "$j" "$end" "$name" ;;
    tar) pod_v_tar "$j" "$end" ;;
    rsync) pod_v_rsync "$j" "$end" ;;
    sort) pod_v_sort "$j" "$end" ;;
    awk|gawk|mawk|nawk) pod_v_awk "$j" "$end" "$name" ;;
    sed) pod_v_sed "$j" "$end" ;;
    zsh|dash|ksh|mksh|fish|ash|yash|posh|rbash|lksh) pod_no "$name" "Only bash and sh run here, on a literal relative script file."; return ;;
    eval|alias|enable|compgen|complete|fc|bind|let|watch) pod_no "$name" "It runs a string or a stored command this guard never reads (watch reparses through sh -c, let evaluates subscripts): run the command plainly."; return ;;
    *) pod_no "$(pod_show "$name")" "It is not a program executor agents run here: use one that is (ls, grep, jq, yq, sed, awk, helm template, git ...), or write the steps to a workspace script and run bash <relative path>."; return ;;
  esac
}

# pod_shape LINE: one line of DYN_LEXER pod output; status 0 admits it, 1 refuses it (POD_WHY).
pod_shape() {
  local line="$1" lex raw ifs="$IFS" i k n w r t an ab
  POD_WHY=""
  case "$line" in
    '%E'*) pod_no "a command this guard cannot read the way bash will (a quote, \$(, \${, backtick or ( left open, a heredoc delimiter that is no plain word, a ; or newline inside a case pattern, a quoted \$ or backtick or @P inside \${...}, \$[...], a quote or a lone ) inside \$((...)) or ((...)), a # or a heredoc start inside [[ ]], where an extglob pattern reads them as text, an extglob @( !( +( *( or ?( outside [[ ]], or, inside \`...\`, a comment, a backslash before \$, \` or \\, or a backtick inside quotes or a nested substitution)" "Close every quote and substitution, use a plain word ([A-Za-z0-9_.-]) as a heredoc delimiter, keep quoted \$ and backticks out of \${...}, write \$((...)) for \$[...] with no quotes inside, quote a # inside [[ ]], and use \$(...) instead of backticks."; return ;;
    '%V '*)
      w="${line#%V }"
      if [ "$w" = '!' ]; then
        pod_no "\${!NAME:=...}" "It assigns to the variable NAME holds, which this guard cannot see (x=GIT_SSH_COMMAND): assign the variable by its name."
        return
      fi
      pod_env_bad "$w" || return 0
      pod_no "\${$w:=...} or \${$w[...]}, which can set $w," "$w changes which program runs or what it loads; use another variable name."
      return ;;
    '%M '*)
      set -f
      for w in ${line#%M }; do
        if [ "$w" = %DYN ]; then
          set +f
          pod_no "arithmetic that assigns through an expansion (\$v=1, \$v++)" "Bash assigns to the variable the expansion names, which this guard cannot see (v=PATH): assign the variable by its name."
          return
        fi
        if pod_env_bad "$w"; then
          set +f
          pod_no "arithmetic on $w" "$w changes which program runs or what it loads; use another variable name."
          return
        fi
      done
      set +f
      return 0 ;;
    '%F '*) pod_func "${line#%F }"; return ;;
    *"$POD_GS"*) : ;;
    *) pod_no "a command this guard could not read" "Simplify it."; return ;;
  esac
  lex="${line%%"$POD_GS"*}"
  raw="${line#*"$POD_GS"}"
  set -f
  IFS=' '
  RW=($lex)
  IFS="$POD_US"
  RR=($raw)
  IFS="$ifs"
  set +f
  n=${#RW[@]}
  if [ "$n" -ne "${#RR[@]}" ]; then
    pod_no "a command this guard could not read (its words did not line up)" "Simplify it."
    return
  fi
  # Redirections out: FW and FR keep the words, POD_IN says whether stdin is a literal file.
  FW=()
  FR=()
  POD_N=0
  POD_IN=""
  k=0
  while [ "$k" -lt "$n" ]; do
    w="${RW[$k]}"
    r="${RR[$k]#x}"
    t="${w#\{}"
    t="${t%\}}"
    case "{$t}:${t%%\[*}" in
      "$w":[A-Za-z_]*)
        case "${t%%\[*}" in
          *[!A-Za-z0-9_]*) : ;;
          *) pod_no "the word $(pod_show "$r")" "Before a redirection or a heredoc it sets NAME to a file descriptor number in the shell itself: use a plain number such as 3, or quote the braces."; return ;;
        esac ;;
    esac
    case "$w" in
      '{'*'}<'*|'{'*'}>'*) pod_no "the redirection $(pod_show "$r")" "{NAME}> sets NAME to a file descriptor number in the shell itself (PATH, BASH_CMDS ...): use a plain number, 3>file."; return ;;
    esac
    t="${w#"${w%%[!0-9]*}"}"
    if [ "$t" = "$w" ] && { [ "$r" = '<(' ] || [ "$r" = '>(' ]; }; then
      t=""
    fi
    case "$t" in
      '<'|'>'|'>>'|'<>'|'>|'|'&>'|'&>>'|'<&'|'>&'|'<<<')
        k=$((k + 1))
        [ "$k" -lt "$n" ] || { pod_no "a redirection with no target" "Name the file."; return; }
        if [ "$t" = '<<<' ]; then
          pod_arith_word "${RR[$k]#x}" || return
        fi
        if [ "$t" = '<' ] && { [ "$t" = "$w" ] || [ "$w" = '0<' ]; }; then
          r="${RR[$k]#x}"
          if [ "${RW[$k]}" = "$r" ] && pod_scriptpath "$r"; then POD_IN="${POD_IN:-lit}"; else POD_IN=other; fi
        else
          case "$t" in '<'*) POD_IN=other ;; esac
        fi
        k=$((k + 1))
        continue ;;
      '<<'*|'<&'*|'<>'*) POD_IN=other; k=$((k + 1)); continue ;;
      '<'*)
        if { [ "$t" = "$w" ] || [ "${w%%<*}" = 0 ]; } && [ "${w#*<}" = "${r#*<}" ] && pod_scriptpath "${r#*<}"; then
          POD_IN="${POD_IN:-lit}"
        else
          POD_IN=other
        fi
        k=$((k + 1))
        continue ;;
      '>'*|'&>'*) k=$((k + 1)); continue ;;
    esac
    pod_arith_inner "$r" || return
    FW[$POD_N]="$w"
    FR[$POD_N]="$r"
    POD_N=$((POD_N + 1))
    k=$((k + 1))
  done
  i=0
  while [ "$i" -lt "$POD_N" ]; do
    w="${FW[$i]}"
    case "$w" in
      '!'|'{'|if|then|else|elif|do|while|until) i=$((i + 1)); continue ;;
      time) i=$((i + 1)); [ "${FR[$i]:-}" != -p ] || i=$((i + 1)); continue ;;
      '}'|fi|done|esac)
        [ $((i + 1)) -lt "$POD_N" ] || return 0
        pod_no "$(pod_show "${FR[$((i + 1))]}") after $w" "End the compound command with ; or a newline first."
        return ;;
      '[[')
        k=$((i + 1))
        while [ "$k" -lt "$POD_N" ]; do
          pod_sub "$k" || return
          pod_arith_word "${FR[$k]}" || return
          k=$((k + 1))
        done
        return 0 ;;
      for)
        k=$((i + 1))
        [ "$k" -lt "$POD_N" ] || return 0
        pod_lit "$k" || { pod_no "for $(pod_show "${FR[$k]}")" "Loop over a plain variable name."; return; }
        pod_name_ok "${FR[$k]}" for || return
        k=$((k + 1))
        while [ "$k" -lt "$POD_N" ]; do
          pod_arith_word "${FR[$k]}" || return
          k=$((k + 1))
        done
        return 0 ;;
      case) return 0 ;;
      select|coproc) pod_no "$w" "Use a for or while loop, or run the command plainly."; return ;;
    esac
    r="${FR[$i]}"
    case "$r" in
      [A-Za-z_]*=*)
        an="${r%%=*}"
        an="${an%+}"
        ab="${an%%[[]*}"
        case "$ab" in
          *[!A-Za-z0-9_]*) : ;;
          *)
            if [ "$ab" != "$an" ]; then
              pod_sub "$i" || return
            fi
            pod_subval "${r#*=}" "$i" || return
            if pod_env_bad "$ab"; then
              pod_no "the assignment $ab=..." "$ab changes which program runs or what it loads; use another variable name."
              return
            fi
            i=$((i + 1))
            continue ;;
        esac ;;
    esac
    break
  done
  [ "$i" -lt "$POD_N" ] || return 0
  POD_REPL=""
  pod_prog "$i" "$POD_N" first
}

if [ -n "${TASK_FILE:-}" ]; then
  # The awk lexer cannot be interrupted, so the clock is read before it starts.
  pod_clock
  pod_lexed="$(printf '%s\n' "$POD_SRC" | awk -v pod=1 "$DYN_LEXER" 2>/dev/null)" \
    || deny "this guard could not read the command (awk failed), so it is refused in an executor pod (Safety Invariant #2)."
  pod_ifs="$IFS"
  IFS='
'
  set -f
  for pod_line in $pod_lexed; do
    IFS="$pod_ifs"
    pod_clock
    if ! pod_shape "$pod_line"; then
      set +f
      deny "$POD_WHY"
    fi
    set -f
    IFS='
'
  done
  set +f
  IFS="$pod_ifs"
  # A script path is judged against the workspace, so after any cd, pushd or popd in the same
  # command (cdable_vars or CDPATH can hide where a relative cd lands) the path means nothing:
  # `cd /proc && A=$'\n<code>' bash self/environ` runs A's value. Order-free, as functions and loops
  # can run the cd before a script line that comes earlier in the text.
  if [ "$POD_CD" -eq 1 ] && [ -n "$POD_SCRIPT" ]; then
    deny "$POD_SCRIPT after cd, pushd or popd in the same command is refused: in an executor pod this guard admits only the program shapes executor agents use (Safety Invariant #2). Its relative path is read from a directory this guard does not know (cd /dev, then stdin): run it from the workspace, in its own command."
  fi
fi

# Known gap, accepted: `bash <script>` (or `sh`/`zsh <script>`) is invisible to this
# hook — a denied verb inside a script runs undetected. Covered elsewhere — the
# executor also declares these as disallowedTools deny rules (matched per command
# segment), the pod has no cluster credentials at all, and CLI sessions still surface
# a permission prompt. Deliberately not closed here (see docs/adr/0008 §"known gaps").
exit 0
