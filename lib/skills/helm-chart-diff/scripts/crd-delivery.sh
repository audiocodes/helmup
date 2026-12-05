#!/usr/bin/env bash
# crd-delivery.sh — list every CRD file two chart trees differ on, labelled by Helm delivery path.
# Usage: bash crd-delivery.sh <extracted-chart-dir> <deployed-chart-dir>   (row format: SKILL.md)
# Portability: macOS /bin/bash 3.2 and BSD userland. Exit 0 always, like image-diff.sh.
# Writes no file: archives are streamed, and no here-docs (bash 3.2 backs them with a temp file).

set -euo pipefail

NEW_DIR="${1:-}"
OLD_DIR="${2:-}"
TAB=$(printf '\t')
NL='
'

warn() {
  echo "crd-delivery: $*" >&2
}

# Streams a source: a tree file's path, or <archive><TAB><member> read from the archive in memory.
emit() {
  case "$1" in
    *"$TAB"*) tar -xzOf "${1%%"$TAB"*}" -- "${1#*"$TAB"}" 2>/dev/null ;;
    *) cat -- "$1" 2>/dev/null ;;
  esac
}

# Helm loads only these extensions from crds/.
is_manifest() {
  case "$1" in
    *.yaml|*.yml|*.json) return 0 ;;
  esac
  return 1
}

# Prints crds-dir, templates or none; charts/<sub>/ prefixes are peeled so subcharts classify too.
path_class() {
  local rest="$1"
  while :; do
    case "$rest" in
      crds/*) echo "crds-dir"; return 0 ;;
      templates/*) echo "templates"; return 0 ;;
      charts/*/*)
        rest="${rest#charts/}"
        rest="${rest#*/}"
        ;;
      *) echo "none"; return 0 ;;
    esac
  done
}

# Prints the root object's kind when it is a literal string; a nested kind never answers.
json_root_kind() {
  # Records split on quotes, never a per-char substr loop: that is quadratic on a minified file.
  emit "$1" | LC_ALL=C awk '
    BEGIN { RS = "\"" }
    instr {
      if (want) s = s $0
      if (match($0, /\\+$/) && RLENGTH % 2 == 1) { if (want) s = s "\""; esc = 1; next }
      instr = 0
      if (want) { print s; exit }
      key = (depth == 1 && !esc && $0 == "kind")
      next
    }
    {
      if (key) {
        if ($0 ~ /^[[:space:]]*:[[:space:]]*$/) want = 1
        else if ($0 ~ /^[[:space:]]*:/) exit
        key = 0
      }
      t = $0
      depth += gsub(/[{[]/, "", t)
      depth -= gsub(/[]}]/, "", t)
      instr = 1; s = ""; esc = 0
    }
  ' 2>/dev/null || true
}

# Literal column-0 kind: decides; indented is a block scalar. No literal kind: falls back to path.
is_crd_file() {
  local f="$1" rel="$2" k
  case "$rel" in
    *.json)
      k=$(json_root_kind "$f")
      if [ -n "$k" ]; then
        [ "$k" = "CustomResourceDefinition" ]
        return
      fi
      ;;
  esac
  # No grep -q on a stream: its early exit SIGPIPEs tar, and pipefail reads that as no match.
  if [ -n "$(emit "$f" | grep -E '^kind:' | grep -Fv '{{')" ]; then
    [ -n "$(emit "$f" | grep -E "^kind:[[:space:]]*[\"']?CustomResourceDefinition[\"']?([[:space:]]+#.*)?[[:space:]]*$")" ]
    return
  fi
  case "$rel" in
    templates/crds/*|templates/*/crds/*|*/templates/crds/*|*/templates/*/crds/*) return 0 ;;
  esac
  return 1
}

# Prints "<rel><TAB><source>" when rel is a CRD file; the source is what emit reads.
crd_entry() {
  local rel="$1" src="$2" cls
  is_manifest "$rel" || return 0
  cls=$(path_class "$rel")
  case "$cls:${rel##*/}" in
    templates:_*) return 0 ;;
  esac
  case "$cls" in
    crds-dir) printf '%s\t%s\n' "$rel" "$src" ;;
    templates)
      # A tree file this user cannot read is listed, so the comparison warns instead of missing it.
      case "$src" in
        *"$TAB"*) ;;
        *) if [ ! -r "$src" ]; then printf '%s\t%s\n' "$rel" "$src"; return 0; fi ;;
      esac
      if is_crd_file "$src" "$rel"; then
        printf '%s\t%s\n' "$rel" "$src"
      fi
      ;;
  esac
}

