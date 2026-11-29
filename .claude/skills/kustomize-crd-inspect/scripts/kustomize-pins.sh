#!/usr/bin/env bash
# kustomize-pins.sh — offline pin + file:line lister for kustomize checkouts; see ../SKILL.md.

set -euo pipefail

MAX_DEPTH=10
TAB="$(printf '\t')"
# Keep in step with discovery.crdBundleVersionKeys (internal/discovery/crds.go).
BUNDLE_KEYS="gateway.networking.k8s.io/bundle-version gateway.networking.k8s.io/channel operator.prometheus.io/version app.kubernetes.io/version helm.sh/chart"

PINS=0
SKIPS=0
VISITED=""

usage() {
  echo "usage: kustomize-pins.sh <repo-root> [<app-path>] [--target-revision <rev>]" >&2
  exit 2
}

ROOT_ARG=""
APP_ARG=""
TARGET_REV=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target-revision)
      [ $# -ge 2 ] || usage
      TARGET_REV="$2"
      shift 2
      ;;
    --target-revision=*)
      TARGET_REV="${1#*=}"
      shift
      ;;
    -*) usage ;;
    *)
      if [ -z "$ROOT_ARG" ]; then
        ROOT_ARG="$1"
      elif [ -z "$APP_ARG" ]; then
        APP_ARG="$1"
      else
        usage
      fi
      shift
      ;;
  esac
done
[ -n "$ROOT_ARG" ] || usage
if [ ! -d "$ROOT_ARG" ]; then
  echo "kustomize-pins: repo root not found: $ROOT_ARG" >&2
  exit 2
fi
ROOT="$(cd "$ROOT_ARG" && pwd -P)"

# normpath <rel> — lexical: collapses '.', '..' and '//'; a result starting '..' climbed out.
normpath() {
  printf '%s\n' "$1" | awk -F/ '{
    n = 0
    for (i = 1; i <= NF; i++) {
      s = $i
      if (s == "" || s == ".") continue
      if (s == "..") { if (n > 0 && out[n] != "..") n--; else out[++n] = ".."; continue }
      out[++n] = s
    }
    r = ""
    for (i = 1; i <= n; i++) r = r (i > 1 ? "/" : "") out[i]
    print (r == "" ? "." : r)
  }'
}

join() {
  if [ "$1" = "." ]; then printf '%s\n' "$2"; else printf '%s/%s\n' "$1" "$2"; fi
}

# physical <abs> — every symlink resolved; fails when a hop is missing or the chain exceeds 16 hops.
physical() {
  local p="$1" t d hops=0
  while [ -L "$p" ] && [ "$hops" -lt 16 ]; do
    t="$(readlink "$p")"
    case "$t" in
      /*) p="$t" ;;
      *) p="$(dirname "$p")/$t" ;;
    esac
    hops=$((hops + 1))
  done
  [ ! -L "$p" ] || return 1
  if [ -d "$p" ]; then
    (cd -P "$p" && pwd -P)
    return
  fi
  d="$(cd -P "$(dirname "$p")" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s\n' "$d" "$(basename "$p")"
}

inside_root() {
  local phys
  phys="$(physical "$1")" || return 1
  case "$phys" in
    "$ROOT" | "$ROOT"/*) return 0 ;;
  esac
  return 1
}

seen() {
  case "$VISITED" in
    *"
$1
"*) return 0 ;;
  esac
  VISITED="${VISITED}
$1
"
  return 1
}

emit_pin() { # kind version location ref
  printf 'PIN\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
  PINS=$((PINS + 1))
}

emit_skip() { # location entry reason
  printf 'SKIP\t%s\t%s\t%s\n' "$1" "$2" "$3"
  SKIPS=$((SKIPS + 1))
}

is_remote() {
  case "$1" in
    *://* | github.com/* | git@* | *\?ref=*) return 0 ;;
  esac
  return 1
}

emit_remote() { # entry location
  local entry="$1" loc="$2" tag ref
  tag="$(printf '%s\n' "$entry" | sed -n 's#.*/releases/download/\([^/?]*\)/.*#\1#p')"
  if [ -n "$tag" ]; then
    emit_pin release-url "$tag" "$loc" "$entry"
    return
  fi
  ref="$(printf '%s\n' "$entry" | sed -n 's#.*[?&]ref=\([^&]*\).*#\1#p')"
  emit_pin remote-ref "${ref:-unpinned}" "$loc" "$entry"
}

