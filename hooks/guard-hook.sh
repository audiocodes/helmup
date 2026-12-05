#!/usr/bin/env bash
# PreToolUse(Bash) hook: runs helmup's read-only cluster guard; its output only reaches stderr.
bash "${CLAUDE_PLUGIN_ROOT}/hooks/guard-cluster.sh" >&2
