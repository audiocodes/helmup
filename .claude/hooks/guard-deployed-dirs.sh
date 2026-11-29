#!/usr/bin/env bash
# PreToolUse guard for the helm-upgrade pipeline — authorization-aware.
#
# Guards mutations of deployed chart directories (parsed live from .claude/profiles/*.yaml).
# Instead of prompting on every write, it authorizes per env via the approval ledger, so an
# approved update-config run executes silently and an UNapproved mutation is blocked outright.
#
# Posture (env var HELM_UPGRADE_APPROVAL, default "enforce"):
#   enforce  — chartDir mutation needs a VALID approval token on disk → allow; else → deny.
#   auto     — trusted unattended/CI: allow chartDir mutations (rm -rf of a chartDir still denied).
#   defer    — emit no opinion; the caller's permission_mode / canUseTool governs (SDK/headless).
#
# Absolute floor (every posture): `rm -rf|rm -r|rm -fr <chartDir>` → deny (Safety Invariant #6).
#
# Token validity (enforce): upgrade/.approvals/<op>-<chart>-<env>.yaml with consumedAt null,
# approvedAt ≤ 24h, and sha256 == shasum of upgrade/.pending/<op>-<chart>-<env>.md.
#
# Which op authorizes what:
#   update-config   — ANY mutation of a chartDir (file write or Bash verb).
#   feature-apply   — ADDITIONALLY a values-YAML file_path inside a chartDir, and nothing else:
#                     never a Bash mutation, never a template. That is the one case where
#                     adopting a feature has to write into a deployed dir, because a profile may
#                     legitimately keep values-<env>.yaml beside the chart (git-sync repos).
#   profile-repoint — writes to .claude/profiles/<chart>.yaml.
#   values-draft-overwrite — deliberately NOT accepted here. It authorizes replacing a draft
#                     under upgrade/, a path this hook does not guard at all; honouring it for a
#                     deployed-dir write would silently widen it into an update-config.
#
# Anything whose target is under upgrade/ falls through to the fail-open exit: no ledger pair is
# needed or expected there (upgrade/ is scratch — helm-prepare regenerates those drafts freely).
# The harness permission prompt (interactive) or the posture (headless) is the only gate.
# upgrade/.pending and upgrade/.approvals are read paths only; writes to them fail open by design.
# A token whose pending file is missing is permanently invalid (token_valid below) — recover by
# rewriting the pending file and re-hashing the token, never by deleting the pending file.
#
# Agents run the SAME chartDir scrape (grep '^    chartDir:' .claude/profiles/*.yaml) and the same
# lexical prefix comparison to predict this verdict before writing. Keep the pattern below and
# theirs identical: on drift the dangerous direction fails safe (agent thinks unguarded → this
# hook denies → a visible deny, never a silent write into a deployed dir).
#
# Fail-OPEN for unrelated paths (never block a write outside any chartDir/profile). Fail-CLOSED
# for the allow branch: any token-verification error → do NOT allow (enforce → deny).
# bash 3.2 / BSD compatible (no declare -A, no mapfile, no grep -P, no \s).

set -u   # no -e: fail-open

INPUT="$(cat 2>/dev/null || true)"
[ -n "$INPUT" ] || exit 0

# --- extract tool_name / file_path / command from hook JSON (jq -> python3 -> sed fallback) ---
TOOL_NAME=""; FILE_PATH=""; COMMAND=""
if command -v jq >/dev/null 2>&1; then
  TOOL_NAME=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null || true)
  FILE_PATH=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty' 2>/dev/null || true)
  COMMAND=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null || true)
elif command -v python3 >/dev/null 2>&1; then
  eval "$(printf '%s' "$INPUT" | python3 -c '
import json, shlex, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
ti = d.get("tool_input") or {}
print("TOOL_NAME=%s" % shlex.quote(str(d.get("tool_name") or "")))
print("FILE_PATH=%s" % shlex.quote(str(ti.get("file_path") or "")))
print("COMMAND=%s"   % shlex.quote(str(ti.get("command") or "")))
' 2>/dev/null || true)"
else
  # crude fallback: flat string fields only — good enough for the fields we need
  TOOL_NAME=$(printf '%s' "$INPUT" | sed -n 's/.*"tool_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  FILE_PATH=$(printf '%s' "$INPUT" | sed -n 's/.*"file_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  COMMAND=$(printf '%s' "$INPUT" | sed -n 's/.*"command"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi

case "$TOOL_NAME" in
  Write|Edit|MultiEdit|NotebookEdit|Bash) : ;;
  *) exit 0 ;;
