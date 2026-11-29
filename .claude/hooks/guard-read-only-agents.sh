#!/usr/bin/env bash
# PreToolUse hook — Safety Invariant #3: read-only agents never create, modify, or delete files.
#
# Denies, for the five read-only agents (and for every tool call of a pod running one of the
# four read-only task kinds), Bash commands that write a file:
#   - output redirects to anything but /dev/null, /dev/stdout, /dev/stderr or an fd dup
#   - tee with a file operand
#   - cp mv rm rmdir mkdir touch ln truncate install chmod chown mktemp, and dd of=<file>
#   - in-place editors: sed -i / -I (BSD) / --in-place, perl -i, yq -i / --inplace
#   - in-place (de)compressors: gunzip, bunzip2, bzip2, gzexe, znew, zforce, bzip2recover
#     always; gzip unless a literal -c / --stdout / --to-stdout precedes the first operand and
#     any `--`; and gzip or a zcat-family reader in a command the text shows setting GZIP or
#     running `set -a` / `-k` (allexport / keyword); the gaps below say what it misses
#   - find -delete / -fprint* / -fls, and find -exec <one of the write verbs>; find primaries
#     after an -exec … \; or {} + span are still checked
#   - fetchers that save files: helm pull|fetch|package, helm dependency build|update,
#     helm template --output-dir / --dependency-update, curl -o/-O, wget without -O -
#   - eval, env -S / --split-string, and bash/sh/dash/zsh -c: the command string is text this
#     hook cannot read, so (rule: inside scope, a command not shown to write nothing is
#     refused) it is refused; so is an env option word that is quoted or holds an expansion
#
# Why a hook and not just prose: the cards and helm-chart-diff already said "no file writes",
# and on the loki 13.7.2 -> 16.1.1 chart-diff helm-analyzer still wrote /tmp/old.yaml and
# /tmp/new.yaml with `helm template … >` when its changed-defaults script could not run. The
# breach surfaced only as a line in the report's Notes. guard-cluster-commands.sh is Invariant
# #2's hook and its tofu redirect rule ALLOWS /tmp/* — widening it would blur what that
# invariant means (runner.ts denyRulesFor says the same), so this is a separate file.
# ADR-0016 already rejected relaxing Invariant #3, so there is no sanctioned scratch path:
# every sanctioned step compares renders in memory with diff <(…) <(…).
#
# WHO IS CALLING — two runtimes, two different signals, both verified:
#   - Claude Code CLI: a subagent's tool call carries `agent_type` (a bare name such as
#     "helm-analyzer"); the main thread carries none. In RO_AGENTS => CLI scope.
#   - Executor pod (SDK 0.1.77): the PreToolUse input has NO agent field at all. The pod's
#     task is $TASK_FILE (/config/task.json, set by internal/agentengine/claudeagent.go),
#     whose `.kind` in RO_KINDS => pod scope. The hook cannot tell the pod's main thread from
#     its subagent, so the whole session is bound; that is intended, and the pod scope's ONE
#     difference is that the main thread's [PLATFORM-RUN] outputs stay writable:
#     upgrade/out/result.json and upgrade/out/report.md, bare, ./ or /workspace/, by EXACT
#     string (never a prefix — a prefix match would admit upgrade/out/x.tmp and
#     upgrade/out/../anything), and only by a plain stdout redirect or heredoc. upgrade/out/
#     is pre-created by runner.ts, so mkdir stays refused. The CLI scope gets no allowance:
#     there a read-only agent returns its report and the conductor saves it.
#   - Anything else — no agent_type, a write-capable agent, an unreadable or malformed
#     TASK_FILE, a kind outside RO_KINDS, a non-Bash tool, an older CLI that sends no
#     agent_type — exits 0 silently, the repo's fail-open convention for unrecognised input.
#   RO_AGENTS / RO_KINDS stay single-line: .claude/contract-tests/readonlyguard.test.mjs and
#   helmup.test.mjs parse them and pin them to Invariant #3's prose and to READ_ONLY_KINDS
#   in runner.ts.
#
# HOW THE COMMAND IS READ — one awk program, fed on stdin (never -v, which would eat the
# backslashes that \>, \; and continuations depend on). It is a single left-to-right lexer:
#   - backslash-newline continuations are joined as they are met, so `sed \` + `-i f` is one
#     command; they are NOT joined inside a QUOTED-delimiter heredoc body (<<'EOF', <<"EOF",
#     <<\EOF), where bash does not join either — a report line ending in `\` would otherwise
#     swallow the EOF line and deny a legal write. In an UNQUOTED-delimiter body (<<EOF) bash
#     does join, and compares the joined line to the delimiter, so the hook joins there too;
#     otherwise it would end the body early and lex body text as commands
#   - heredoc bodies are read once the operator line ends and every quote on it has closed
#     (bash defers the body past an open quote, so the hook does too). A quoted-delimiter body
#     is skipped. An unquoted-delimiter body is NOT inert: bash runs $( ), $(( )) and
#     backticks in it, so `cat <<EOF` + `$(helm template x > /tmp/a)` writes. Its lines are
#     lexed in a heredoc state where only those three are live (`"` and `'` are literal, `\`
#     escapes only $, backtick and \), and a deny from there tells the caller to quote the
#     delimiter. A heredoc opened inside such a body, or a substitution left open at its
#     delimiter, is unparseable and denies
#   - quotes are tracked in ONE pass (none / single / double / $'…'), so the apostrophe
#     inside "<the environment's current values file>" (helm-chart-diff Step 4) never opens
#     a span; a singles-first-then-doubles pass would, and would deny the skill's own block.
#     Quoted text is MASKED, not deleted: it stays in the word, so `> "/tmp/x"` still has
#     its target, but a `>` inside quotes is never an operator
#   - $( … ) and backticks are lexed as their own segments even inside double quotes, so
#     `echo "$(helm template x > /tmp/a)"` is seen; $(( … )) and (( … )) are dropped
#   - <( … ) and >( … ) are process substitutions, scanned as their own segments
# Inside scope, a command the lexer cannot finish (unterminated quote, heredoc that never
# closes, unclosed substitution, redirect with no target) DENIES: the caller is known to be
# read-only and the command cannot be shown to write nothing. A timed-out hook does not deny,
# which is why this is one linear awk pass and never a bash per-character loop: a pod can
# heredoc tens of KB into report.md, and ${s:i:1} on bash 3.2 is quadratic on that.
#
# This hook only denies or stays silent. It never emits `allow`: that would bypass the
# permission system for whatever else the command does.
#
# Known accepted gaps (a floor, not a proof). Each of these runs with no deny:
#   - writes inside a sanctioned script run as `bash <script>` (same gap as
#     guard-cluster-commands.sh), and a shell fed its commands on stdin (`bash -s`,
#     `| sh`, `bash <<'EOF'`): the same blindness as -c, left open because the script form is
#     sanctioned and refusing stdin shells would widen the closed list
#   - writes the text does not show (python3 -c "open(…,'w')", awk '{print > "f"}')
#   - a write verb reached through a variable (`$cmd x`)
#   - the contents of ${…}: a parameter expansion is kept as one opaque word, so
#     `${x:-$(cp a b)}` runs its substitution unseen
#   - writers outside the closed list: sort -o, xz / unxz / lzma, zstd, lz4, pigz / unpigz,
#     compress / uncompress, tar -x, unzip, patch, split, rsync, unlink, shred, mkfifo, and the
#     git writers (git clone, sanctioned in helm-scout's card, roadmap A41; git restore /
#     checkout / apply / stash); roadmap mission readonly-guard-archivers carries the
#     compressors among them
#   - a wrapper's long option with a separate value, read as the command: `xargs --max-args 1
#     gunzip`, `timeout --signal KILL 5 gunzip f`
#   - an xargs -I replace-string inside a gzip cluster (`xargs -IX gzip -dXc`): X is a letter
#     to the flag scan, and xargs makes it any text
#   - a $'…' escape inside the sed / perl / yq / curl / wget / shell option clusters
#     (`sed -$'\x69'`): the lexer keeps the escape's letters, not the character it stands for
#   - a GZIP the text does not show set: inherited from the session's environment, or set
#     through a name it cannot read (`export $V`, a sourced file); an allexport or keyword
#     option it cannot see (inherited, `set -$V`); and, while GZIP is already exported, a
#     reassignment it does not read as one (`for GZIP in …`, `${GZIP:=…}`, `printf -v GZ{IP,}`)
#   - a brace-expanded command word or assignment name, read as written (pre-existing):
#     `{gzip,} f`, `{rm,} f`, `env GZ{IP,X}=-S gzip -c f`
#
# Known accepted over-refusals: gzip is let through only when a stdout flag is PROVEN in
# effect, so anything the flag scan cannot prove is refused even when it writes nothing:
#   - gzip with no file operand (`| gzip -d`, `gzip -d < f.gz`, `gzip -d -`): stdin to stdout,
#     but refused; the sanctioned decode is `gzip -dc`
#   - gzip -t, gzip -l, gzip --version
#   - a -c after the first operand (`gzip f -c`): GNU permutes it into effect, but under
#     POSIXLY_CORRECT it is a file name and gzip replaces `f`, so it is never proof
#   - an abbreviated long option (`--stdo`, `--suf`): gzip accepts prefixes, and `--s` alone is
#     shared by --stdout, --suffix and --synchronous, so only exact names count and any other
#     `--…` closes the options region
#   - an option word that is quoted, escaped or holds an expansion or glob (`gzip "-c" f`,
#     `gzip '-dc' f`, `gzip -c$X f`), and a glued -S value (`gzip -S.x -dc f`): only a bare
#     `-[A-Za-z0-9]+` word is a cluster, because `-9$X`, `-9$'\x53'` or `-d"$X"` can turn
#     into -S at run time and eat the -c after it
#   - a -S / --suffix value or a `--…=` word holding `$ * ? [ {`: word splitting, an empty
#     expansion or a glob can move a later -S or the -c itself (`gzip -S $U -c f`)
#   - gzip or zcat, gzcat, zgrep, zdiff, zmore, zless and the like in a command seen setting
#     GZIP (`GZIP=…`, `export GZIP=…`, `read GZIP`, `printf -vGZIP`, a `{` in a name given to
#     export, declare, local, read and the like) or running `set -a` / `-k` / `-o allexport` /
#     `-o keyword`: Apple and pre-1.10 GNU gzip put $GZIP before argv, so GZIP=-S eats the -c.
#     A printf word that is just GZIP counts too (`printf '%s\n' GZIP; zcat f.gz`)
#   - gunzip -c, bunzip2 -c, bzip2 -dc: the always-writers are refused whatever their flags;
#     zcat and bzcat are the stdout forms
#
# Portability: bash 3.2 / BSD userland (macOS) and Debian (executor image, mawk). POSIX awk
# only: no gensub, no 3-arg match, no length(array), no {n,m} intervals. No declare -A, no
# mapfile, no grep -P, no \s. jq preferred, python3 then sed as fallbacks.
set -u