# 0 when $1 is a chart's own charts/ dir: charts, charts/<sub>/charts, and so on down.
is_charts_dir() {
  local rest="$1"
  while :; do
    case "$rest" in
      charts) return 0 ;;
      charts/*/*)
        rest="${rest#charts/}"
        rest="${rest#*/}"
        ;;
      *) return 1 ;;
    esac
  done
}

# Prints archive member $1 without its "." components, so a/./b pairs with a/b.
norm_dots() {
  local p="$1"
  while :; do
    case "$p" in
      ./*) p="${p#./}" ;;
      */./*) p="${p%%/./*}/${p#*/./}" ;;
      */.) p="${p%/.}" ;;
      *) break ;;
    esac
  done
  printf '%s' "$p"
}

# Prints "<TAB>$1/<top>/" per top dir in listing $2, unless an unpacked $3/<top> wins that path.
skip_tops() {
  local top
  while IFS= read -r top; do
    case "$top" in
      ''|.|..) continue ;;
    esac
    if [ -n "$3" ] && [ -d "${3}/${top}" ]; then
      continue
    fi
    printf '\t%s\n' "${1}/${top}/"
  done < <(printf '%s\n' "$2" | sed -e 's|^/*||' -e 's|^\(\./\)*||' | cut -d/ -f1 | sort -u)
}

# Prints the top dir helm's <name>-<version>.tgz naming implies for archive path $1.
archive_top() {
  local b="${1##*/}" t
  b="${b%.tgz}"
  t=$(printf '%s' "$b" | sed -E 's/-v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]*)?$//')
  if [ "$t" = "$b" ]; then
    t="${b%-[0-9]*}"
    [ "$t" != "$b" ] || t="${b%-v[0-9]*}"
  fi
  printf '%s' "$t"
}

