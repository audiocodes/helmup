#!/usr/bin/env bash
# guard-cluster.sh — PreToolUse(Bash) guard: kubectl and helm may READ a cluster, never change it.
#
# Run by hooks/guard-hook.sh, the hook the /helmup:upgrade skill's frontmatter registers, with
# this script's stdout sent to stderr. Claude Code keeps a skill's hooks for
# the rest of the session once the skill is invoked, so this guard covers that whole session —
# and nothing outside it.
#
# Policy: default-deny with a read-only allowlist.
#   kubectl  get describe explain api-resources api-versions version cluster-info top
#            auth can-i|whoami   config current-context|get-contexts|get-clusters|view (no --raw)
#            Never: Secrets (any spelling), --raw, impersonation (--as*), --token, -f/-k, --watch
#   helm     list history get metadata, and every offline subcommand
#            Never: install upgrade delete uninstall rollback test plugin push registry,
#                   status, get values|notes|manifest|all|hooks (they print chart-rendered
#                   content and user-supplied values, which can carry Secret data; helmsman
#                   Safety Invariant #2)
#            Also never: helm repo add --force-update | --password (see check_helm)
#   Any kubectl/helm reached indirectly (bash -c, xargs, eval, $(...), backticks) is denied:
#   the guard cannot see what such a command will run, so it refuses rather than guesses.
#   So is a variable or substitution as a program, or as an argument to one that may run it.
#   A brace list or range ({a,b}, {1..3}) counts as a variable. A shell or interpreter that runs
#   what a pipe feeds it (`... | bash`, `| python3`, `| xargs sh -c`) is denied whatever the text,
#   and so is one reading a process substitution (`bash <(...)`, `| tee >(bash)`).
#   Known limit: a script file that calls kubectl internally is not inspected.
#   Known limit: code in another language given inline (awk system(), perl -e) is not read.
#
# Output: a deny is its reason on stderr, exit 2 (Claude Code blocks the call and shows the reason).
#         Anything not denied exits 0 silently — normal permission handling applies. Nothing is
#         ever written to stdout, so the hook cannot approve a call or change its input.
#         A crash exits with another code, which Claude Code treats as a non-blocking error.
# Portability: macOS /bin/bash 3.2 + BSD userland. No declare -A, mapfile, grep -P, or \s.

set -u

INPUT=$(cat)

deny() {
  echo "helmup read-only guard: $1" >&2
  exit 2
}

# --- extract tool_input.command ------------------------------------------------------------
CMD=""
EXTRACTED=false
if command -v jq >/dev/null 2>/dev/null; then
  if CMD=$(jq -r '.tool_input.command // empty' <<< "$INPUT" 2>/dev/null); then
    EXTRACTED=true
  fi
fi
if [ "$EXTRACTED" = false ] && command -v python3 >/dev/null 2>/dev/null; then
  if CMD=$(python3 -c 'import json,sys
d=json.load(sys.stdin)
print((d.get("tool_input") or {}).get("command") or "")' <<< "$INPUT" 2>/dev/null); then
    EXTRACTED=true
  fi
fi
if [ "$EXTRACTED" = false ]; then
  # Cannot parse: fail CLOSED only when the raw payload could be a cluster command.
  case "$INPUT" in
    *kubectl*|*helm*) deny "cannot parse the command (install jq or python3), so kubectl/helm are refused." ;;
  esac
  exit 0
fi

[ -z "$CMD" ] && exit 0