RO_AGENTS="helm-upgrade helm-scout helm-analyzer helm-k8s-compat helm-crd-analyzer"
RO_KINDS="chart-diff k8s-compat crd-requirements release-notes"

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

# task_kind FILE — the task's `.kind`, empty on any read or parse failure.
task_kind() {
  if command -v jq >/dev/null 2>&1; then
    jq -r '.kind | strings' "$1" 2>/dev/null | head -1
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c '
import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit(0)
v=d.get("kind") if isinstance(d,dict) else None
print(v if isinstance(v,str) else "")
' "$1" 2>/dev/null
  else
    sed -n 's/.*"kind"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -1
  fi
}

TOOL_NAME=$(json_field '.tool_name' 'tool_name')
[ "$TOOL_NAME" = "Bash" ] || exit 0
COMMAND=$(json_field '.tool_input.command' 'tool_input.command')
[ -n "$COMMAND" ] || exit 0
AGENT_TYPE=$(json_field '.agent_type' 'agent_type')

set -f

in_list() {
  local w="$1" x
  for x in $2; do
    [ "$w" = "$x" ] && return 0
  done
  return 1
}

SCOPE=""
if [ -n "$AGENT_TYPE" ] && in_list "$AGENT_TYPE" "$RO_AGENTS"; then
  SCOPE="cli"