# Lists archive $2's CRDs (at rel $1 of tree $3) under the charts/<top>/ path it unpacks to.
archive_entries() {
  local rel="$1" a="$2" side="$3" dir="${1%/*}" names types why="" m mrel skips inner seen="$NL" p also=""
  names=$(tar -tzf "$a" 2>/dev/null) || names=""
  if [ -z "$names" ]; then
    skips=$(skip_tops "$dir" "$(archive_top "$rel")" "")
    if [ -n "$skips" ]; then
      printf '%s\n' "$skips"
      warn "cannot read ${side} ${rel}: CRDs under ${skips#"$TAB"}, the path its name implies, are not compared on either side; rows under any other path it holds may not be real changes"
    else
      warn "cannot read ${side} ${rel}: CRDs inside it are not compared, and the CRD comparison under ${dir}/ is incomplete"
    fi
    return 0
  fi
  types=$(tar -tzvf "$a" 2>/dev/null | cut -c1 | tr -d 'd\n-') || types="?"
  if [ -n "$types" ]; then
    why="a link or special entry"
  fi
  case "${NL}${names}${NL}" in
    *"${NL}/"*|*"${NL}../"*|*"/../"*|*"/..${NL}"*|*"${NL}..${NL}"*) why="an absolute or .. entry" ;;
  esac
  # bsdtar matches member operands as globs, so [x].yaml would stream x.yaml instead.
  while [ -z "$why" ] && IFS= read -r m; do
    case "$m" in
      *'*'*|*'?'*|*'['*|*'\'*) ;;
      *) continue ;;
    esac
    mrel="${dir}/$(norm_dots "$m")"
    if is_manifest "$mrel" && [ "$(path_class "$mrel")" != "none" ]; then
      why="a manifest name tar reads as a pattern"
    fi
  done < <(printf '%s\n' "$names")
  # tar -xzOf streams every member a name matches, so a repeated path reads as one joined file.
  while [ -z "$why" ] && IFS= read -r m; do
    case "$m" in
      ''|*/) continue ;;
    esac
    mrel="${dir}/$(norm_dots "$m")"
    case "$seen" in
      *"${NL}${mrel}${NL}"*)
        if is_manifest "$mrel" && [ "$(path_class "$mrel")" != "none" ]; then
          why="a manifest path that occurs twice"
        fi
        ;;
    esac
    seen="${seen}${mrel}${NL}"
  done < <(printf '%s\n' "$names")
  if [ -n "$why" ]; then
    skips=$(skip_tops "$dir" "$names" "")
    [ -n "$skips" ] || skips=$(skip_tops "$dir" "$(archive_top "$rel")" "")
    if [ -n "$skips" ]; then
      printf '%s\n' "$skips"
      while IFS= read -r p; do
        if [ -d "${a%/"$rel"}/${p#"$TAB"}" ]; then
          also=", except paths an unpacked copy in the same tree holds"
        fi
      done < <(printf '%s\n' "$skips")
      warn "${side} ${rel} has ${why} and is not read: CRDs under $(printf '%s\n' "$skips" | tr -d '\t' | tr '\n' ' ')are not compared on either side${also}"
    else
      warn "${side} ${rel} has ${why} and is not read: CRDs inside it are not compared, and the CRD comparison under ${dir}/ is incomplete"
    fi
    return 0
  fi
  while IFS= read -r m; do
    case "$m" in
      ''|*/) continue ;;
    esac
    mrel="${dir}/$(norm_dots "$m")"
    case "$mrel" in
      *.tgz)
        if is_charts_dir "${mrel%/*}"; then
          warn "${side} ${rel} holds ${m#./}, an archive inside an archive: CRDs inside it are not compared"
          inner=$(emit "${a}${TAB}${m}" | tar -tzf - 2>/dev/null) || inner=""
          [ -n "$inner" ] || inner=$(archive_top "$mrel")
          skip_tops "${mrel%/*}" "$inner" ""
        fi
        continue
        ;;
    esac
    # An earlier source holds this path, CRD or not, so this copy is not read.
    case "$claimed" in
      *"${NL}${mrel}${NL}"*)
        if [ -n "$(crd_entry "$mrel" "${a}${TAB}${m}")" ]; then
          warn "${side} ${mrel} also comes from ${rel}: only its first source is compared"
        fi
        continue
        ;;
    esac
    if is_manifest "$mrel"; then claimed="${claimed}${mrel}${NL}"; fi
    crd_entry "$mrel" "${a}${TAB}${m}"
  done < <(printf '%s\n' "$names")
}

# Prints the tree's CRD entries, then "<TAB><prefix>" for each subchart path it could not read.
list_crds() {
  local root="$1" side="$2" rel archives="" claimed="$NL" ferr skips
  [ -n "$root" ] || return 0
  # find names each dir it cannot open, or link loop, as ./<path>; nothing under it is compared.
  ferr=$(cd "$root" && LC_ALL=C find -L . -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' -o -name '*.tgz' \) 2>&1 >/dev/null) || true
  if [ -n "$ferr" ]; then
    skips=$(printf '%s\n' "$ferr" | grep -o "\./[^ '\":]*" | sed -e 's|^\./||' -e 's|$|/|' | sort -u) || skips=""
    if [ -n "$skips" ]; then
      printf '%s\n' "$skips" | sed "s/^/${TAB}/"
      warn "cannot list all of the ${side} tree: CRDs under $(printf '%s\n' "$skips" | tr '\n' ' ')are not compared on either side"
    else
      warn "cannot list all of the ${side} tree: the CRD comparison is incomplete"
    fi
  fi
  while IFS= read -r rel; do
    case "$rel" in
      *.tgz)
        if is_charts_dir "${rel%/*}"; then
          archives="${archives}${rel}${NL}"
        fi
        ;;
      *)
        if is_manifest "$rel"; then claimed="${claimed}${rel}${NL}"; fi
        crd_entry "$rel" "${root}/${rel}"
        ;;
    esac
  # -L: helm's loader follows symlinked dirs such as charts/, so the inventory must too.
  done < <( (cd "$root" && find -L . -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' -o -name '*.tgz' \) 2>/dev/null) | sed 's|^\./||' | sort)
  # Archives go second and add to claimed, so an unpacked charts/<dir>/ wins a path both carry.
  while IFS= read -r rel; do
    archive_entries "$rel" "${root}/${rel}" "$side"
  done < <(printf '%s' "$archives")
}

# 0 when rel $2 sits under one of the subchart prefixes in $1 that its tree could not read.
under_skip() {
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$2" in
      "$p"*) return 0 ;;
    esac
  done < <(printf '%s\n' "$1")
  return 1
}