esac

# Strip a leading "./" so a relative target still matches the relative chartDir patterns below.
# Purely a normalization: it makes the lexical match catch MORE paths, never fewer, so the drift
# against the agent-side prediction (which does the same bare string compare) stays in the safe
# direction — agent thinks unguarded, hook denies, a visible deny rather than a silent write.
FILE_PATH="${FILE_PATH#./}"

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(pwd)}"
PROFILES_DIR="$PROJECT_DIR/.claude/profiles"
APPROVALS_DIR="$PROJECT_DIR/upgrade/.approvals"
PENDING_DIR="$PROJECT_DIR/upgrade/.pending"
[ -d "$PROFILES_DIR" ] || exit 0

POSTURE="${HELM_UPGRADE_APPROVAL:-enforce}"
case "$POSTURE" in auto|defer|enforce) : ;; *) POSTURE="enforce" ;; esac

emit() { # $1 = decision, $2 = reason
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' "$1" "$2"
  exit 0
}

# --- ledger helpers (fail-closed: any error returns non-zero → not valid) -------------------
_sha256() { # $1 = file
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  fi
}

_iso_epoch() { # $1 = ISO8601 (…Z) -> epoch seconds, or empty
  local e
  e=$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null) || e=""
  [ -n "$e" ] || e=$(date -d "$1" +%s 2>/dev/null) || e=""
  printf '%s' "$e"
}

_tok_field() { # $1 = token file, $2 = key
  sed -n "s/^${2}:[[:space:]]*//p" "$1" 2>/dev/null | head -1 \
    | sed 's/[[:space:]]*$//' | tr -d '"'
}

token_valid() { # $1 op, $2 chart, $3 env  -> 0 if a valid, fresh, unconsumed, hash-matched token exists
  local tok pend consumed want got appat ts now age
  tok="$APPROVALS_DIR/$1-$2-$3.yaml"
  pend="$PENDING_DIR/$1-$2-$3.md"
  [ -f "$tok" ] || return 1
  [ -f "$pend" ] || return 1
  consumed=$(_tok_field "$tok" consumedAt)
  case "$consumed" in ""|null|"~") : ;; *) return 1 ;; esac
  want=$(_tok_field "$tok" sha256)
  [ -n "$want" ] || return 1
  got=$(_sha256 "$pend")
  [ -n "$got" ] || return 1
  [ "$want" = "$got" ] || return 1
  appat=$(_tok_field "$tok" approvedAt)
  [ -n "$appat" ] || return 1
  ts=$(_iso_epoch "$appat")
  [ -n "$ts" ] || return 1
  now=$(date +%s 2>/dev/null) || return 1
  age=$(( now - ts ))
  [ "$age" -ge 0 ] && [ "$age" -le 86400 ] || return 1
  return 0
}

profile_token_valid() { # $1 chart -> 0 if ANY valid profile-repoint token for this chart
  local tok env
  for tok in "$APPROVALS_DIR"/profile-repoint-"$1"-*.yaml; do
    [ -f "$tok" ] || continue
    env=$(basename "$tok" .yaml)
    env="${env#profile-repoint-$1-}"
    if token_valid profile-repoint "$1" "$env"; then return 0; fi
  done
  return 1
}

# --- profile write (chartDir repoint): allow on posture/token; NEVER deny (keeps helm-profile working) ---
if [ -n "$FILE_PATH" ]; then
  case "$FILE_PATH" in
    *"/.claude/profiles/"*.yaml|".claude/profiles/"*.yaml)
      pchart=$(basename "$FILE_PATH" .yaml)
      case "$POSTURE" in
        auto)  emit allow "auto posture: profile write $FILE_PATH" ;;
        defer) exit 0 ;;
        enforce)
          if profile_token_valid "$pchart"; then
            emit allow "valid profile-repoint token for $pchart — profile write authorized"
          fi
          # no token: stay silent (normal permission flow) — profile writes are low-risk and
          # helm-profile create/backfill must not be blocked.
          exit 0 ;;
      esac
      ;;
  esac