# Join backslash-newline continuations (an odd run of trailing backslashes), as bash does.
NAIVE=$(awk '{ if (match($0, /\\+$/) && RLENGTH % 2) { ORS = ""; print substr($0, 1, length($0) - 1); ORS = "\n" } else print }' <<< "$CMD")
# Bash never continues a comment or a single-quoted line; this join knows quotes and comments.
AWARE=$(awk -v sq="'" '
  { s = s (NR > 1 ? "\n" : "") $0 }
  END {
    n = length(s); q = ""; com = 0; prev = "\n"; esc = 0; out = ""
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
  }' <<< "$CMD")
# Any join can hide a line bash runs on its own, so the lines unjoined are checked as well.
RAW=$CMD
CMD=$NAIVE
[ "$AWARE" != "$NAIVE" ] && CMD="$CMD
$AWARE"
[ "$RAW" != "$NAIVE" ] && CMD="$CMD
$RAW"
# The skill's PATH fallback names its own helpers through the plugin root; read that as literal.
literal_root() { sed -e 's#\${CLAUDE_PLUGIN_ROOT}/bin/helmup-#/plugin-root/bin/helmup-#g' -e 's#\$CLAUDE_PLUGIN_ROOT/bin/helmup-#/plugin-root/bin/helmup-#g' <<< "$1"; }
# Bash expands an unquoted brace list or range into words no rule below sees: `{kubectl,-n=x}
# delete pod p` runs kubectl, and `{kube,-n=x}ctl` never spells it. Each such word becomes the
# marker $HELMUP_BRACE, so it is checked like a variable: refused as a program, after a prefix,
# and as an argument to anything but the printers and lookups that never run one. Quoted braces,
# `{ cmd; }` groups, ${...} and words bash leaves alone ({x}, jsonpath={..image}) are kept. The
# same scan puts the marker @HELMUP_PIPE@ after each unquoted pipe that is not ||, so the segment
# walk knows which stage reads another program's output, and turns every {} (find's and xargs'
# placeholder, never a group) into @HELMUP_EMPTY_BRACES@, so `xargs -I {} sh -c {}` stays one
# segment.
# Quoting decides what is marked, so each form of the command (joined both ways, and raw) is
# scanned twice and every result is checked. Once with each line on its own, so a heredoc body's
# stray quote cannot hide a later line; once with quotes carried across lines as bash carries
# them, heredoc bodies skipped, so `printf 'k%subectl ...<newline>' | bash` cannot hide its pipe.
# A form whose quoting one pass misreads is read right by the other.
# A wrong edit here fails open with no other test going red:
# only the brace and pipe cases in guard-cluster-cases.txt and guard-cluster-test.sh notice.
scan_words() { # $1 = 0: each line on its own; 1: quotes carried, heredoc bodies skipped
  awk -v sq="'" -v carry="$1" '
  function is_range(t) {
    return t ~ /^-?[0-9]+[.][.]-?[0-9]+([.][.]-?[0-9]+)?$/ || t ~ /^[A-Za-z][.][.][A-Za-z]([.][.]-?[0-9]+)?$/
  }
  function brace_end(s, i,   n, j, c, q, depth, commas) {
    n = length(s); q = ""; depth = 1; commas = 0
    for (j = i + 1; j <= n; j++) {
      c = substr(s, j, 1)
      if (q == sq) { if (c == sq) q = ""; continue }
      if (c == "\\") { j++; continue }
      if (q == "$") { if (c == sq) q = ""; continue }
      if (q == "\"") { if (c == "\"") q = ""; continue }
      if (c == sq) { q = (substr(s, j - 1, 1) == "$") ? "$" : sq; continue }
      if (c == "\"") { q = c; continue }
      if (index(" \t;|&<>()", c)) return 0
      if (c == "{" && substr(s, j - 1, 1) != "$") depth++
      else if (c == "}" && --depth == 0) return (commas || is_range(substr(s, i + 1, j - i - 1))) ? j : 0
      else if (c == "," && depth == 1) commas++
    }
    return 0
  }
  {
    s = $0
    if (carry && nhd) {
      t = s; if (hdt[1]) sub(/^\t+/, "", t)
      if (t == hd[1]) { for (k = 1; k < nhd; k++) { hd[k] = hd[k + 1]; hdt[k] = hdt[k + 1] }; nhd-- }
      print s; next
    }
    if (!carry) { q = ""; sp = 0 }
    n = length(s); prev = " "; out = ""; cpos = -1
    # A pipe at the end of a line feeds the next line that holds a command, as bash reads it.
    if (pend && s ~ /[^ \t]/) { out = "@HELMUP_PIPE@ "; pend = 0 }
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1)
      if (c == "{" && substr(s, i + 1, 1) == "}") { out = out "@HELMUP_EMPTY_BRACES@"; i++; prev = "}"; continue }
      if (q == sq) { if (c == sq) q = ""; out = out c; prev = c; continue }
      if (c == "\\") { out = out substr(s, i, 2); i++; prev = "\\"; continue }
      if (q == "$") { if (c == sq) q = ""; out = out c; prev = c; continue }
      if (c == "$" && substr(s, i + 1, 1) == "(") { st[++sp] = q; bt[sp] = 0; pd[sp] = 0; q = ""; out = out "$("; i++; prev = "("; continue }
      if (c == "`") {
        if (sp && bt[sp]) { q = st[sp]; sp-- } else { st[++sp] = q; bt[sp] = 1; pd[sp] = 0; q = "" }
        out = out c; prev = c; continue
      }
      if (q == "\"") { if (c == "\"") q = ""; out = out c; prev = c; continue }
      if ((c == "<" || c == ">") && substr(s, i + 1, 1) == "(") {
        st[++sp] = q; bt[sp] = 0; pd[sp] = 0; q = ""; i++; prev = "("
        out = out (c == "<" ? "@HELMUP_PROCIN@(" : ">(@HELMUP_PIPE@ "); continue
      }
      if (sp && !bt[sp] && c == "(") pd[sp]++
      else if (sp && !bt[sp] && c == ")") { if (pd[sp]) pd[sp]--; else { q = st[sp]; sp--; out = out c; prev = c; continue } }
      if (c == "#" && index(" \t;|&()<>", prev)) { cpos = length(out); out = out substr(s, i); break }
      if (c == sq) { q = (prev == "$") ? "$" : sq; out = out c; prev = c; continue }
      if (c == "\"") { q = c; out = out c; prev = c; continue }
      if (carry && c == "<" && substr(s, i + 1, 1) == "<" && substr(s, i + 2, 1) != "<") {
        j = i + 2; tabs = 0
        if (substr(s, j, 1) == "-") { tabs = 1; j++ }
        while (substr(s, j, 1) == " " || substr(s, j, 1) == "\t") j++
        d = ""
        while (j <= n && !index(" \t;|&<>()", substr(s, j, 1))) { d = d substr(s, j, 1); j++ }
        gsub("[\"\\\\" sq "]", "", d)
        if (d != "") { hd[++nhd] = d; hdt[nhd] = tabs }
        out = out substr(s, i, j - i); i = j - 1; prev = " "; continue
      }
      if (c == "|") {
        d = substr(s, i + 1, 1)
        if (d == "|") { out = out "||"; i++; prev = "|"; continue }
        if (d == "&") { out = out "|&"; i++ } else out = out "|"
        out = out "@HELMUP_PIPE@ "; prev = " "; continue
      }
      if (c == "{" && prev != "$" && (e = brace_end(s, i)) > 0) { out = out "$HELMUP_BRACE"; i = e; prev = "}"; continue }
      out = out c; prev = c
    }
    t = (cpos >= 0) ? substr(out, 1, cpos) : out; sub(/[ \t]+$/, "", t)
    if (t ~ /@HELMUP_PIPE@$/) pend = 1
    print out
  }' <<< "$2"
}
CMD=$(for v in "$NAIVE" "$AWARE" "$RAW"; do
        v=$(literal_root "$v"); scan_words 0 "$v"; scan_words 1 "$v"
      done | awk '!seen[$0]++')