# kustomization_records <file> — rows E\tline\tfield\tentry and H\tline\tver\tname\trepo.
kustomization_records() {
  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function unq(s) {
      s = trim(s)
      if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
      return s
    }
    function nocomment(s) { sub(/[ \t]+#.*$/, "", s); return s }
    function indent(s) { match(s, /^[ ]*/); return RLENGTH }
    function flush() {
      if (hin) {
        printf "H\t%d\t%s\t%s\t%s\n", (hver == "" ? hline : hvline), (hver == "" ? "unpinned" : hver),
          (hname == "" ? "-" : hname), (hrepo == "" ? "-" : hrepo)
      }
      hin = 0; hname = ""; hrepo = ""; hver = ""
    }
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    /^[^ \t#-][^:]*:/ {
      flush()
      key = $0; sub(/:.*/, "", key); key = unq(key)
      rest = $0; sub(/^[^:]*:/, "", rest); rest = trim(nocomment(rest))
      sec = ""
      if (key == "resources" || key == "bases" || key == "components" || key == "crds") sec = "list"
      else if (key == "helmCharts") sec = "helm"
      if (sec == "list" && rest ~ /^\[.*\]$/) {
        n = split(substr(rest, 2, length(rest) - 2), parts, ",")
        for (i = 1; i <= n; i++) { e = unq(parts[i]); if (e != "") printf "E\t%d\t%s\t%s\n", NR, key, e }
        sec = ""
      }
      next
    }
    sec == "list" && /^[ \t]*-[ \t]+/ {
      e = $0; sub(/^[ \t]*-[ \t]+/, "", e); e = unq(nocomment(e))
      if (e != "") printf "E\t%d\t%s\t%s\n", NR, key, e
      next
    }
    sec == "helm" {
      line = nocomment($0)
      if (line ~ /^[ ]*-[ ]+/ && (!hin || indent(line) == dcol)) {
        flush(); hin = 1; hline = NR; dcol = indent(line)
        match(line, /^[ ]*-[ ]+/); kcol = RLENGTH
        line = substr(line, kcol + 1)
      } else {
        if (!hin || indent(line) != kcol) next
        line = trim(line)
      }
      if (line ~ /^name:/) { sub(/^name:/, "", line); hname = unq(line) }
      else if (line ~ /^repo:/) { sub(/^repo:/, "", line); hrepo = unq(line) }
      else if (line ~ /^version:/) { sub(/^version:/, "", line); hver = unq(line); hvline = NR }
      next
    }
    END { flush() }
  ' "$1"
}

# bundle_records <file> — B<TAB>line<TAB>key<TAB>value<TAB>group per allowlisted key on a CRD.
bundle_records() {
  case "$1" in
    *.json)
      awk -v keys="$BUNDLE_KEYS" '
        BEGIN { n = split(keys, K, " ") }
        /"kind"[ \t]*:[ \t]*"CustomResourceDefinition"/ { crd = 1 }
        group == "" && /"group"[ \t]*:[ \t]*"/ {
          v = $0; sub(/.*"group"[ \t]*:[ \t]*"/, "", v); sub(/".*/, "", v); group = v
        }
        {
          for (i = 1; i <= n; i++) {
            k = K[i]; p = index($0, "\"" k "\"")
            if (p == 0) continue
            v = substr($0, p + length(k) + 2)
            if (v !~ /^[ \t]*:[ \t]*"/) continue
            sub(/^[ \t]*:[ \t]*"/, "", v); sub(/".*/, "", v)
            nb++; bl[nb] = NR; bk[nb] = k; bv[nb] = v
          }
        }
        END { if (crd) for (i = 1; i <= nb; i++) printf "B\t%d\t%s\t%s\t%s\n", bl[i], bk[i], (bv[i] == "" ? "-" : bv[i]), (group == "" ? "-" : group) }
      ' "$1"
      ;;
    *)
      awk -v keys="$BUNDLE_KEYS" '
        function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
        function unq(s) {
          s = trim(s)
          if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
          return s
        }
        function flush() {
          if (kind == "CustomResourceDefinition")
            for (i = 1; i <= nb; i++) printf "B\t%d\t%s\t%s\t%s\n", bl[i], bk[i], (bv[i] == "" ? "-" : bv[i]), (group == "" ? "-" : group)
          nb = 0; kind = ""; group = ""; top = ""; child = ""; cind = -1; gind = -1
        }
        BEGIN { n = split(keys, K, " "); for (i = 1; i <= n; i++) allow[K[i]] = 1; cind = -1; gind = -1 }
        /^---/ { flush(); next }
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        {
          line = $0; sub(/[ \t]+#.*$/, "", line)
          match(line, /^[ ]*/); ind = RLENGTH
          body = substr(line, ind + 1)
          p = index(body, ":")
          k = (p > 0 ? unq(substr(body, 1, p - 1)) : "")
          v = (p > 0 ? unq(substr(body, p + 1)) : "")
        }
        ind == 0 {
          top = k; child = ""; cind = -1; gind = -1
          if (k == "kind") kind = v
          next
        }
        top != "spec" && top != "metadata" { next }
        cind == -1 { cind = ind }
        ind == cind {
          child = k; gind = -1
          if (top == "spec" && k == "group") group = v
          next
        }
        ind > cind && top == "metadata" && (child == "annotations" || child == "labels") {
          if (gind == -1) gind = ind
          if (ind == gind && (k in allow)) { nb++; bl[nb] = NR; bk[nb] = k; bv[nb] = v }
        }
        END { flush() }
      ' "$1"
      ;;
  esac
}

scan_file() { # rel
  local rel="$1" typ ln key val group recs
  seen "f:$rel" && return 0
  recs="$(bundle_records "$ROOT/$rel")"
  while IFS="$TAB" read -r typ ln key val group; do
    [ "$typ" = "B" ] || continue
    emit_pin bundle-annotation "$val" "$rel:$ln" "group=$group key=$key"
  done <<< "$recs"
}

scan_dir_manifests() { # rel — argo's directory source: the directory's own manifests, not recursive
  local rel="$1" f frel files
  files="$(find -H "$ROOT/$rel" -maxdepth 1 \( -type f -o -type l \) \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) | sort)"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    frel="$(join "$rel" "$(basename "$f")")"
    if [ -L "$f" ] && [ ! -e "$f" ]; then
      emit_skip "$frel:0" "$(basename "$f")" missing
    elif ! inside_root "$f"; then
      emit_skip "$frel:0" "$(basename "$f")" escapes-root
    elif [ ! -f "$f" ]; then
      emit_skip "$frel:0" "$(basename "$f")" missing
    else
      scan_file "$frel"
    fi
  done <<< "$files"
}

walk() { # rel depth
  local rel="$1" depth="$2" kfile="" name typ ln f3 f4 f5 target loc recs
  seen "d:$rel" && return 0
  for name in kustomization.yaml kustomization.yml Kustomization; do
    if [ -f "$ROOT/$rel/$name" ]; then
      kfile="$(join "$rel" "$name")"
      break
    fi
  done
  if [ -z "$kfile" ]; then
    scan_dir_manifests "$rel"
    return 0
  fi
  if ! inside_root "$ROOT/$kfile"; then
    emit_skip "$kfile:0" "$name" escapes-root
    return 0
  fi
  recs="$(kustomization_records "$ROOT/$kfile")"
  while IFS="$TAB" read -r typ ln f3 f4 f5; do
    loc="$kfile:$ln"
    case "$typ" in
      H)
        emit_pin helm-chart "$f3" "$loc" "name=$f4 repo=$f5"
        ;;
      E)
        if is_remote "$f4"; then
          emit_remote "$f4" "$loc"
          continue
        fi
        case "$f4" in
          /*)
            emit_skip "$loc" "$f4" escapes-root
            continue
            ;;
        esac
        target="$(normpath "$(join "$rel" "$f4")")"
        case "$target" in
          .. | ../*)
            emit_skip "$loc" "$f4" escapes-root
            continue
            ;;
        esac
        if [ ! -e "$ROOT/$target" ]; then
          emit_skip "$loc" "$f4" missing
          continue
        fi
        if ! inside_root "$ROOT/$target"; then
          emit_skip "$loc" "$f4" escapes-root
          continue
        fi
        if [ -d "$ROOT/$target" ]; then
          if [ "$depth" -ge "$MAX_DEPTH" ]; then
            emit_skip "$loc" "$f4" depth
            continue
          fi
          walk "$target" $((depth + 1))
        else
          scan_file "$target"
        fi
        ;;
    esac
  done <<< "$recs"
}

APP_REL="$(normpath "${APP_ARG:-.}")"
case "$APP_REL" in
  .. | ../* | /*)
    echo "kustomize-pins: app path escapes the repo root: $APP_ARG" >&2
    exit 2
    ;;
esac
if [ ! -d "$ROOT/$APP_REL" ] || ! inside_root "$ROOT/$APP_REL"; then
  echo "kustomize-pins: app path not found under the repo root: ${APP_ARG:-.}" >&2
  exit 2
fi

if [ -n "$TARGET_REV" ] && [ "$TARGET_REV" != "HEAD" ] &&
  ! grep -Eq '^[0-9a-fA-F]{40}$' <<<"$TARGET_REV"; then
  emit_pin target-revision "$TARGET_REV" "Application:spec.source.targetRevision" "path=$APP_REL"
fi

walk "$APP_REL" 0

echo "PINS_COUNT=$PINS"
if [ "$SKIPS" -gt 0 ]; then
  exit 3
fi
exit 0