fi

# --- collect (chart|env|chartDir) tuples from every profile (bash 3.2 safe) ------------------
TUPLES=""
for prof in "$PROFILES_DIR"/*.yaml; do
  [ -f "$prof" ] || continue
  chart=$(basename "$prof" .yaml)
  last2=""
  while IFS= read -r line; do
    case "$line" in
      "  "[!\ ]*:*)                       # exactly 2 leading spaces → an env (or section) key
        k="${line#  }"; k="${k%%:*}"; k="${k%% *}"; last2="$k" ;;
    esac
    case "$line" in
      "    chartDir:"*)                    # exactly 4 leading spaces → a deployed chartDir
        d="${line#*chartDir:}"
        d=$(printf '%s' "$d" | sed 's/^[[:space:]]*//; s/[[:space:]]*#.*$//; s/[[:space:]]*$//; s/^"//; s/"$//')
        if [ -n "$d" ] && [ -n "$last2" ]; then
          TUPLES="${TUPLES}${chart}|${last2}|${d}
"
        fi ;;
    esac
  done < "$prof"
done
[ -n "$TUPLES" ] || exit 0

# symlink_between reports success (0) when $1, or any path component from $1 down to $2, is a
# symbolic link. It is the PHYSICAL half of a containment test whose other half is lexical.
#
# The lexical prefix comparison below proves a claim about a STRING: file_path begins with the
# chartDir. The filesystem then resolves that path, and git stores symlinks — so a committed
# `<chartDir>/values-prod.yaml -> ../../../../etc/whatever` is judged INSIDE the guarded dir,
# collects an approval token, and lands outside it. The hook's own approval becomes the
# authorization for the write it exists to gate.
#
# Testing the leaf alone is not enough: PreToolUse fires BEFORE the tool runs, so a new-file write
# — the routine case — has no leaf to Lstat, while a directory above it may be the link. Hence the
# walk. No realpath/readlink -f: neither is dependable on older BSD, and canonicalizing would
# force every agent that predicts this verdict to canonicalize too.
symlink_between() { # $1 base (absolute), $2 target (absolute or project-relative)
  local base full rest seg cur
  base="$1"; full="$2"
  # Normalize the target into the SAME form as base, derived exactly as absdir is from dir.
  # The caller's lexical case matches EITHER the relative chartDir or the absolute one, so a
  # relative file_path arrives here beside an absolute base. Without this the prefix strip below
  # is a no-op and the walk tests base/<the whole relative path> — a doubled path that does not
  # exist — so every component INCLUDING the leaf goes unchecked and decide() allows under auto.
  case "$full" in
    /*) ;;
    *) full="$PROJECT_DIR/$full" ;;
  esac
  [ -L "$base" ] && return 0
  case "$full" in
    "$base"|"$base"/*) ;;
    # The target cannot be related to the base, so the walk below would prove nothing about it.
    # Report a symlink, i.e. deny: an inconclusive containment test must never read as "no
    # symlink found", because that is the answer which authorizes the write. Unreachable while
    # the caller only calls this after its own prefix match, which is the point — the two must
    # not be able to drift into disagreeing silently.
    *) return 0 ;;
  esac
  rest="${full#"$base"}"
  rest="${rest#/}"
  cur="$base"
  while [ -n "$rest" ]; do
    case "$rest" in
      */*) seg="${rest%%/*}"; rest="${rest#*/}" ;;
      *)   seg="$rest";       rest="" ;;
    esac
    cur="$cur/$seg"
    [ -L "$cur" ] && return 0
  done
  return 1
}

