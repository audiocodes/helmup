---
name: doctor
description: 'Check that the local tools helmup needs are installed (helm 3.8+, git, jq or python3) and show whether a kube context is available for read-only cluster checks. Use when: helmup setup, helmup prerequisites, is helmup ready, helm version too old.'
allowed-tools: Bash(bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-doctor *)
---

Run `bash ${CLAUDE_PLUGIN_ROOT}/bin/helmup-doctor` exactly so, never by bare name (another helmup
plugin's copy may be first on PATH; quote the path only if it holds a space), and show its output
as is. If anything is marked ✗, give the one install command that fixes it for the user's
platform (macOS: Homebrew; Debian/Ubuntu: apt; otherwise the link the doctor printed).
Do not contact a cluster and do not change any file.
