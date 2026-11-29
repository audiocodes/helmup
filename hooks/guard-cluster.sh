#!/usr/bin/env bash
# guard-cluster.sh — PreToolUse(Bash) hook: kubectl and helm may READ a cluster, never change it.
#
# Registered by the /helmup:upgrade skill's frontmatter. Claude Code keeps a skill's hooks for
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
#   Known limit: a script file that calls kubectl internally is not inspected.
#
# Output: a deny is JSON on stdout (hookSpecificOutput.permissionDecision=deny), exit 0.
#         Anything not denied exits 0 silently — normal permission handling applies.
# Portability: macOS /bin/bash 3.2 + BSD userland. No declare -A, mapfile, grep -P, or \s.

set -u

INPUT=$(cat)

deny() {
  local reason="helmup read-only guard: $1"
  # A raw control character would make the JSON invalid, and an invalid deny is not enforced.
  reason=$(printf '%s' "$reason" | LC_ALL=C tr '\001-\037\177' ' ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$reason"
  exit 0
}

# --- extract tool_input.command ------------------------------------------------------------
CMD=""
EXTRACTED=false
if command -v jq >/dev/null 2>&1; then
  if CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null); then
    EXTRACTED=true
  fi
fi
if [ "$EXTRACTED" = false ] && command -v python3 >/dev/null 2>&1; then
  if CMD=$(printf '%s' "$INPUT" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print((d.get("tool_input") or {}).get("command") or "")' 2>/dev/null); then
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
NAIVE=$(printf '%s\n' "$CMD" | awk '{ if (match($0, /\\+$/) && RLENGTH % 2) { printf "%s", substr($0, 1, length($0) - 1) } else print }')
# Bash never continues a comment or a single-quoted line; this join knows quotes and comments.
AWARE=$(printf '%s\n' "$CMD" | awk '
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
  }')
# Any join can hide a line bash runs on its own, so the lines unjoined are checked as well.
RAW=$CMD
CMD=$NAIVE
[ "$AWARE" != "$NAIVE" ] && CMD="$CMD
$AWARE"
[ "$RAW" != "$NAIVE" ] && CMD="$CMD
$RAW"
# The skill's PATH fallback names its own helpers through the plugin root; read that as literal.
CMD=$(printf '%s' "$CMD" | sed -e 's#\${CLAUDE_PLUGIN_ROOT}/bin/helmup-#/plugin-root/bin/helmup-#g' -e 's#\$CLAUDE_PLUGIN_ROOT/bin/helmup-#/plugin-root/bin/helmup-#g')

# Fast path: nothing kubectl/helm-shaped, even with quotes and escapes removed, and nothing dynamic.
FLAT=$(printf '%s' "$CMD" | tr -d '"'"'"'\\')
case "$FLAT" in
  *kubectl*|*helm*|*'$'*|*'`'*) ;;
  *) exit 0 ;;
esac

set -f   # word splitting below must never glob-expand

# Is a token kubectl or helm, ignoring quotes and a leading path?
tool_of() {
  local t="$1"
  t=$(printf '%s' "$t" | tr -d '"'"'"'\\')
  t="${t##*/}"
  case "$t" in
    kubectl|kubectl.exe) echo kubectl ;;
    helm|helm.exe) echo helm ;;
    *) echo "" ;;
  esac
}

# A program word with quotes, backslashes and any leading path removed.
norm() { local t; t=$(printf '%s' "$1" | tr -d '"'"'"'\\'); printf '%s' "${t##*/}"; }

# Does the command contain a kubectl/helm WORD anywhere (not helmup-*, not helm-charts/)?
mentions_tool=false
for tok in $(printf '%s' "$CMD" | tr ';|&(){}<>`$=' '            '); do
  if [ -n "$(tool_of "$tok")" ]; then mentions_tool=true; break; fi
done
if [ "$mentions_tool" = false ]; then
  # No tool word, but a variable or substitution may still name one: the segment walk decides.
  case "$CMD" in *'$'*|*'`'*) ;; *) exit 0 ;; esac
else
  # Indirection the guard cannot see through.
  case "$CMD" in
    *'$('*|*'`'*) deny "command substitution around kubectl/helm is not allowed; run the command directly." ;;
  esac
fi