decide() { # $1 chart, $2 env, $3 reason, $4 (optional) "valuesfile" when the target is a values YAML
  case "$POSTURE" in
    auto)  emit allow "auto posture (HELM_UPGRADE_APPROVAL=auto): $3" ;;
    defer) exit 0 ;;
    enforce)
      if token_valid update-config "$1" "$2"; then
        emit allow "valid update-config approval token for $1/$2 — $3"
      fi
      # A feature-apply token authorizes ONE values-file write and nothing else. Callers pass the
      # 4th arg only for a values-YAML file_path, so the Bash branch (3 args) can never reach it.
      if [ "${4:-}" = "valuesfile" ] && token_valid feature-apply "$1" "$2"; then
        emit allow "valid feature-apply approval token for $1/$2 (values-file write) — $3"
      fi
      emit deny "no valid approval token for $1/$2 — approve the update-config plan, or for a values-file write the feature-apply selection (token under upgrade/.approvals), before mutating. $3" ;;
  esac
}

printf '%s' "$TUPLES" | while IFS= read -r tup; do
  [ -n "$tup" ] || continue
  chart="${tup%%|*}"; rest="${tup#*|}"
  env="${rest%%|*}";  dir="${rest#*|}"
  dir="${dir%/}"

  # A profile chartDir is usually relative to the project root (platform-generated ones
  # always are: environments/<env>/<chart>), while the Write/Edit tools always report an
  # ABSOLUTE file_path. Comparing those two directly never matches, which left the
  # file-path branch below dead for every generated profile. Carry both forms.
  # The Bash branch needs no equivalent: an absolute path in a command string still
  # contains the relative one as a substring.
  absdir="$dir"
  case "$dir" in
    /*) ;;
    *) absdir="$PROJECT_DIR/$dir" ;;
  esac

  if [ "$TOOL_NAME" = "Bash" ] && [ -n "$COMMAND" ]; then
    case "$COMMAND" in
      *"$dir"*)
        # absolute floor: destructive removal of the chartDir itself → deny in every posture
        case "$COMMAND" in
          *"rm -rf $dir"*|*"rm -fr $dir"*|*"rm -r $dir"*)
            emit deny "Destructive removal of deployed chart dir $dir — Safety Invariant #6: chart dirs are never deleted." ;;
        esac
        # absolute floor: a symlinked chartDir puts every mutation below outside the guarded dir.
        # COMMAND is a raw string with no per-argument parsing, so the target itself cannot be
        # tested here — but the dir can, and a linked dir defeats the check wholesale.
        if [ -L "$absdir" ]; then
          emit deny "Deployed chart dir $dir is a symbolic link — refusing to mutate through it in any posture: the lexical prefix check that authorizes this write cannot see where the link points."
        fi
        # a mutating verb touching the chartDir → posture decision (mv-to-backup included)
        case "$COMMAND" in
          *"rm "*|*"mv "*|*"cp "*|*"rsync "*|*"mkdir "*|*"tee "*)
            decide "$chart" "$env" "command mutates deployed chart dir $dir" ;;
        esac
        ;;
    esac
  fi

  if [ -n "$FILE_PATH" ]; then
    case "$FILE_PATH" in
      "$dir"|"$dir"/*|"$absdir"|"$absdir"/*)
        # Emitted BEFORE decide(), which short-circuits auto→allow and defer→exit on its first
        # line: a floor that only held under `enforce` would be absent from exactly the postures
        # that have no human in the loop. Safe to make unconditional because an executor pod's
        # workspace provably contains no symlinks — every bundle member is written as a regular
        # file and the readers skip non-regular tar entries — so this cannot fire spuriously
        # where the posture is `auto`.
        if symlink_between "$absdir" "$FILE_PATH"; then
          emit deny "The write target $FILE_PATH is, or lies under, a symbolic link inside deployed chart dir $dir — refusing in any posture: it is inside the guarded dir by name and may be outside it on disk, so an approval token here would authorize a write the token's scope never covered."
        fi
        # Classify the target: only a values YAML can be authorized by a feature-apply token.
        # Templates, Chart.yaml, subcharts and everything else still require update-config.
        cls=""
        case "$FILE_PATH" in
          *values*.yaml|*values*.yml) cls="valuesfile" ;;
        esac
        decide "$chart" "$env" "write inside deployed chart dir $dir" "$cls" ;;
    esac
  fi
done

# The while loop runs in a pipe subshell; emit's stdout is already flushed before its exit.
exit 0
