#!/usr/bin/env bash
# guard-cluster-test.sh — table test for hooks/guard-cluster.sh.
# Each case in guard-cluster-cases.txt is wrapped in a PreToolUse JSON payload and piped to the
# guard; only its verdict is read. No case is ever executed.
# Portability: macOS /bin/bash 3.2 + BSD userland.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
GUARD="${HERE}/../hooks/guard-cluster.sh"
CASES="${HERE}/guard-cluster-cases.txt"

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq is required to build test payloads" >&2; exit 2; }

pass=0; fail=0
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in ''|'#'*) continue ;; esac
  want="${line%%|*}"
  cmd="${line#*|}"
  payload=$(jq -cn --arg c "$cmd" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}')
  out=$(printf '%s' "$payload" | bash "$GUARD")
  rc=$?
  got=allow
  case "$out" in *'"permissionDecision":"deny"'*) got=deny ;; esac
  if [ "$rc" -ne 0 ]; then got="error(rc=$rc)"; fi
  if [ "$got" = "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: want=$want got=$got :: $cmd"
    [ -n "$out" ] && echo "      $out"
  fi
done < "$CASES"

# A backslash-newline continuation is joined as bash joins it; an escaped backslash is not.
for c in "$(printf 'k\\\nubectl delete pod x')" "$(printf 'echo a\\\\\nkubectl delete pod x')"; do
  out=$(jq -cn --arg c "$c" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}' | bash "$GUARD")
  case "$out" in
    *'"permissionDecision":"deny"'*) pass=$((pass + 1)) ;;
    *) fail=$((fail + 1)); echo "FAIL: continuation was not denied :: $c" ;;
  esac
done

# A trailing backslash in a comment does not continue the line in bash, so the next line runs.
for c in "$(printf 'echo hi # note \\\nkubectl delete ns foo')" \
         "$(printf 'echo hi;# note \\\nhelm uninstall foo')" \
         "$(printf 'cat <<E\nsay "hi\nE\necho hi # x \\\nkubectl delete ns foo')" \
         "$(printf 'echo \\$%sa\\%s # c \\\nkubectl delete ns x #%s' "'" "'" "'")"; do
  out=$(jq -cn --arg c "$c" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}' | bash "$GUARD")
  case "$out" in
    *'"permissionDecision":"deny"'*) pass=$((pass + 1)) ;;
    *) fail=$((fail + 1)); echo "FAIL: line after a commented backslash was not denied :: $c" ;;
  esac
done
for c in "$(printf 'echo "a # b" \\\n  kubectl')" "$(printf 'echo a#b \\\nkubectl get pods')" \
         "$(printf 'kubectl get pods \\\n  -n foo \\\n  -o wide')"; do
  out=$(jq -cn --arg c "$c" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}' | bash "$GUARD")
  case "$out" in
    *'"permissionDecision":"deny"'*) fail=$((fail + 1)); echo "FAIL: a quoted or mid-word # was read as a comment :: $c" ;;
    *) pass=$((pass + 1)) ;;
  esac
done

# A deny quoting command text with control characters must still be valid JSON.
for c in "$(printf 'foo $X\001')" "$(printf 'xargs $Y\r')" "$(printf 'make $(k)\033')"; do
  out=$(jq -cn --arg c "$c" '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}' | bash "$GUARD")
  if printf '%s' "$out" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1)); echo "FAIL: deny with a control character is not valid JSON :: $(printf '%s' "$c" | od -c | head -1)"
  fi
done

# A payload the guard cannot parse must fail closed for cluster-shaped input.
out=$(printf '%s' 'not json kubectl delete pod x' | /bin/bash "$GUARD" 2>/dev/null)
case "$out" in
  *'"permissionDecision":"deny"'*) pass=$((pass + 1)) ;;
  *) fail=$((fail + 1)); echo "FAIL: unparseable cluster-shaped payload was not denied" ;;
esac

echo ""
if [ "$fail" -eq 0 ]; then
  echo "RESULT: PASS — $pass case(s)"
  exit 0
fi
echo "RESULT: FAIL — $fail of $((pass + fail)) case(s)"
exit 1