lower() { printf '%s' "$1" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz'; }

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
    t=$(printf '%s' "$tok" | tr -d '"'"'"'')
    case "$t" in
      --raw|--raw=*) deny "kubectl --raw is not allowed (it reaches arbitrary API paths)." ;;
      --as|--as=*|--as-group|--as-group=*|--as-uid|--as-uid=*) deny "kubectl impersonation (--as*) is not allowed." ;;
      --token|--token=*|--username|--username=*|--password|--password=*) deny "passing kubectl credentials on the command line is not allowed." ;;
      -f|--filename|--filename=*|-f=*|-k|--kustomize|--kustomize=*) deny "kubectl -f/-k (file or kustomize input) is not allowed; name resources directly." ;;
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
        if is_secret_ref "$t"; then deny "reading Kubernetes Secrets is not allowed."; fi
      done
      return 0 ;;
    explain|api-resources|api-versions|version|options|help) return 0 ;;
    cluster-info)
      [ "$sub" = "dump" ] && deny "kubectl cluster-info dump is not allowed (it dumps far more than needed)."
      return 0 ;;
    auth)
      case "$sub" in can-i|whoami) return 0 ;; esac
      deny "only 'kubectl auth can-i' and 'kubectl auth whoami' are allowed." ;;
    config)
      case "$sub" in
        current-context|get-contexts|get-clusters|get-users) return 0 ;;
        view) return 0 ;;                             # --raw already refused above
      esac
      deny "'kubectl config $sub' changes or exposes kubeconfig; only current-context, get-contexts, get-clusters and view (without --raw) are allowed." ;;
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
    t=$(printf '%s' "$tok" | tr -d '"'"'"'')
    case "$t" in
      --kube-as-user|--kube-as-user=*|--kube-as-group|--kube-as-group=*) deny "helm impersonation (--kube-as-*) is not allowed." ;;
      --kube-token|--kube-token=*) deny "passing a cluster token to helm is not allowed." ;;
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
      t=$(printf '%s' "$tok" | tr -d '"'"'"'')
      case "$t" in
        --force-update|--force-update=*) deny "'helm repo add --force-update' is not allowed (it repoints an existing alias); pick a new alias instead." ;;
        --password|--password=*) deny "'helm repo add --password' is not allowed (the password would land in the transcript); add the repository without credentials, or ask the user to add it." ;;
      esac
    done
  fi

  case "$verb" in
    "") return 0 ;;
    list|ls|history|hist) return 0 ;;
    status)
      deny "'helm status' is not allowed (it prints the chart's rendered notes, which can carry Secret data); use 'helm list -o json' or 'helm get metadata -o json'." ;;
    show|inspect|search|repo|pull|fetch|template|lint|dependency|dep|dependencies|package|verify|version|env|completion|help|create)
      return 0 ;;
    get)
      case "$sub" in
        metadata) return 0 ;;
      esac
      deny "'helm get ${sub:-<none>}' is not allowed (values, notes, manifest, all and hooks can print Secret data); use 'helm get metadata'." ;;
    install|upgrade|delete|del|uninstall|un|rollback|test|plugin|push|registry)
      deny "'helm $verb' changes a cluster, a registry or helm itself. helmup only edits files; deploy through your GitOps flow." ;;
  esac
  deny "'helm $verb' is not on helmup's read-only allowlist."
}

# --- walk every segment ------------------------------------------------------------------------
# Separators: ; | & (covers && and ||), newlines, parentheses and braces.
SEGMENTS=$(printf '%s\n' "$CMD" | tr ';|&(){}`' '\n\n\n\n\n\n\n\n')

OLDIFS=$IFS
IFS='
'
for seg in $SEGMENTS; do
  IFS=$OLDIFS
  # shellcheck disable=SC2086
  set -- $seg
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
      sudo) deny "sudo with kubectl/helm is not allowed." ;;
      *) break ;;
    esac
  done
  [ $# -eq 0 ] && { IFS='
'; continue; }
  case "$1" in
    *'$'*|*'`'*) deny "a command name built from a variable or substitution ($1) cannot be checked; run the program by its literal name or path." ;;
  esac
  # A prefix's own options (command -p, env --, exec -a x) hide which word is the program.
  if [ "$prefixed" = true ] && [ "$safe_lookup" = false ]; then
    for tok in "$@"; do
      case "$tok" in
        *'$'*|*'`'*) deny "a command run through a prefix with a variable or substitution ($tok) cannot be checked; run the program by its literal name or path." ;;
      esac
    done
  fi
  # Only programs that never run an argument may take a variable or substitution as one.
  if [ "$safe_lookup" = false ]; then
    runner=$(norm "$1")
    case "$runner" in
      echo|printf|cat|ls|grep|egrep|fgrep|test|'['|head|tail|wc|cd|mkdir|basename|dirname|realpath|readlink|stat|uniq|cut|tr|jq|which|type|whereis|helmup-*) ;;
      *) for tok in "$@"; do
           case "$tok" in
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