# Prints the source list $1 holds for rel $2; fails when rel is not listed.
list_src() {
  local rest="${NL}$1"
  case "$rest" in
    *"${NL}$2${TAB}"*) ;;
    *) return 1 ;;
  esac
  rest="${rest#*"${NL}$2${TAB}"}"
  printf '%s\n' "${rest%%"$NL"*}"
}

# Prints root metadata.annotations[$2] when it is a literal string; nested or escaped never answers.
json_annotation() {
  emit "$1" | LC_ALL=C awk -v want="$2" '
    BEGIN { RS = "\"" }
    instr {
      s = s $0
      if (match($0, /\\+$/) && RLENGTH % 2 == 1) { s = s "\""; esc = 1; next }
      instr = 0
      if (grab) { print s; exit }
      last = esc ? "" : s; havestr = 1
      next
    }
    {
      if (havestr && $0 ~ /^[[:space:]]*:/) {
        key[depth] = last
        if (depth == 3 && last == want && key[1] == "metadata" && key[2] == "annotations" \
            && type[1] == "{" && type[2] == "{" && type[3] == "{" \
            && $0 ~ /^[[:space:]]*:[[:space:]]*$/) grab = 1
      }
      havestr = 0
      if ($0 ~ /[][{}]/) {
        n = length($0)
        for (i = 1; i <= n; i++) {
          c = substr($0, i, 1)
          if (c == "{" || c == "[") { depth++; type[depth] = c; key[depth] = "" }
          else if (c == "}" || c == "]") depth--
        }
      }
      instr = 1; s = ""; esc = 0
    }
  ' 2>/dev/null || true
}