elif [ -n "${TASK_FILE:-}" ] && [ -f "$TASK_FILE" ] && [ -r "$TASK_FILE" ]; then
  KIND=$(task_kind "$TASK_FILE")
  if [ -n "$KIND" ] && in_list "$KIND" "$RO_KINDS"; then
    SCOPE="pod"
  fi
fi
[ -n "$SCOPE" ] || exit 0

# The reason is printf'd into JSON: an unescaped " or \ in a target would make the deny
# unreadable to the harness, and an unreadable deny is no deny — the write runs.
json_escape() {
  printf '%s' "$1" | tr -d '\000-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$(json_escape "$1")"
  exit 0
}

# Verdict protocol: nothing (no write seen), or one line "<kind><TAB><detail>".
LEXER='
function reset_seg(d) {
  CMD[d] = ""; WR[d] = ""; TO[d] = 0; SK[d] = 0; RP[d] = ""; RFD[d] = ""
  AX[d] = ""; HS[d] = ""; HD2[d] = ""; WOK[d] = 0; FX[d] = 0; FM[d] = 0; LW[d] = ""
}
function verdict(kind, detail) {
  printf "%s%s\t%s\n", (HB ? "hb-" : ""), kind, detail
  exit 0
}
function push(t) {
  D++
  CT[D] = t; Q[D] = "n"; W[D] = ""; WS[D] = 0; WQ[D] = 0; AP[D] = 0
  reset_seg(D)
}
function pop() {
  flush()
  seg_end(D)
  D--
}
function flush() {
  if (WS[D] || W[D] != "") word_done(D, W[D])
  W[D] = ""; WS[D] = 0; WQ[D] = 0
}
function sep() {
  flush()
  seg_end(D)
}
function seg_end(d) {
  if (RP[d] != "") verdict("parse", "redirect " RP[d] " has no target")
  cmd_end(d)
  reset_seg(d)
}
# Checks owed when the words of a command run out: at a segment end, or at the end of find -exec.
function cmd_end(d) {
  if (CMD[d] == "wget" && !WOK[d]) verdict("fetch", "wget (it saves the download to a file; use wget -qO-)")
  if (CMD[d] == "gzip" && !WOK[d]) verdict("gzip", "gzip")
  if (CMD[d] in GZF) GZS = 1
  if (AX[d] == "curl-o") verdict("parse", "curl -o has no value")
}
function find_resume(d) {
  cmd_end(d)
  CMD[d] = "find"; FM[d] = 0; AX[d] = ""; HS[d] = ""; HD2[d] = ""; WOK[d] = 0; SK[d] = 0; LW[d] = ""
}
function pod_ok(t) {
  if (t ~ /(^|\/)\.\.(\/|$)/) return 0
  return (t in POD)
}
function check_redirect(op, fd, t) {
  if (op == "<" || op == "<<<" || op == "<&") return
  if (op == ">&" && (t ~ /^[0-9]+-?$/ || t == "-")) return
  if (t in DEVOK) return
  if (scope == "pod" && (op == ">" || op == ">>") && (fd == "" || fd == "1") && pod_ok(t)) return
  verdict("redirect", t)
}
function base(w,    b) {
  b = w
  sub(/.*\//, "", b)
  return b
}
# expands W: holds text bash may expand into other or more words; index() keeps [ out of a bracket.
function expands(w) {
  return (w ~ /[$*?{]/ || index(w, "["))
}
function scan_cluster(w, hits, takes,    k, ch, m) {
  m = length(w)
  for (k = 2; k <= m; k++) {
    ch = substr(w, k, 1)
    if (index(hits, ch)) { CL_CH = ch; CL_VAL = substr(w, k + 1); return "hit" }
    if (index(takes, ch)) return (k == m) ? "next" : "val"
  }
  return ""
}
function word_done(d, w,    op, fd) {
  if (RP[d] != "") {
    op = RP[d]; fd = RFD[d]; RP[d] = ""; RFD[d] = ""
    if (op == "<<" || op == "<<-") { NH++; HQ[NH] = w; HT[NH] = (op == "<<-"); HU[NH] = !WQ[d]; return }
    check_redirect(op, fd, w)
    return
  }
  if (FM[d] && (w == ";" || (w == "+" && LW[d] == "{}"))) { find_resume(d); return }
  LW[d] = w
  if (SK[d] > 0) { SK[d]--; return }
  if (CMD[d] == "") { prefix(d, w); return }
  arg(d, w)
}
function prefix(d, w,    b, r) {
  if (w ~ /^[A-Za-z_][A-Za-z_0-9]*\+?=/) { if (w ~ /^GZIP\+?=/) GZE = 1; return }
  if (w in KW) return
  if (WR[d] != "") {
    if (w ~ /^-/) {
      # env -S / --split-string re-splits a string into the command; -P takes a value too.
      if (WR[d] == "env") {
        if (WQ[d] || expands(w) || substr(w, 1, 3) == "--s") verdict("reparse", "env " w)
        if (w ~ /^-[^-]/) r = scan_cluster(w, "S", "uCP")
        if (r == "hit") verdict("reparse", "env " w)
        if (r == "next") SK[d] = 1
        return
      }
      if (WR[d] == "command" && (w == "-v" || w == "-V")) { CMD[d] = "command-lookup"; return }
      if ((WR[d] ":" w) in WOPT) SK[d] = 1
      return
    }
    if (WR[d] == "timeout" && !TO[d] && w ~ /^[0-9]/) { TO[d] = 1; return }
  }
  b = base(w)
  if (b in WRAP) { WR[d] = b; TO[d] = 0; return }
  CMD[d] = b
  if (b in VERB) verdict("verb", b)
  if (b == "eval") verdict("reparse", "eval")
}
function arg(d, w,    c, b, r, v) {
  c = CMD[d]
  if (c == "[[") {
    if (w == "]]" && !WQ[d]) CMD[d] = "[[-closed"
    return
  }
  if (c == "bash" || c == "sh" || c == "dash" || c == "zsh") {
    if (AX[d] == "sh-operand") return
    if (w ~ /^-[A-Za-z]/) {
      r = scan_cluster(w, "c", "oO")
      if (r == "hit") verdict("reparse", c " " w)
      if (r == "next") SK[d] = 1
      return
    }
    if (w == "+o" || w == "+O" || w == "--rcfile" || w == "--init-file") { SK[d] = 1; return }
    if (w ~ /^[-+]/) return
    AX[d] = "sh-operand"
    return
  }
  if (c == "tee") {
    if (w ~ /^-./) return
    if (!(w in DEVOK)) verdict("tee", w)
    return
  }
  if (c == "dd") {
    if (substr(w, 1, 3) == "of=") {
      v = substr(w, 4)
      if (!(v in DEVOK)) verdict("verb", "dd " w)
    }
    return
  }
  if (c == "sed") {
    if (w == "--in-place" || substr(w, 1, 11) == "--in-place=") verdict("inplace", "sed " w)
    if (w ~ /^-[A-Za-z]/) {
      r = scan_cluster(w, "iI", "efl")
      if (r == "hit") verdict("inplace", "sed " w)
      if (r == "next") SK[d] = 1
    }
    return
  }
  if (c == "perl") {
    if (w ~ /^-[A-Za-z0-9]/) {
      r = scan_cluster(w, "i", "eEMmIlCdDxF")
      if (r == "hit") verdict("inplace", "perl " w)
    }
    return
  }
  if (c == "yq") {
    if (w == "--inplace" || substr(w, 1, 10) == "--inplace=") verdict("inplace", "yq " w)
    if (w ~ /^-[A-Za-z]/) {
      r = scan_cluster(w, "i", "Iops")
      if (r == "hit") verdict("inplace", "yq " w)
      if (r == "next") SK[d] = 1
    }
    return
  }
  if (c == "find") {
    if (FX[d]) {
      FX[d] = 0
      b = base(w)
      if (b in VERB) verdict("find", "-exec " b)
      CMD[d] = b; FM[d] = 1
      return
    }
    if (w == "-delete" || w == "-fprint" || w == "-fprint0" || w == "-fprintf" || w == "-fls") verdict("find", w)
    if (w == "-exec" || w == "-execdir" || w == "-ok" || w == "-okdir") FX[d] = 1
    return
  }
  if (c == "helm") {
    if (HS[d] == "") {
      if (w ~ /^-/) { if (w in HGA) SK[d] = 1; return }
      HS[d] = w
      if (w == "pull" || w == "fetch" || w == "package") verdict("fetch", "helm " w)
      return
    }
    if (HS[d] == "dependency" || HS[d] == "dep" || HS[d] == "dependencies") {
      if (w ~ /^-/) return
      if (HD2[d] == "") {
        HD2[d] = w
        if (w == "build" || w == "update" || w == "up") verdict("fetch", "helm " HS[d] " " w)
      }
      return
    }
    if (HS[d] == "template") {
      if (w == "--output-dir" || substr(w, 1, 13) == "--output-dir=") verdict("fetch", "helm template --output-dir")
      if (w == "--dependency-update") verdict("fetch", "helm template --dependency-update")
    }
    return
  }
  if (c == "curl") {
    if (AX[d] == "curl-o") {
      AX[d] = ""
      if (!(w in DEVOK) && w != "-") verdict("fetch", "curl -o " w)
      return
    }
    if (w == "--output") { AX[d] = "curl-o"; return }
    if (substr(w, 1, 9) == "--output=") {
      v = substr(w, 10)
      if (!(v in DEVOK) && v != "-") verdict("fetch", "curl " w)
      return
    }
    if (w == "--remote-name" || w == "--remote-name-all") verdict("fetch", "curl " w)
    if (w ~ /^-[A-Za-z]/) {
      r = scan_cluster(w, "oO", "AbcCdDeEFHKmPQrtTuUwxXyYz")
      if (r == "hit") {
        if (CL_CH == "O") verdict("fetch", "curl " w)
        if (CL_VAL == "") { AX[d] = "curl-o"; return }
        if (!(CL_VAL in DEVOK) && CL_VAL != "-") verdict("fetch", "curl " w)
        return
      }
      if (r == "next") SK[d] = 1
    }
    return
  }
  if (c == "wget") {
    if (AX[d] == "wget-O") {
      AX[d] = ""
      if (w == "-" || (w in DEVOK)) { WOK[d] = 1; return }
      verdict("fetch", "wget -O " w)
    }
    if (AX[d] == "wget-o") {
      AX[d] = ""
      if (!(w in DEVOK)) verdict("fetch", "wget log file " w)
      return
    }
    if (w == "--spider") { WOK[d] = 1; return }
    if (w == "--output-document") { AX[d] = "wget-O"; return }
    if (substr(w, 1, 18) == "--output-document=") {
      v = substr(w, 19)
      if (v == "-" || (v in DEVOK)) { WOK[d] = 1; return }
      verdict("fetch", "wget " w)
    }
    if (w == "--output-file" || w == "--append-output") { AX[d] = "wget-o"; return }
    if (w ~ /^-[A-Za-z]/) {
      r = scan_cluster(w, "Ooa", "eiBtTwQPUlDARIXY")
      if (r == "hit") {
        if (CL_CH == "O") {
          if (CL_VAL == "") { AX[d] = "wget-O"; return }
          if (CL_VAL == "-" || (CL_VAL in DEVOK)) { WOK[d] = 1; return }
          verdict("fetch", "wget " w)
        }
        if (CL_VAL == "") { AX[d] = "wget-o"; return }
        if (!(CL_VAL in DEVOK)) verdict("fetch", "wget " w)
        return
      }
      if (r == "next") SK[d] = 1
    }
    return
  }
  # gzip: WOK = stdout flag in effect; AX "gz-end" = options closed, "gz-sval" = next is -S value.
  if (c == "gzip") {
    if (AX[d] == "gz-end") return
    if (AX[d] == "gz-sval") { AX[d] = expands(w) ? "gz-end" : ""; return }
    if (WQ[d] && w ~ /^-/) { AX[d] = "gz-end"; return }
    if (w == "--") { AX[d] = "gz-end"; return }
    if (w == "--stdout" || w == "--to-stdout") { WOK[d] = 1; return }
    if (w == "--suffix") { AX[d] = "gz-sval"; return }
    if (w ~ /^--[^=]*=/) { if (expands(w)) AX[d] = "gz-end"; return }
    if (w in GZL) return
    if (substr(w, 1, 2) == "--") { AX[d] = "gz-end"; return }
    if (w ~ /^-[A-Za-z0-9]+$/) {
      r = scan_cluster(w, "c", "S")
      if (r == "hit") WOK[d] = 1
      if (r == "next") AX[d] = "gz-sval"
      return
    }
    AX[d] = "gz-end"
    return
  }
  # set -a exports any later GZIP (`for GZIP in`, ${GZIP:=…}); set -k passes `gzip f GZIP=-S`.
  if (c == "set" && (w ~ /^-[A-Za-z]*[ak][A-Za-z]*$/ || w == "allexport" || w == "keyword")) GZE = 1
  if (!(c in GZSET)) return
  if (w ~ /^(-v)?GZIP(\+?=|$)/) GZE = 1
  v = index(w, "=") ? substr(w, 1, index(w, "=") - 1) : w
  if (c != "printf" && index(v, "{")) GZE = 1
}
function addc(ch) {
  W[D] = W[D] ch
  WS[D] = 1
}
function lex_line(s,    len, i, c, nx, n3, j, depth, op, fd) {
  len = length(s)
  i = 1
  while (i <= len) {
    c = substr(s, i, 1)
    nx = substr(s, i + 1, 1)
    if (CT[D] == "ar") {
      if (c == "(") AP[D]++
      else if (c == ")") { AP[D]--; if (AP[D] == 0) { D--; i++; continue } }
      i++
      continue
    }
    # Unquoted-delimiter heredoc body: only $( ), $(( )) and backticks are live, as in bash.
    if (Q[D] == "h") {
      if (c == BS) { i += (nx == "$" || nx == BQ || nx == BS) ? 2 : 1; continue }
      if (nx == "(" && c == "$") {
        if (substr(s, i + 2, 1) == "(") { push("ar"); AP[D] = 2; i += 3; continue }
        push("cs"); i += 2
        continue
      }
      if (c == BQ) { push("bq"); i++; continue }
      i++
      continue
    }
    if (Q[D] == "s") {
      j = index(substr(s, i), SQ)
      if (j == 0) { W[D] = W[D] substr(s, i); i = len + 1; continue }
      W[D] = W[D] substr(s, i, j - 1)
      i += j
      Q[D] = "n"
      continue
    }
    if (Q[D] == "a") {
      if (c == BS) { addc(nx); i += 2; continue }
      if (c == SQ) { Q[D] = "n"; i++; continue }
      addc(c); i++
      continue
    }
    if (Q[D] == "d") {
      if (c == BS) {
        if (i == len) { CONT = 1; i++; continue }
        if (nx == "$" || nx == BQ || nx == DQ || nx == BS) { addc(nx); i += 2; continue }
        addc(c); i++
        continue
      }
      if (c == DQ) { Q[D] = "n"; i++; continue }
      if (c == "$" && nx == "(") {
        addc("$(...)")
        if (substr(s, i + 2, 1) == "(") { push("ar"); AP[D] = 2; i += 3; continue }
        push("cs"); i += 2
        continue
      }
      if (c == BQ) {
        if (CT[D] == "bq") { pop(); i++; continue }
        addc("$(...)"); push("bq"); i++
        continue
      }
      addc(c); i++
      continue
    }
    if (c == " " || c == "\t") { flush(); i++; continue }
    if (c == BS) {
      if (i == len) { CONT = 1; i++; continue }
      addc(nx); WQ[D] = 1; i += 2
      continue
    }
    if (c == SQ) { Q[D] = "s"; WS[D] = 1; WQ[D] = 1; i++; continue }
    if (c == DQ) { Q[D] = "d"; WS[D] = 1; WQ[D] = 1; i++; continue }
    if (c == "$") {
      if (nx == SQ) { Q[D] = "a"; WS[D] = 1; WQ[D] = 1; i += 2; continue }
      if (nx == "(") {
        addc("$(...)")
        if (substr(s, i + 2, 1) == "(") { push("ar"); AP[D] = 2; i += 3; continue }
        push("cs"); i += 2
        continue
      }
      if (nx == "{") {
        depth = 0
        for (j = i + 1; j <= len; j++) {
          if (substr(s, j, 1) == "{") depth++
          else if (substr(s, j, 1) == "}") { depth--; if (depth == 0) break }
        }
        addc(substr(s, i, j - i + 1)); i = j + 1
        continue
      }
      addc(c); i++
      continue
    }
    if (c == BQ) {
      if (CT[D] == "bq") { pop(); i++; continue }
      addc("$(...)"); push("bq"); i++
      continue
    }
    if (c == "#" && W[D] == "" && !WS[D]) { i = len + 1; continue }
    if ((c == ">" || c == "<") && CMD[D] == "[[" && nx != c && nx != "(") { addc(c); i++; continue }
    if (c == ">" || c == "<") {
      fd = ""
      if (W[D] ~ /^[0-9]+$/ && !WQ[D]) { fd = W[D]; W[D] = ""; WS[D] = 0 } else flush()
      n3 = substr(s, i + 2, 1)
      if (c == ">") {
        if (nx == ">") { op = ">>"; i += 2 }
        else if (nx == "|") { op = ">"; i += 2 }
        else if (nx == "&") { op = ">&"; i += 2 }
        else if (nx == "(" && fd == "") { RP[D] = ""; RFD[D] = ""; push("ps"); i += 2; continue }
        else { op = ">"; i++ }
      } else {
        if (nx == "<" && n3 == "<") { op = "<<<"; i += 3 }
        else if (nx == "<" && n3 == "-") { op = "<<-"; i += 3 }
        else if (nx == "<") { op = "<<"; i += 2 }
        else if (nx == ">") { op = "<>"; i += 2 }
        else if (nx == "&") { op = "<&"; i += 2 }
        else if (nx == "(" && fd == "") { RP[D] = ""; RFD[D] = ""; push("ps"); i += 2; continue }
        else { op = "<"; i++ }
      }
      if (RP[D] != "") verdict("parse", "redirect " RP[D] " has no target")
      RP[D] = op; RFD[D] = fd
      continue
    }
    if (c == "&") {
      if (nx == ">") {
        flush()
        if (substr(s, i + 2, 1) == ">") { RP[D] = "&>>"; i += 3 } else { RP[D] = "&>"; i += 2 }
        continue
      }
      sep()
      i += (nx == "&") ? 2 : 1
      continue
    }
    if (c == "|") { sep(); i += (nx == "|" || nx == "&") ? 2 : 1; continue }
    if (c == ";") { sep(); i += (nx == ";" || nx == "&") ? 2 : 1; continue }
    if (c == "(") {
      if (nx == "(" && W[D] == "" && !WS[D]) { push("ar"); AP[D] = 2; i += 2; continue }
      sep()
      push("sub"); i++
      continue
    }
    if (c == ")") {
      if (CT[D] == "sub" || CT[D] == "cs" || CT[D] == "ps") { pop(); i++; continue }
      sep(); i++
      continue
    }
    addc(c); i++
  }
}
BEGIN {
  SQ = sprintf("%c", 39); DQ = "\""; BS = "\\"; BQ = "`"
  split("cp mv rm rmdir mkdir touch ln truncate install chmod chown mktemp gunzip bunzip2 bzip2 gzexe znew zforce bzip2recover", t, " ")
  for (k in t) VERB[t[k]] = 1
  split("--decompress --uncompress --force --keep --quiet --silent --verbose --name --no-name --recursive --test --list --fast --best --rsyncable --synchronous --ascii --help --version --license", t, " ")
  for (k in t) GZL[t[k]] = 1
  split("gzip zcat gzcat zgrep zegrep zfgrep zdiff zcmp zmore zless", t, " ")
  for (k in t) GZF[t[k]] = 1
  split("export declare typeset local readonly read printf", t, " ")
  for (k in t) GZSET[t[k]] = 1
  split("env sudo doas command builtin exec nice nohup time timeout xargs stdbuf setsid ionice", t, " ")
  for (k in t) WRAP[t[k]] = 1
  split("if then do else elif while until ! { } fi done esac", t, " ")
  for (k in t) KW[t[k]] = 1
  split("sudo:-u sudo:-g sudo:-C sudo:-h sudo:-p sudo:-D sudo:-r sudo:-t sudo:-U doas:-u doas:-C env:-u env:-C nice:-n timeout:-s timeout:-k ionice:-c ionice:-n ionice:-p stdbuf:-i stdbuf:-o stdbuf:-e xargs:-I xargs:-n xargs:-L xargs:-P xargs:-d xargs:-E xargs:-s xargs:-a exec:-a", t, " ")
  for (k in t) WOPT[t[k]] = 1
  split("-n --namespace --kube-context --kubeconfig --repository-config --repository-cache --registry-config --kube-apiserver --kube-token --kube-as-user --kube-as-group --kube-ca-file", t, " ")
  for (k in t) HGA[t[k]] = 1
  DEVOK["/dev/null"] = 1; DEVOK["/dev/stdout"] = 1; DEVOK["/dev/stderr"] = 1
  split("upgrade/out/result.json upgrade/out/report.md", t, " ")
  for (k in t) { POD[t[k]] = 1; POD["./" t[k]] = 1; POD["/workspace/" t[k]] = 1 }
  D = 0; CT[0] = "top"; Q[0] = "n"; W[0] = ""; WS[0] = 0; WQ[0] = 0
  reset_seg(0)
  NH = 0; CONT = 0; NL = 0; HB = 0; GZE = 0; GZS = 0
}
function trail_bs(s,    n, m) {
  m = length(s); n = 0
  while (n < m && substr(s, m - n, 1) == BS) n++
  return n
}
# One logical body line of an unquoted heredoc. Plain text lines skip the per-character scan.
function lex_hline(s, d0) {
  if (D == d0 && index(s, "$") == 0 && index(s, BQ) == 0 && index(s, BS) == 0) return
  HB = 1
  CONT = 0
  lex_line(s)
  if (D > d0) {
    if (Q[D] != "n") W[D] = W[D] " "
    else if (CT[D] != "ar") sep()
  }
  HB = 0
}
{ L[++NL] = $0 }
END {
  li = 1
  while (li <= NL) {
    CONT = 0
    lex_line(L[li])
    if (CONT) { li++; continue }
    # bash reads heredoc bodies only once every quote opened on the operator line has closed.
    if (Q[D] != "n") { W[D] = W[D] " "; li++; continue }
    if (CT[D] != "ar") sep()
    nh = NH
    for (h = 1; h <= nh; h++) {
      found = 0
      if (HU[h]) { push("hd"); Q[D] = "h"; d0 = D }
      while (li < NL) {
        li++
        body = L[li]
        if (HT[h]) sub(/^\t+/, "", body)
        # bash joins backslash-newline in an unquoted body BEFORE comparing it to the delimiter.
        while (HU[h] && trail_bs(body) % 2 == 1 && li < NL) {
          li++
          nxt = L[li]
          if (HT[h]) sub(/^\t+/, "", nxt)
          body = substr(body, 1, length(body) - 1) nxt
        }
        if (body == HQ[h]) { found = 1; break }
        if (HU[h]) lex_hline(body, d0)
      }
      if (!found) verdict("parse", "heredoc " HQ[h] " never closes")
      if (HU[h]) {
        HB = 1
        if (D != d0 || Q[D] != "h") verdict("parse", "a substitution in the heredoc " HQ[h] " body never closes")
        if (NH != nh) verdict("parse", "a heredoc inside the heredoc " HQ[h] " body")
        HB = 0
        D--
      }
    }
    NH = 0
    li++
  }
  if (NH > 0) verdict("parse", "heredoc " HQ[1] " never closes")
  if (D > 0 || Q[0] != "n") verdict("parse", "unterminated quote or substitution")
  sep()
  # Whole command, any order: a loop can set GZIP after the gzip it then runs again.
  if (GZE && GZS) verdict("gzip-env", "GZIP")
}
'

VERDICT=$(printf '%s\n' "$COMMAND" | awk -v scope="$SCOPE" "$LEXER" 2>/dev/null)
[ -n "$VERDICT" ] || exit 0

TAB=$(printf '\t')
V_KIND=${VERDICT%%"$TAB"*}
V_DETAIL=${VERDICT#*"$TAB"}
IN_BODY=""
case "$V_KIND" in
  hb-*) IN_BODY=1; V_KIND=${V_KIND#hb-} ;;
esac

case "$V_KIND" in
  redirect) WHAT="writing to \`$V_DETAIL\` is refused" ;;
  tee) WHAT="\`tee $V_DETAIL\` writes a file and is refused" ;;
  verb)
    WHAT="\`$V_DETAIL\` changes the filesystem and is refused"
    case "$V_DETAIL" in
      gunzip|bunzip2|bzip2) WHAT="$WHAT; decompress to stdout instead: gzip -dc, or bzcat for bzip2" ;;
    esac
    ;;
  gzip) WHAT="\`gzip\` is refused unless a literal -c / --stdout comes before its first operand (without one it replaces the file it is given); decompress to stdout with gzip -dc (bzcat for bzip2)" ;;
  gzip-env) WHAT="this command sets GZIP, whose options gzip reads before its own (GZIP=-S turns -c into a suffix), so its gzip is refused; leave GZIP unset and decompress with gzip -dc" ;;
  inplace) WHAT="\`$V_DETAIL\` edits a file in place and is refused" ;;
  find) WHAT="\`find … $V_DETAIL\` writes or deletes files and is refused" ;;
  fetch) WHAT="\`$V_DETAIL\` saves files and is refused" ;;
  parse) WHAT="this command cannot be parsed ($V_DETAIL), so it cannot be shown to write nothing and is refused" ;;
  reparse) WHAT="\`$V_DETAIL\` runs a command string this guard cannot read, so it is refused; run the command directly instead of through env -S, eval or a shell's -c" ;;
  *) WHAT="this command writes a file and is refused" ;;
esac
if [ -n "$IN_BODY" ]; then
  WHAT="$WHAT (quote the delimiter, <<'EOF', to write the text literally: it sits in an unquoted heredoc body, where bash runs \$( ) and backticks)"
fi

REASON="read-only agent (Safety Invariant #3, guard-read-only-agents.sh): $WHAT. Compare renders in memory: diff <(helm template …) <(helm template …), or pipe to grep/awk. If a check cannot run, report it as not run."
if [ "$SCOPE" = "pod" ]; then
  REASON="$REASON In this executor pod the only writable files are upgrade/out/result.json and upgrade/out/report.md (the directory already exists)."
fi
deny "$REASON"
