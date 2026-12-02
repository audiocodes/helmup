#!/usr/bin/env bash
# Shared helper for idempotent helm repo management.
# Source this file from any skill script that needs helm repo access.
#
# Usage:
#   source "$(dirname "$0")/../../shared/helm-repo.sh"
#   ensure_helm_repo <alias> <url>
#
# Behavior:
#   - If the repo alias already exists with the correct URL → helm repo update only,
#     and even that is SKIPPED when the local index is fresher than the TTL (below)
#   - If the repo alias exists with a different URL → helm repo add --force-update
#   - If the repo alias does not exist → helm repo add (which downloads the index itself)
#   - NEVER removes the repo on exit — it is a shared resource across pipeline stages
#
# TTL cache:
#   `helm repo update` used to run on EVERY call — version-check triggered ~3 updates per
#   dependency. Now the update is skipped when the alias's local index file under
#   `helm env HELM_REPOSITORY_CACHE` is newer than HELM_REPO_UPDATE_TTL minutes (default 10).
#   Bypass with HELM_REPO_FORCE_REFRESH=1 (callers expose this as a --force-refresh flag)
#   or HELM_REPO_UPDATE_TTL=0.
#
# Portability: must run on macOS /bin/bash 3.2 and BSD userland — freshness uses
# `find -mmin` (portable) instead of `stat` (BSD/GNU flags diverge).

# _helm_repo_index_fresh ALIAS
#   Returns 0 when the cached index for ALIAS is newer than the TTL → update can be skipped.
_helm_repo_index_fresh() {
  local alias="$1"
  local ttl_min="${HELM_REPO_UPDATE_TTL:-10}"
  [[ "${HELM_REPO_FORCE_REFRESH:-0}" == "1" ]] && return 1
  [[ "$ttl_min" = "0" ]] && return 1
  local cache_dir idx
  cache_dir=$(helm env HELM_REPOSITORY_CACHE 2>/dev/null || true)
  [[ -n "$cache_dir" && -d "$cache_dir" ]] || return 1
  idx="${cache_dir}/${alias}-index.yaml"
  [[ -f "$idx" ]] || return 1
  [[ -n "$(find "$idx" -mmin "-${ttl_min}" 2>/dev/null)" ]]
}

# ensure_helm_repo ALIAS URL [TIMEOUT]
#   Returns 0 on success, 1 on failure, 2 when the alias exists but its index could not be
#   refreshed: the cached index may be stale, so a caller asking "what is the newest version?"
#   must treat 2 as no answer. One that only needs a pinned version may still use the cache.
#   TIMEOUT is optional (seconds); defaults to no timeout.
ensure_helm_repo() {
  local alias="$1" url="$2" tmout="${3:-}"
  local helm_cmd=( helm )
  # `timeout` is GNU coreutils — absent on stock macOS; fall back to plain helm
  if [[ -n "$tmout" ]] && command -v timeout >/dev/null 2>&1; then
    helm_cmd=( timeout "$tmout" helm )
  fi

  # Check if alias already exists with the correct URL (parse table output — portable)
  local existing_url
  existing_url=$("${helm_cmd[@]}" repo list 2>/dev/null \
    | awk -v a="$alias" '$1 == a {print $2}' || true)

  if [[ "$existing_url" == "$url" ]]; then
    # Repo exists with correct URL — update the index only when the TTL has expired
    if _helm_repo_index_fresh "$alias"; then
      return 0
    fi
    "${helm_cmd[@]}" repo update "$alias" >/dev/null 2>&1 || return 2
    return 0
  fi

  # An alias that exists with ANOTHER url belongs to someone: repointing it would silently change
  # where the user's own later helm commands fetch from. Only helmup's own aliases
  # (_helm-upgrade-*, __vc_*, _discover_*) are re-bound; anything else is a conflict (exit 1).
  if [[ -n "$existing_url" ]]; then
    case "$alias" in
      _helm-upgrade-*|__vc_*|_discover_*) ;;
      *) echo "helm repo alias '${alias}' already points to ${existing_url}, not ${url}; not changing it" >&2
         return 1 ;;
    esac
  fi

  # Repo missing or URL changed — add (--force-update handles both cases and downloads the
  # index itself, so no separate `helm repo update` is needed afterwards)
  if ! "${helm_cmd[@]}" repo add "$alias" "$url" --force-update >/dev/null 2>&1; then
    return 1
  fi
  return 0
}