# Fast path: nothing kubectl/helm-shaped, even with quotes and escapes removed, and nothing dynamic.
FLAT=$(tr -d '"'"'"'\\' <<< "$CMD")
case "$FLAT" in
  *kubectl*|*helm*|*'$'*|*'`'*|*@HELMUP_PIPE@*|*@HELMUP_PROCIN@*) ;;
  *) exit 0 ;;
esac

set -f   # word splitting below must never glob-expand

# Is a token kubectl or helm, ignoring quotes and a leading path?
tool_of() {
  local t="$1"
  t=$(tr -d '"'"'"'\\' <<< "$t")
  t="${t##*/}"
  case "$t" in
    kubectl|kubectl.exe) echo kubectl ;;
    helm|helm.exe) echo helm ;;
    *) echo "" ;;
  esac
}

# A program word with quotes, backslashes and any leading path removed.
norm() { local t; t=$(tr -d '"'"'"'\\' <<< "$1"); cat <<< "${t##*/}"; }

# This plugin's own bin/, from the CLAUDE_PLUGIN_ROOT that Claude Code gives every plugin hook.
# Only an absolute root counts: an empty one would make "$CLAUDE_PLUGIN_ROOT/bin" the system's
# /bin, and a relative one depends on the cwd. Without it no helper is trusted, so a variable
# argument to bin/helmup-* is denied like any other.
PLUGIN_BIN_L=""; PLUGIN_BIN_P=""
case "${CLAUDE_PLUGIN_ROOT:-}" in
  /*) PLUGIN_BIN_L=$(CDPATH='' cd "${CLAUDE_PLUGIN_ROOT}/bin" 2>/dev/null && pwd) || PLUGIN_BIN_L=""
      PLUGIN_BIN_P=$(CDPATH='' cd "${CLAUDE_PLUGIN_ROOT}/bin" 2>/dev/null && pwd -P) || PLUGIN_BIN_P="" ;;
esac

# Is this program word this plugin's own bin/helmup-<name>, by its full path and with no ".."?
# Only such a helper may take a variable argument: a helmup-* script anywhere else, or a bare
# name PATH resolves, could be anyone's, and would run whatever the variable holds.
own_helper() {
  local t name dir
  t=$(tr -d '"'"'"'\\' <<< "$1")
  case "$t" in */../*|*/./*|*//*) return 1 ;; esac
  name=${t##*/}; dir=${t%/*}
  [ "$dir" != "$t" ] && [ -n "$PLUGIN_BIN_P" ] || return 1
  case "$name" in helmup-*) ;; *) return 1 ;; esac
  case "$name" in *[!a-z0-9-]*) return 1 ;; esac
  [ "$dir" = "$PLUGIN_BIN_L" ] || [ "$dir" = "$PLUGIN_BIN_P" ] || return 1
  # The helpers by name, not a file test on a built path: guard-cluster-test.sh keeps this list
  # equal to bin/, and a helper missing from it only loses its variable arguments (fails closed).
  case "$name" in
    helmup-crd-delivery|helmup-discover|helmup-doctor|helmup-extract|helmup-gap|helmup-image-diff|\
    helmup-lock-refresh|helmup-markers|helmup-pod-health|helmup-pull-oci|helmup-release-values|\
    helmup-render-apis|helmup-stage|helmup-staged-diff|helmup-validate|helmup-values-diff|\
    helmup-version-check) return 0 ;;
  esac
  return 1
}

# Is this program name a shell, another interpreter that can read its program from stdin, a
# remote shell, or none? Version suffixes count: python3.12, perl5.36 and node18 run code like
# their bare names. ssh, rsh and mosh hand what they read to a shell on another host.
interp_kind() {
  case "$1" in
    bash|bash[0-9]*|sh|zsh|zsh[0-9]*|dash|ksh|ksh[0-9]*|mksh|ash|yash|posh|fish|rbash|lksh|source|.) echo shell ;;
    python|python[0-9]*|pypy|pypy[0-9]*|perl|perl[0-9]*|ruby|ruby[0-9]*|irb|node|node[0-9]*|nodejs|deno|bun|\
    php|php[0-9]*|lua|lua[0-9]*|luajit|tclsh|tclsh[0-9]*|wish|osascript|R|Rscript) echo interp ;;
    ssh|rsh|mosh) echo remote ;;
  esac
}

# Filters that never run what they read or are given, so a piped stage headed by one may name an
# interpreter as data (grep bash, sort -k2 python3.txt). Any other program may be a wrapper that
# starts the interpreter it names (busybox env bash, stdbuf -o0 sh, a launcher no list names),
# and its options are not parsed, so for it any interpreter word in the stage counts.
is_filter() {
  case "$1" in
    grep|egrep|fgrep|rg|ag|sort|uniq|head|tail|wc|cut|tr|tee|cat|less|more|column|jq|yq|base64|\
    od|xxd|hexdump|strings|nl|fold|fmt|paste|comm|diff|cmp|md5|md5sum|shasum|sha256sum|printf|echo) return 0 ;;
  esac
  return 1
}

# Does this pipeline stage run the text it reads as code? A shell or interpreter does when it has
# no script argument, or reads -, -s or /dev/stdin. A shell given -c does too: `bash -c 'source
# /dev/stdin'` runs the pipe, and its script is not read for that. `printf 'k%subectl delete pod
# p' | bash` spells no name the guard knows, so no text rule can catch what it runs.
stdin_runner() {
  local p t skip=false shell=false
  p=$(norm "$1"); shift
  case "$(interp_kind "$p")" in
    shell) shell=true ;;
    interp) ;;
    remote) return 0 ;;
    *) return 1 ;;
  esac
  for t in "$@"; do
    t=$(tr -d '"'"'"'\\' <<< "$t")
    if [ "$skip" = true ]; then skip=false; continue; fi
    case "$t" in
      -|-s|/dev/stdin|/dev/fd/*|/proc/*/fd/*|@HELMUP_PROCIN@*) return 0 ;;
      --rcfile|--init-file) skip=true ;;
      --*) ;;
      -*c*|-*s*) [ "$shell" = true ] && return 0 ;;
      -*o|-*O|+*o|+*O) [ "$shell" = true ] && skip=true ;;
      -W|-X|-r) skip=true ;;
      '<'|'>'|'>>'|'<<'|'<<<'|[0-9]'>'|[0-9]'>>'|[0-9]'<'|'&>'|'&>>') skip=true ;;
      -*|+*|'<'*|'>'*|[0-9]'>'*|[0-9]'<'*|'&>'*) ;;
      *) return 1 ;;
    esac
  done
  return 0
}

# Is any word from here on an interpreter's name, alone or glued to an option (env -Sbash,
# --split-string=bash)?
names_interp() {
  local t u
  for t in "$@"; do
    t=$(norm "$t")
    for u in "$t" "${t#-?}" "${t#*=}"; do [ -n "$(interp_kind "$u")" ] && return 0; done
  done
  return 1
}

# Does xargs, given these arguments, start an interpreter or a launcher? Its options are parsed
# so `xargs grep -l python` passes; an option it does not know makes any interpreter word count.
xargs_runs() {
  local t
  while [ $# -gt 0 ]; do
    t=$(norm "$1")
    case "$t" in
      --*=*|-0|-r|-t|-p|-x|-o|--null|--no-run-if-empty|--verbose|--interactive|--exit|--open-tty|--show-limits) shift ;;
      --arg-file|--delimiter|--max-args|--max-procs|--max-chars|--max-lines|--process-slot-var|--eof) shift; [ $# -gt 0 ] && shift ;;
      -a|-d|-E|-I|-L|-n|-P|-s|-J|-R|-S) shift; [ $# -gt 0 ] && shift ;;
      -a?*|-d?*|-E?*|-I?*|-L?*|-n?*|-P?*|-s?*|-J?*|-R?*|-S?*|-i|-i?*|-l|-l?*|-e|-e?*) shift ;;
      -[0rtpxo][0rtpxo]*) case "$t" in *[!0rtpxo-]*) names_interp "$@"; return $? ;; esac; shift ;;
      -*) names_interp "$@"; return $? ;;
      *) break ;;
    esac
  done
  [ $# -gt 0 ] || return 1
  t=$(norm "$1")
  [ -n "$(interp_kind "$t")" ] && return 0
  [ "$t" = xargs ] && return 0
  is_filter "$t" && return 1
  names_interp "$@"
}

# Does this piped stage run what the pipe feeds it? An interpreter at its head is read by
# stdin_runner and xargs by xargs_runs. Any other head but a filter, and anything after a prefix
# the guard stripped (env -i, nice -n 5, timeout -s KILL 5), may be a wrapper with options the guard
# cannot parse, so there any interpreter word in the stage counts.
piped_runs_stdin() { # $1 = true when a prefix was stripped; the rest = the stage's words
  local pre="$1" p; shift
  [ $# -gt 0 ] || return 1
  p=$(norm "$1")
  if [ "$pre" = false ] && [ -n "$(interp_kind "$p")" ]; then stdin_runner "$@"; return $?; fi
  if [ "$pre" = false ] && [ "$p" = xargs ]; then shift; xargs_runs "$@"; return $?; fi
  is_filter "$p" && return 1
  names_interp "$@" && return 0
  while [ $# -gt 0 ]; do [ "$(norm "$1")" = xargs ] && { shift; xargs_runs "$@"; return $?; }; shift; done
  return 1
}

# Does the command contain a kubectl/helm WORD anywhere (not helmup-*, not helm-charts/)?
mentions_tool=false
for tok in $(tr ';|&(){}<>`$=' '            ' <<< "$CMD"); do
  if [ -n "$(tool_of "$tok")" ]; then mentions_tool=true; break; fi
done
if [ "$mentions_tool" = false ]; then
  # No tool word, but a variable or substitution may still name one: the segment walk decides.
  case "$CMD" in *'$'*|*'`'*|*@HELMUP_PIPE@*|*@HELMUP_PROCIN@*) ;; *) exit 0 ;; esac
else
  # Indirection the guard cannot see through.
  case "$CMD" in
    *'$('*|*'`'*) deny "command substitution around kubectl/helm is refused; run the command directly." ;;
  esac
fi

lower() { tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz' <<< "$1"; }

# Is a resource argument a Secret? Checks every comma/slash part: secret, secrets, secret.v1 ...
is_secret_ref() {
  local parts p
  parts=$(lower "$1" | tr -d '"'"'"'' | tr ',/' '  ')
  for p in $parts; do
    case "$p" in
      secret|secrets|secret.*|secrets.*) return 0 ;;
    esac
  done
  return 1
}

# kubectl flags whose value is the NEXT token (when not written as --flag=value).
kubectl_flag_takes_value() {
  case "$1" in
    -n|--namespace|--context|--cluster|--kubeconfig|--user|--request-timeout|-s|--server|\
    -l|--selector|-o|--output|-c|--container|--field-selector|--sort-by|-L|--label-columns|\
    --template|--chunk-size|--show-kind|--tls-server-name|--certificate-authority|\
    --client-certificate|--client-key|--cache-dir|--profile|--profile-output|-v|--v|\
    --log-flush-frequency|--api-group|--subresource|--containers)
      return 0 ;;
  esac
  return 1
}

check_kubectl() { # $@ = tokens after "kubectl"
  local tok t verb="" sub="" skip=false args=""
  for tok in "$@"; do
    t=$(tr -d '"'"'"'' <<< "$tok")
    case "$t" in
      --raw|--raw=*) deny "kubectl --raw is refused (it reaches arbitrary API paths)." ;;
      --as|--as=*|--as-group|--as-group=*|--as-uid|--as-uid=*) deny "kubectl impersonation (--as*) is refused." ;;
      --token|--token=*|--username|--username=*|--password|--password=*) deny "passing kubectl credentials on the command line is refused." ;;
      -f|--filename|--filename=*|-f=*|-k|--kustomize|--kustomize=*) deny "kubectl -f/-k (file or kustomize input) is refused; name resources directly." ;;
      -w|--watch|--watch=*|--watch-only|--watch-only=*) deny "kubectl --watch never returns; take a single snapshot instead." ;;
    esac
    if [ "$skip" = true ]; then skip=false; continue; fi
    case "$t" in
      -*=*) continue ;;
      -*) if kubectl_flag_takes_value "$t"; then skip=true; fi; continue ;;
    esac
    if [ -z "$verb" ]; then verb="$t"; continue; fi
    if [ -z "$sub" ]; then sub="$t"; fi
    args="$args $t"
  done

  case "$verb" in
    "") return 0 ;;                                   # bare "kubectl" / "kubectl --help"
    get|describe|top)
      for t in $args; do
        if is_secret_ref "$t"; then deny "reading Kubernetes Secrets is refused."; fi
      done
      return 0 ;;
    explain|api-resources|api-versions|version|options|help) return 0 ;;
    cluster-info)
      [ "$sub" = "dump" ] && deny "kubectl cluster-info dump is refused (it dumps far more than needed)."
      return 0 ;;
    auth)
      case "$sub" in can-i|whoami) return 0 ;; esac
      deny "only 'kubectl auth can-i' and 'kubectl auth whoami' are permitted." ;;
    config)
      case "$sub" in
        current-context|get-contexts|get-clusters|get-users) return 0 ;;
        view) return 0 ;;                             # --raw already refused above
      esac
      deny "'kubectl config $sub' changes or exposes kubeconfig; only current-context, get-contexts, get-clusters and view (without --raw) are permitted." ;;
  esac
  deny "'kubectl $verb' is not a read-only command. helmup never changes a cluster; deploy through your GitOps flow."
}

helm_flag_takes_value() {
  case "$1" in
    -n|--namespace|--kube-context|--kubeconfig|--kube-apiserver|--kube-as-user|--kube-as-group|\
    --kube-ca-file|--kube-token|--kube-tls-server-name|--repository-config|--repository-cache|\
    --registry-config|--burst-limit|--qps|--content-cache|-o|--output|--max|--offset|\
    --version|--repo|--username|--password|--ca-file|--cert-file|--key-file|-d|--destination|\
    --untardir|--revision|-f|--values|--set|--set-string|--set-file|--set-json|--set-literal|\
    --kube-version|--api-versions|-a|-s|--show-only|--output-dir|--post-renderer|--post-renderer-args|\
    --release-name|--name-template|--description|--timeout|--keyring|--plain-http|--filter|-l|--selector|\
    --time-format|--sort-by)
      return 0 ;;
  esac
  return 1
}

check_helm() { # $@ = tokens after "helm"
  local tok t verb="" sub="" skip=false
  for tok in "$@"; do
    t=$(tr -d '"'"'"'' <<< "$tok")
    case "$t" in
      --kube-as-user|--kube-as-user=*|--kube-as-group|--kube-as-group=*) deny "helm impersonation (--kube-as-*) is refused." ;;
      --kube-token|--kube-token=*) deny "passing a cluster token to helm is refused." ;;
    esac
    if [ "$skip" = true ]; then skip=false; continue; fi
    case "$t" in
      -*=*) continue ;;
      -*) if helm_flag_takes_value "$t"; then skip=true; fi; continue ;;
    esac
    if [ -z "$verb" ]; then verb="$t"; continue; fi
    if [ -z "$sub" ]; then sub="$t"; break; fi
  done

  # /helmup:upgrade pre-approves `helm repo add`, and a permission rule cannot hold back a flag, so
  # this guard does. --force-update repoints an alias that already exists, silently changing where
  # every later chart pull comes from; --password puts a credential on the command line, and so in
  # the transcript (--password-stdin does not). The tokens are scanned afresh because the verb
  # loop above stops at the subcommand. If a wrong edit here lets either through, no test of the
  # read-only allowlist fails: only the repo-add cases in guard-cluster-cases.txt notice.
  if [ "$verb" = repo ] && [ "$sub" = add ]; then
    for tok in "$@"; do
      t=$(tr -d '"'"'"'' <<< "$tok")
      case "$t" in
        --force-update|--force-update=*) deny "'helm repo add --force-update' is refused (it repoints an existing alias); pick a new alias instead." ;;
        --password|--password=*) deny "'helm repo add --password' is refused (the password would land in the transcript); add the repository without credentials, or ask the user to add it." ;;
      esac
    done
  fi

  case "$verb" in
    "") return 0 ;;
    list|ls|history|hist) return 0 ;;
    status)
      deny "'helm status' is refused (it prints the chart's rendered notes, which can carry Secret data); use 'helm list -o json' or 'helm get metadata -o json'." ;;
    show|inspect|search|repo|pull|fetch|template|lint|dependency|dep|dependencies|package|verify|version|env|completion|help|create)
      return 0 ;;
    get)
      case "$sub" in
        metadata) return 0 ;;
      esac
      deny "'helm get ${sub:-<none>}' is refused (values, notes, manifest, all and hooks can print Secret data); use 'helm get metadata'." ;;
    install|upgrade|delete|del|uninstall|un|rollback|test|plugin|push|registry)
      deny "'helm $verb' changes a cluster, a registry or helm itself. helmup only edits files; deploy through your GitOps flow." ;;
  esac
  deny "'helm $verb' is not on helmup's read-only list."
}

# --- walk every segment ------------------------------------------------------------------------
# Separators: ; | & (covers && and ||), newlines, parentheses and braces.
SEGMENTS=$(tr ';|&(){}`' '\n\n\n\n\n\n\n\n' <<< "$CMD")

OLDIFS=$IFS
IFS='
'
for seg in $SEGMENTS; do
  IFS=$OLDIFS
  # shellcheck disable=SC2086
  set -- $seg
  piped=false
  if [ "${1:-}" = "@HELMUP_PIPE@" ]; then piped=true; shift; fi
  # Strip leading env assignments and transparent prefixes.
  safe_lookup=false
  prefixed=false
  while [ $# -gt 0 ]; do
    case "$1" in *=*) case "$1" in -*) break ;; esac; shift; continue ;; esac
    case "$(norm "$1")" in
      command)
        shift; prefixed=true
        case "${1:-}" in -v|-V) safe_lookup=true; break ;; esac ;;
      exec|time|nice|nohup|builtin) shift; prefixed=true ;;
      env) shift; prefixed=true ;;
      timeout|gtimeout) shift; [ $# -gt 0 ] && shift; prefixed=true ;;      # timeout <duration>
      sudo) deny "sudo with kubectl/helm is refused." ;;
      *) break ;;
    esac
  done
  [ $# -eq 0 ] && { IFS='
'; continue; }
  # The skills run their helpers as `bash <plugin root>/bin/helmup-<name>`: the path is the program.
  if [ $# -ge 2 ] && [ "$(norm "$1")" = bash ] && own_helper "$2"; then
    shift
  fi
  # `bash <(printf 'k%subectl ...')` runs a script the guard never sees; `diff <(...) <(...)` is fine.
  case "$*" in
    *@HELMUP_PROCIN@*)
      if [ "$safe_lookup" = false ] && piped_runs_stdin "$prefixed" "$@"; then
        deny "a shell or interpreter reading a process substitution (<(...)) cannot be checked; run the commands directly, or from a script file."
      fi ;;
  esac
  if [ "$piped" = true ] && [ "$safe_lookup" = false ] && piped_runs_stdin "$prefixed" "$@"; then
    deny "a shell or interpreter that runs what a pipe feeds it cannot be checked; run the commands directly, or from a script file."
  fi
  case "$1" in
    *'$HELMUP_BRACE'*) deny "a command name built by brace expansion ({a,b} or {1..3}) cannot be checked; write the program's name out." ;;
    *'$'*|*'`'*) deny "a command name built from a variable or substitution ($1) cannot be checked; run the program by its literal name or path." ;;
  esac
  # A prefix's own options (command -p, env --, exec -a x) hide which word is the program.
  if [ "$prefixed" = true ] && [ "$safe_lookup" = false ]; then
    for tok in "$@"; do
      case "$tok" in
        *'$HELMUP_BRACE'*) deny "a command run through a prefix with a brace expansion ({a,b} or {1..3}) cannot be checked; write the words out." ;;
        *'$'*|*'`'*) deny "a command run through a prefix with a variable or substitution ($tok) cannot be checked; run the program by its literal name or path." ;;
      esac
    done
  fi
  # Only programs that never run an argument may take a variable or substitution as one.
  if [ "$safe_lookup" = false ] && ! own_helper "$1"; then
    runner=$(norm "$1")
    case "$runner" in
      echo|printf|cat|ls|grep|egrep|fgrep|test|'['|head|tail|wc|cd|mkdir|basename|dirname|realpath|readlink|stat|uniq|cut|tr|jq|which|type|whereis) ;;
      *) for tok in "$@"; do
           case "$tok" in
             *'$HELMUP_BRACE'*) deny "'$runner' with a brace expansion ({a,b} or {1..3}) may run a command the guard cannot check; write the words out." ;;
             *'$'*|*'`'*) deny "'$runner' with a variable or substitution ($tok) may run a command the guard cannot check; write the value literally." ;;
           esac
         done ;;
    esac
  fi

  # Lookups and printers that never execute their arguments: `command -v kubectl`, `grep helm f`.
  if [ "$safe_lookup" = false ]; then
    case "$1" in
      which|type|whereis|echo|printf|grep|egrep|fgrep|rg|test|'[') safe_lookup=true ;;
    esac
  fi
  if [ "$safe_lookup" = true ]; then IFS='
'; continue; fi

  head_tool=$(tool_of "$1")
  if [ "$head_tool" = kubectl ]; then
    shift; check_kubectl "$@"
  elif [ "$head_tool" = helm ]; then
    shift; check_helm "$@"
  else
    # kubectl/helm somewhere later in a segment headed by another program: bash -c, xargs, watch, eval ...
    for tok in "$@"; do
      if [ -n "$(tool_of "$tok")" ]; then
        deny "kubectl/helm run through '$1' cannot be checked; run it directly."
      fi
    done
  fi
  IFS='
'
done
IFS=$OLDIFS

exit 0