# YAML: only a key line directly under top-level metadata.annotations, never a comment or scalar.
yaml_annotation() {
  emit "$1" | awk -v q="[\"']?" -v sq="'" -v k="$2" -v lit="$3" '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function qread(s,   c, d, out) {
      d = substr(s, P, 1); P++; out = ""
      while (P <= length(s)) {
        c = substr(s, P, 1)
        if (d == "\"" && c == "\\") { out = out substr(s, P + 1, 1); P += 2; continue }
        if (c == d) {
          if (d == sq && substr(s, P + 1, 1) == sq) { out = out sq; P += 2; continue }
          P++; QOK = 1; return out
        }
        out = out c; P++
      }
      QOK = 0; return out
    }
    function skipsp(s) { while (P <= length(s) && substr(s, P, 1) ~ /[ \t]/) P++ }
    # A # after a space or tab starts a comment that sigs.k8s.io/yaml drops to end of line.
    function cmt(s) { return substr(s, P, 1) == "#" && P > 1 && substr(s, P - 1, 1) ~ /[ \t]/ }
    function skipnest(s,   c, n) {
      n = 0
      while (P <= length(s)) {
        c = substr(s, P, 1)
        if (c == "\"" || c == sq) { qread(s); if (!QOK) return 0; continue }
        if (cmt(s)) return 0
        if (c == "{" || c == "[") n++
        else if (c == "}" || c == "]") { n--; if (n == 0) { P++; return 1 } }
        P++
      }
      return 0
    }
    # Keys are read as tokens at mapping depth 1, so a quoted value can never pose as a key.
    function flow(s,   c, key, val, e) {
      P = index(s, "{") + 1
      while (1) {
        skipsp(s); c = substr(s, P, 1)
        if (c == "}" || c == "" || c == "#") return 0
        if (c == "\"" || c == sq) { key = qread(s); if (!QOK) return 0 }
        else { key = ""; while (P <= length(s) && substr(s, P, 1) !~ /[:,}]/ && !cmt(s)) { key = key substr(s, P, 1); P++ }
               sub(/[ \t]+$/, "", key) }
        skipsp(s); val = ""
        if (substr(s, P, 1) == "#") return 0
        if (substr(s, P, 1) == ":") {
          P++; skipsp(s); c = substr(s, P, 1)
          if (c == "#") return 0
          if (c == "\"" || c == sq) { val = qread(s); if (!QOK) return 0 }
          else if (substr(s, P, 2) == "{{") {
            e = index(substr(s, P), "}}"); if (!e) return 0
            val = substr(s, P, e + 1); P += e + 1
          } else if (c == "{" || c == "[") { if (!skipnest(s)) return 0; val = "" }
          else { while (P <= length(s) && substr(s, P, 1) !~ /[,}]/ && !cmt(s)) { val = val substr(s, P, 1); P++ }
                 sub(/[ \t]+$/, "", val) }
          skipsp(s)
        }
        c = substr(s, P, 1)
        if (c != "," && c != "}") return 0
        if (key == lit) { FV = val; return 1 }
        if (c == "}") return 0
        P++
      }
    }
    function unq(v) {
      sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+#.*$/, "", v); sub(/[[:space:]]+$/, "", v)
      if (v ~ /^".*"$/ || v ~ ("^" sq ".*" sq "$")) v = substr(v, 2, length(v) - 2)
      return v
    }
    /^---/ { inmeta = 0; inann = 0; next }
    /^metadata:[[:space:]]*$/ { inmeta = 1; inann = 0; next }
    inmeta && /^[^[:space:]#{]/ { inmeta = 0; inann = 0 }
    !inmeta { next }
    /^[[:space:]]*(#.*)?$/ || /^[[:space:]]*[{][{]/ { next }
    inann && indent($0) <= aind { inann = 0 }
    inann && kind < 0 { kind = indent($0) }
    inann && indent($0) == kind && match($0, "^ +" q k q ":") { print unq(substr($0, RSTART + RLENGTH)); exit }
    !inann && /^ +annotations: *[{]/ { if (flow($0)) print FV; exit }
    !inann && /^ +annotations: *$/ { inann = 1; aind = indent($0); kind = -1 }
  ' 2>/dev/null || true
}

# $2 is the literal annotation key; block YAML matches it as a regex with the dots escaped.
annotation_value() {
  case "$1" in
    *.json) json_annotation "$1" "$2" ;;
    *) yaml_annotation "$1" "$(printf '%s' "$2" | sed 's/[.]/[.]/g')" "$2" ;;
  esac
}

# Must not match helm.sh/hook-weight or helm.sh/hook-delete-policy.
hook_value() {
  annotation_value "$1" "helm.sh/hook"
}

spec_group() {
  local g
  g=$(emit "$1" | awk '/^spec:/ { inspec = 1; next }
           inspec && /^[^[:space:]#]/ { inspec = 0 }
           inspec && /^[[:space:]]+group:/ { print; exit }' 2>/dev/null \
    | sed -e 's/^[[:space:]]*group:[[:space:]]*//' -e 's/[[:space:]]*$//' \
          -e "s/^[\"']//" -e "s/[\"']\$//" || true)
  case "$g" in
    *'{{'*) echo "" ;;
    *) echo "$g" ;;
  esac
}

has_keep_policy() {
  [ "$(annotation_value "$1" "helm.sh/resource-policy")" = "keep" ]
}

if [ -z "$NEW_DIR" ] || [ ! -d "$NEW_DIR" ]; then
  warn "extracted chart dir not found: '${NEW_DIR}' — treating it as empty"
  NEW_DIR=""
fi
if [ -z "$OLD_DIR" ] || [ ! -d "$OLD_DIR" ]; then
  warn "deployed chart dir not found: '${OLD_DIR}' — treating it as empty"
  OLD_DIR=""
fi
# A dir that exists but cannot be listed is not an empty tree, so no row would be real.
for d in "$NEW_DIR" "$OLD_DIR"; do
  if [ -n "$d" ] && ! (cd "$d" && ls -a >/dev/null) 2>/dev/null; then
    warn "cannot list chart dir '${d}': no CRD is compared"
    exit 0
  fi
done

NEW_RAW=$(list_crds "$NEW_DIR" extracted)
OLD_RAW=$(list_crds "$OLD_DIR" deployed)
NEW_SKIP=$(printf '%s\n' "$NEW_RAW" | sed -n "s/^${TAB}//p")
OLD_SKIP=$(printf '%s\n' "$OLD_RAW" | sed -n "s/^${TAB}//p")
NEW_LIST=$(printf '%s\n' "$NEW_RAW" | sed "/^${TAB}/d")
OLD_LIST=$(printf '%s\n' "$OLD_RAW" | sed "/^${TAB}/d")
ALL=$(printf '%s\n%s\n' "$NEW_LIST" "$OLD_LIST" | sed '/^$/d' | cut -f1 | sort -u)

ROWS=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  in_new="no"
  in_old="no"
  if new_src=$(list_src "$NEW_LIST" "$rel"); then in_new="yes"; fi
  if old_src=$(list_src "$OLD_LIST" "$rel"); then in_old="yes"; fi

  if [ "$in_new" = "yes" ] && [ "$in_old" = "yes" ]; then
    # cmp cannot see a failed read inside <(), and two empty streams compare equal.
    if ! emit "$new_src" >/dev/null || ! emit "$old_src" >/dev/null; then
      warn "${rel} cannot be read in one tree or both: it is not compared"
      continue
    fi
    if cmp -s <(emit "$new_src") <(emit "$old_src"); then
      continue
    fi
    change="changed"
    src="$new_src"
  elif [ "$in_new" = "yes" ]; then
    # A subchart the other tree could not read is no evidence of an addition or a removal.
    # An unpacked file at that path was read; only paths a refused archive alone holds skip.
    if under_skip "$OLD_SKIP" "$rel" && [ ! -f "${OLD_DIR}/${rel}" ]; then continue; fi
    if ! emit "$new_src" >/dev/null; then
      warn "${rel} cannot be read in the extracted tree: it is not compared"
      continue
    fi
    change="added"
    src="$new_src"
  else
    if under_skip "$NEW_SKIP" "$rel" && [ ! -f "${NEW_DIR}/${rel}" ]; then continue; fi
    if ! emit "$old_src" >/dev/null; then
      warn "${rel} cannot be read in the deployed tree: it is not compared"
      continue
    fi
    change="removed"
    src="$old_src"
  fi

  keep=""
  if [ "$(path_class "$rel")" = "crds-dir" ]; then
    delivery="crds-dir"
    applies="no"
  else
    hook=$(hook_value "$src")
    if [ -n "$hook" ]; then
      delivery="hook"
      case "$hook" in
        *'{{'*) applies="unknown" ;;
        *pre-upgrade*|*post-upgrade*) applies="yes" ;;
        *) applies="no" ;;
      esac
    else
      delivery="template"
      applies="yes"
      if [ "$change" = "removed" ]; then
        if has_keep_policy "$src"; then keep="true"; else keep="false"; fi
      fi
    fi
  fi

  group=$(spec_group "$src")
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$rel" "$change" "$delivery" "$applies" "$group" "$keep"
  ROWS=$((ROWS + 1))
done < <(printf '%s\n' "$ALL")

warn "${ROWS} CRD file(s) differ"
exit 0
