#!/usr/bin/env bash
# values-diff.sh — compare a chart's default values between two versions, and check a wrapper's
# override files against them. Read-only; writes nothing outside a private temp dir.
#
# Usage:
#   values-diff.sh --old <old values.yaml> --new <new values.yaml>
#                  [--prefix <subchart key>] [--user <values file>]... [--paths <file>]
#
#   --old / --new   the UPSTREAM chart's values.yaml at the current and the target version
#   --prefix        the key the wrapper nests the subchart under (usually the dependency name,
#                   or its alias). User paths outside it are ignored; inside it, it is stripped.
#   --user          a wrapper values file to check (repeatable)
#   --paths FILE    print the flattened "path<TAB>type<TAB>value" lines of FILE and exit.
#                   FILE may be a pipe, e.g. --paths <(helm get values REL -o yaml)
#   --redact        with --paths: replace the value of any key that looks like a credential
#                   (password, secret, token, key, cert, credential, auth) with <redacted>
#   --lines FILE    print "path<TAB>line" for every key of FILE (the line the key is on) and exit
#
# Output sections (each list is complete; each count line counts the list above it):
#   USER_KEYS_REMOVED   a key you set that the OLD defaults had and the NEW defaults do not
#                       — renamed or removed upstream: the main breaking-change signal
#   USER_KEYS_RETYPED   a key you set whose shape changed (e.g. scalar -> map)
#   USER_KEYS_DEPRECATED a key you set that the NEW defaults still define but document as
#                       deprecated (a "deprecated" note in the comment just above it)
#   USER_KEYS_NOT_IN_DEFAULTS a key you set that neither values.yaml defines and no free-form
#                       parent (an empty {} / [] default) explains — often a commented-out
#                       option or a schema-only key; sometimes a typo or a dead key
#   USER_IMAGE_TAGS     every *.tag you pin, with its value — candidates to bump
#   USER_TAGS_DEFAULT_MOVED a *.tag you pin to a non-empty value whose default moved and differs
#                       from your pin, as "path: <old> -> <new>    pinned <yours>    (<file>)"
#   DEFAULTS_REMOVED    default keys gone in the new version
#   DEFAULTS_RETYPED    default keys whose shape changed
#   DEFAULTS_ADDED      default keys new in the new version (new features / new knobs)
#   DEFAULTS_CHANGED    default keys whose value moved and that no --user file overrides, so the
#                       wrapper inherits the new value; "[boolean flip]" marks a change of truth
#                       value (true <-> false, or "false" -> false: a quoted word is a string);
#                       quotes alone are not a change except around true/false/null;
#                       "(set in: f)" names the --user files that do set it when others do not;
#                       a list is one row (helm replaces lists whole), and a key written with no
#                       value (null) is not compared, since it reads like a map here; a one-line
#                       {k: v} map in a --user file sets only the paths it spells out
#   NEW_OPTIONS         the top-most new defaults (an added key whose parent the OLD defaults
#                       had), as "F<n> <tier> <path> = <default>", numbered HIGH, MEDIUM, LOW, then
#                       by path: HIGH when a --user file sets a key under the parent (or writes a
#                       non-empty one-line {k: v} map there, at the parent or from a map above it),
#                       MEDIUM when a path segment is a reliability or security knob (resources,
#                       probes, podDisruptionBudget, securityContext, ...), else LOW; an option
#                       under a list item is never HIGH, a scalar list item is not listed (the
#                       list is a DEFAULTS_CHANGED row), a key written with no value is null, and
#                       an option a --user file sets, or sets a key under, is not listed (also
#                       when a one-line flow map above it, the --prefix root's too, spells it out)
#
# The YAML reader is a line-based block-YAML flattener: it understands nested maps, block lists,
# "- key: value" list items, block scalars (| and >) and flow-style {} / [] leaves. That covers
# Helm values files in practice. It does not evaluate anchors/aliases (an aliased key is still
# listed where it is written) and treats multi-line flow collections as a single leaf.
# Portability: macOS /bin/bash 3.2 + BSD userland. No declare -A, mapfile, grep -P, or \s.

set -euo pipefail

usage() { sed -n '2,51p' "$0" | sed 's/^# \{0,1\}//'; }

OLD=""; NEW=""; PREFIX=""; PATHS_ONLY=""; LINES_ONLY=""; REDACT=false
USERS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --old) OLD="$2"; shift 2 ;;
    --new) NEW="$2"; shift 2 ;;
    --prefix) PREFIX="$2"; shift 2 ;;
    --user) USERS="${USERS}${2}
"; shift 2 ;;
    --paths) PATHS_ONLY="$2"; shift 2 ;;
    --lines) LINES_ONLY="$2"; shift 2 ;;
    --redact) REDACT=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "values-diff.sh: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

# flatten FILE -> "path<TAB>type<TAB>value", type in map|list|scalar|emptymap|emptylist|block
# FLATTEN_ITEMS=1 adds a last field: the id of the innermost list item a line belongs to, 0 if none.
# FLATTEN_BLOCKS=1 adds a "path<TAB>blockline<TAB>text" row per content line of a block scalar,
# after one row holding its indicator (| or >, with any chomping or indent digit).
# FLATTEN_LINES=1 adds a last field to key and list-item rows: the line number of the key or item.
flatten() {
  awk -v items="${FLATTEN_ITEMS:-0}" -v blocks="${FLATTEN_BLOCKS:-0}" -v lines="${FLATTEN_LINES:-0}" '
  function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
  function notab(s) { gsub(/\t/, "^I", s); return s }  # a value must stay one tab-separated field
  function stripcomment(v,   out, i, c, q) {
    # drop a trailing " # comment" that is outside quotes
    q = ""; out = ""
    for (i = 1; i <= length(v); i++) {
      c = substr(v, i, 1)
      if (q == "" && (c == "\"" || c == "\x27")) q = c
      else if (q != "" && c == q) q = ""
      else if (q == "" && c == "#" && (i == 1 || substr(v, i - 1, 1) == " ")) break
      out = out c
    }
    return trim(out)
  }
  function unquote(k) {
    if (k ~ /^".*"$/ || k ~ /^\x27.*\x27$/) return substr(k, 2, length(k) - 2)
    return k
  }
  function path_at(n,   i, p) {
    p = ""
    for (i = 1; i <= n; i++) {
      if (name[i] == "[]") p = p "[]"
      else p = (p == "" ? name[i] : p "." name[i])
    }
    return p
  }
  function item_of(   i) {
    for (i = depth; i >= 1; i--) if (name[i] == "[]") return iid[i]
    return 0
  }
  function emit_item(line) { print line (items ? "\t" item_of() : "") (lines ? "\t" NR : "") }
  function pop_to(level) {          # keep entries whose level is < the given level
    while (depth > 0 && lvl[depth] >= level) depth--
  }
  function emit_key(level, key, val,   t) {
    pop_to(level)
    depth++; lvl[depth] = level; name[depth] = key
    val = stripcomment(val)
    if (val == "") t = "map"                     # refined to list when a "- " child follows
    else if (val ~ /^[|>][-+0-9]*$/) { t = "block"; blockind = level; inblock = 1; blanks = 0; blockpath = path_at(depth) }
    else if (val ~ /^\{[ ]*\}$/) t = "emptymap"
    else if (val ~ /^\[[ ]*\]$/) t = "emptylist"
    else t = "scalar"
    pending_path = path_at(depth); pending_type = t; pending_val = (t == "scalar" ? val : "")
    pending_item = item_of(); pending_line = NR
    pending_dep = dep; dep = 0
    flush_if_leaf(t)
    if (t == "block" && blocks) print blockpath "\tblockline\t" val "\t0" (items ? "\t0" : "")
  }
  function flush_if_leaf(t) {
    if (t != "map") { print pending_path "\t" t "\t" notab(pending_val) "\t" pending_dep (items ? "\t" pending_item : "") (lines ? "\t" pending_line : ""); pending_path = "" }
  }
  function flush_pending(kind) {
    if (pending_path != "") { print pending_path "\t" kind "\t\t" pending_dep (items ? "\t" pending_item : "") (lines ? "\t" pending_line : ""); pending_path = "" }
  }
  BEGIN { depth = 0; inblock = 0; blanks = 0; pending_path = ""; dep = 0; pending_dep = 0 }
  {
    sub(/\r$/, "")
    line = $0
    if (line ~ /^[ ]*$/) { if (inblock) blanks++; next }
    match(line, /^ */); ind = RLENGTH
    if (inblock) {
      if (ind * 2 > blockind) {
        if (blocks) {
          for (; blanks > 0; blanks--) print blockpath "\tblockline\t\t0" (items ? "\t0" : "")
          print blockpath "\tblockline\t" notab(line) "\t0" (items ? "\t0" : "")
        }
        blanks = 0; next
      }
      inblock = 0; blanks = 0
    }
    if (line ~ /^[ ]*#/) { if (tolower(line) ~ /deprecat/) dep = 1; next }
    if (line ~ /^(---|\.\.\.)/) { flush_pending("map"); depth = 0; next }
    body = substr(line, ind + 1)

    if (body ~ /^- / || body == "-") {
      # A list item. Its owner is the nearest key at a lower indent (or the same indent:
      # "key:\n- a" is valid YAML).
      level = ind * 2 + 1
      if (pending_path != "") { flush_pending("list") }
      pop_to(level)
      depth++; lvl[depth] = level; name[depth] = "[]"; iid[depth] = ++nitems
      rest = (body == "-") ? "" : substr(body, 3)
      rest = trim(rest)
      if (rest ~ /^("[^"]*"|\x27[^\x27]*\x27|[^ #:{}\[\],]+):( |$)/) {
        k = rest; sub(/: .*$/, "", k); sub(/:$/, "", k); v = substr(rest, length(k) + 2)
        emit_key((ind + 2) * 2, unquote(trim(k)), v)
      } else if (rest != "") {
        emit_item(path_at(depth) "\tscalar\t" notab(stripcomment(rest)) "\t0"); dep = 0
      }
      next
    }

    if (body ~ /^("[^"]*"|\x27[^\x27]*\x27|[^ #:{}\[\],][^:#]*):( |$)/) {
      k = body; sub(/: .*$/, "", k); sub(/:$/, "", k); v = substr(body, length(k) + 2)
      flush_pending("map")
      emit_key(ind * 2, unquote(trim(k)), v)
      next
    }
    # Continuation of a multi-line scalar or flow collection: not a key, nothing to record.
  }
  END { flush_pending("map") }
  ' "$1"
}

# redact_flat: FLATTEN_ITEMS=1 rows on stdin -> "path<TAB>type<TAB>value", credential values
# as <redacted>; one output line per input line, so the two can be pasted side by side.
redact_flat() {
  awk -F'\t' '
      function sensitive(s,   l) {
        l = tolower(s)
        return l ~ /(password|passwd|passphrase|pwd|secret|token|credential|auth|cert|private|apikey|api_key|accesskey|access_key|salt|jwt|bearer|dsn)/ \
            || l ~ /(^|[-_])key$/ || l == "key" \
            || s ~ /[A-Za-z0-9]Key$/ \
            || l ~ /(^|[-_.])pass$/ || s ~ /[A-Za-z0-9]Pass$/ \
            || l ~ /(signing|encryption|master|client|tls|ssl|ssh|private|license|session|hmac|gpg|pgp|sops|kms|root|admin|db|user|redis|mysql|postgres|smtp|ldap|mail|bind|keystore|truststore)[-_.]?(key|pass)$/ \
            || l ~ /(^|[-_])key[-_]?data$/ \
            || l ~ /conn(ection)?[-_]?str/ \
            || l ~ /(database|db|redis|mongo|mongodb|postgres|postgresql|mysql|mariadb|amqp|rabbitmq|kafka|broker|sql)[-_]?(url|uri)$/
      }
      # A one-line flow collection is one scalar to the flattener, so its keys are tested here.
      function flow_has_secret_key(v,   rest, k) {
        rest = v
        while (match(rest, /[{,][ ]*["\x27]?[A-Za-z0-9_.-]+["\x27]?[ ]*:/)) {
          k = substr(rest, RSTART + 1, RLENGTH - 2)
          gsub(/[ "\x27]/, "", k)
          if (sensitive(k)) return 1
          rest = substr(rest, RSTART + RLENGTH)
        }
        return 0
      }
      # A credential under any key: URL user:password@, a JWT, or name=value / --flag=value text.
      function credential_value(v) {
        return v ~ /[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\/@ ]*:[^\/@ ]*@/ \
            || v ~ /eyJ[A-Za-z0-9_-]+[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]*/ \
            || tolower(v) ~ /(password|passwd|passphrase|pwd|secret|token|apikey|api_key|access_key|credential)[a-z0-9_.-]*[ ]*[=:][ ]*[^ ]/ \
            || tolower(v) ~ /(^|[^a-z])(pass|auth|authorization)[ ]*[=:][ ]*[^ ]/ \
            || credential_flag(v, 1) || eq_flag(v)
      }
      # --flag=value with a credential flag name (--key=x, --signing-key=x; not --bypass=x).
      function eq_flag(v,   l, f) {
        l = tolower(v)
        while (match(l, /(^|[ "\x27])--?[a-z0-9_-]+=[^ ]/)) {
          f = substr(l, RSTART, RLENGTH - 2); sub(/^[ "\x27]/, "", f)
          if (f ~ /^--?([a-z0-9_-]*(password|passwd|passphrase|secret|token|apikey|api-key|api_key|credential|private[-_]?key)[a-z0-9_-]*|([a-z0-9_]+-)*(pass|auth|key)(-[a-z0-9_]+)*)$/) return 1
          l = substr(l, RSTART + RLENGTH)
        }
        return 0
      }
      # trailing=1: the flag and its value in one string (--password x); else a bare flag alone.
      function credential_flag(v, trailing,   l) {
        l = tolower(v)
        # A value may start with - (-Dash42); a next option (--verbose, -v) is not one.
        if (trailing) return l ~ /(^|[ "\x27])--?[a-z0-9_-]*(password|passwd|passphrase|secret|token|apikey|api-key|api_key|credential|auth|pass|key)[a-z0-9_-]*[ ]+([^ -]|-[^ a-z-]|-[a-z][^ ])/
        return l ~ /^--?[a-z0-9_-]*(password|passwd|passphrase|secret|token|apikey|api-key|api_key|credential|auth|pass|key)[a-z0-9_-]*$/
      }
      # A flow sequence of flags: a bare credential flag with an item after it, or --flag=value.
      function flow_has_credential_flag(v,   n, i, it, f) {
        gsub(/\[/, ",", v); gsub(/\]/, ",", v); gsub(/[{}]/, ",", v)
        n = split(v, it, ",")
        for (i = 1; i <= n; i++) {
          f = it[i]; gsub(/^[ "\x27]+|[ "\x27]+$/, "", f)
          if (credential_flag(f, 0) && i < n) return 1
          if (f ~ /^--?[A-Za-z0-9_-]+=/) { sub(/=.*/, "", f); if (credential_flag(f, 0)) return 1 }
        }
        return 0
      }
      {
        path[NR] = $1; type[NR] = $2; val[NR] = $3; item[NR] = $5
        if ($1 ~ /\[\][.]name$/ && $5 != 0) itemname[$5, substr($1, 1, length($1) - 4)] = $3
      }
      END {
        for (i = 1; i <= NR; i++) {
          v = val[i]
          last = path[i]; sub(/.*[.]/, "", last); sub(/\[\]$/, "", last)
          # A generic leaf (credentials.value, secret.data) is named by its ancestors.
          guarded = 0
          if (last ~ /^(value|values|data|stringdata|content|contents|raw|plain|plaintext|b64|base64)$/ || last ~ /^(stringData|plainText)$/) {
            np = split(path[i], seg, ".")
            for (s = 1; s < np; s++) { a = seg[s]; gsub(/\[\]/, "", a); if (sensitive(a)) guarded = 1 }
          }
          # args: [--password, s3cret] - a bare credential flag makes the next list item its value.
          pf = val[i - 1]; gsub(/^["\x27]|["\x27]$/, "", pf)
          if (i > 1 && path[i] == path[i - 1] && path[i] ~ /\[\]$/ && credential_flag(pf, 0)) guarded = 1
          if (v == "") {
          } else if (sensitive(last) || credential_value(v) || guarded) {
            v = "<redacted>"
          } else if (v ~ /^[[{]/) {
            if (sensitive(v) || flow_has_secret_key(v) || flow_has_credential_flag(v) || v ~ /(^|[{, ])["\x27]?value["\x27]?[ ]*:/) v = "<redacted>"
          } else if (path[i] ~ /\[\][.]value$/) {
            # An env-style list value is shown only when its own item has a plain "name".
            list = substr(path[i], 1, length(path[i]) - 5)
            nm = ((item[i], list) in itemname) ? itemname[item[i], list] : ""; gsub(/^["\x27]|["\x27]$/, "", nm)
            if (nm ~ /^[ ]*$/ || tolower(nm) ~ /^(null|~)$/ || nm ~ /^[[{&*!|>]/ || sensitive(nm)) v = "<redacted>"
          }
          print path[i] "\t" type[i] "\t" v
        }
      }'
}

if [ -n "$PATHS_ONLY" ]; then
  [ -r "$PATHS_ONLY" ] || { echo "values-diff.sh: cannot read: $PATHS_ONLY" >&2; exit 1; }
  if [ "$REDACT" = true ]; then
    FLATTEN_ITEMS=1 flatten "$PATHS_ONLY" | redact_flat
  else
    flatten "$PATHS_ONLY" | cut -f1-3
  fi
  exit 0
fi

if [ -n "$LINES_ONLY" ]; then
  [ -r "$LINES_ONLY" ] || { echo "values-diff.sh: cannot read: $LINES_ONLY" >&2; exit 1; }
  FLATTEN_LINES=1 flatten "$LINES_ONLY" | awk -F'\t' '{ print $1 "\t" $NF }'
  exit 0
fi

[ -n "$OLD" ] && [ -n "$NEW" ] || { usage >&2; exit 1; }
for f in "$OLD" "$NEW"; do [ -f "$f" ] || { echo "values-diff.sh: not a file: $f" >&2; exit 1; }; done

TMP=$(mktemp -d -t helmup-values.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

flatten "$OLD" | sort -u > "$TMP/old"
flatten "$NEW" | sort -u > "$TMP/new"
cut -f1 "$TMP/old" | sort -u > "$TMP/old.p"
cut -f1 "$TMP/new" | sort -u > "$TMP/new.p"
cut -f1,2 "$TMP/old" | sort -u > "$TMP/old.pt"
cut -f1,2 "$TMP/new" | sort -u > "$TMP/new.pt"

# Paths the NEW defaults document as deprecated (a "deprecated" note in the comment above them).
awk -F'\t' '$4 == "1" { print $1 }' "$TMP/new" | sort -u > "$TMP/new.dep"

# Paths whose default is an empty {} or [] (or a list): anything below them is free-form.
awk -F'\t' '$2 == "emptymap" || $2 == "emptylist" || $2 == "list" { print $1 }' "$TMP/old" "$TMP/new" | sort -u > "$TMP/free"

section() { # title file
  local n
  n=$(grep -c . "$2" || true)
  echo "--- $1 ($n) ---"
  if [ "$n" -gt 0 ]; then sed 's/^/  /' "$2"; else echo "  (none)"; fi
  echo ""
}

# Default-level differences.
comm -23 "$TMP/old.p" "$TMP/new.p" > "$TMP/def.removed"
comm -13 "$TMP/old.p" "$TMP/new.p" > "$TMP/def.added"
join -t "$(printf '\t')" "$TMP/old.pt" "$TMP/new.pt" | awk -F'\t' '$2 != $3 { print $1 ": " $2 " -> " $3 }' > "$TMP/def.retyped"

# User override files.
: > "$TMP/user"; : > "$TMP/user.srcs"
if [ -n "$USERS" ]; then
  printf '%s' "$USERS" | while IFS= read -r uf; do
    [ -z "$uf" ] && continue
    [ -f "$uf" ] || { echo "values-diff.sh: not a file: $uf" >&2; exit 1; }
    printf '%s\n' "$uf" >> "$TMP/user.srcs"
    flatten "$uf" | awk -F'\t' -v pre="$PREFIX" -v src="$uf" '
      {
        p = $1
        if (pre != "") {
          if (p != pre && index(p, pre ".") != 1 && index(p, pre "[]") != 1) next
          p = substr(p, length(pre) + 2)
          if (p == "") { if ($2 == "scalar" && $3 ~ /^\{/) print "." "\t" $2 "\t" $3 "\t" src; next }
        }
        print p "\t" $2 "\t" $3 "\t" src
      }'
  done >> "$TMP/user"
fi

: > "$TMP/u.removed"; : > "$TMP/u.retyped"; : > "$TMP/u.unknown"; : > "$TMP/u.tags"; : > "$TMP/u.dep"; : > "$TMP/u.tagsmoved"
if [ -s "$TMP/user" ]; then
  while IFS="$(printf '\t')" read -r p t v src; do
    [ "$p" = . ] && continue
    in_old=false; in_new=false
    grep -qxF "$p" "$TMP/old.p" && in_old=true
    grep -qxF "$p" "$TMP/new.p" && in_new=true
    case "$p" in
      *.tag|tag) [ "$t" = scalar ] && echo "$p = $v    ($src)" >> "$TMP/u.tags" ;;
    esac
    if [ "$in_old" = true ] && [ "$in_new" = false ]; then
      echo "$p    ($src)" >> "$TMP/u.removed"; continue
    fi
    if [ "$in_new" = true ]; then
      if grep -qxF "$p" "$TMP/new.dep"; then echo "$p    ($src)" >> "$TMP/u.dep"; fi
      nt=$(awk -F'\t' -v p="$p" '$1 == p { print $2; exit }' "$TMP/new")
      case "$t:$nt" in
        map:emptymap|emptymap:map|list:emptylist|emptylist:list|scalar:block|block:scalar|"$nt:$t") ;;
        *) [ "$t" != "$nt" ] && echo "$p: yours is $t, new default is $nt    ($src)" >> "$TMP/u.retyped" ;;
      esac
      continue
    fi
    [ "$in_old" = true ] && continue
    # Neither version defines it: explained by a free-form ancestor?
    free=false
    anc="$p"
    while :; do
      case "$anc" in
        *.*|*'[]'*) ;;
        *) break ;;
      esac
      case "$anc" in
        *'[]') anc="${anc%\[\]}" ;;
        *) anc="${anc%.*}" ;;
      esac
      [ -z "$anc" ] && break
      if grep -qxF "$anc" "$TMP/free"; then free=true; break; fi
    done
    [ "$free" = false ] && echo "$p    ($src)" >> "$TMP/u.unknown"
  done < "$TMP/user"
fi

# Defaults whose value moved: compared on raw values, shown through redact_flat.
cmp_rows() { # values.yaml out -> "path<TAB>type<TAB>raw<TAB>shown"
  FLATTEN_ITEMS=1 FLATTEN_BLOCKS=1 flatten "$1" > "$2.raw"
  redact_flat < "$2.raw" | cut -f3 | paste "$2.raw" - | cut -f1-3,6 > "$2"
}
cmp_rows "$OLD" "$TMP/old.cmp"
cmp_rows "$NEW" "$TMP/new.cmp"
awk -F'\t' '
  function norm(v,   q) {
    if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) {
      q = substr(v, 2, length(v) - 2)
      return (tolower(q) ~ /^(true|false|yes|no|on|off|null|~)$/) ? "\"" q "\"" : q
    }
    if (v == "~" || tolower(v) == "null") v = "null"
    return v
  }
  function boolish(v) { gsub(/"/, "", v); return tolower(v) ~ /^(true|false)$/ }
  function truthy(v) { return v ~ /^"/ || tolower(v) == "true" }
  function short(v) { return length(v) > 60 ? substr(v, 1, 57) "..." : v }
  function parent(a,   i) {
    if (a ~ /\[\]$/) return substr(a, 1, length(a) - 2)
    for (i = length(a); i > 0; i--) if (substr(a, i, 1) == ".") return substr(a, 1, i - 1)
    return ""
  }
  function strim(s) { gsub(/^ +| +$/, "", s); return s }
  # flowval(v, k): the raw value of key k at the top level of the one-line flow map v, else none.
  function flowval(v, k,   i, c, d, q, key, val, st) {
    d = 0; q = ""; key = ""; val = ""; st = 0
    for (i = 1; i <= length(v); i++) {
      c = substr(v, i, 1)
      if (q != "") {
        if (c == q) q = ""
        if (st) val = val c; else if (q != "" && d == 1) key = key c
        continue
      }
      if (c == "\"" || c == sq) { q = c; if (st) val = val c; continue }
      if (c == "{" || c == "[") { d++; if (d == 1) { st = 0; key = ""; val = "" } else if (st) val = val c; continue }
      if (c == "}" || c == "]") {
        d--
        if (d == 0) return (st && strim(key) == k) ? strim(val) : none
        if (st) val = val c
        continue
      }
      if (d == 1 && c == ",") { if (st && strim(key) == k) return strim(val); st = 0; key = ""; val = ""; continue }
      if (d == 1 && !st && c == ":") { st = 1; continue }
      if (st) val = val c; else if (d == 1) key = key c
    }
    return none
  }
  # flowsets(v, rel): the flow map v sets the dotted path rel below it (helm merges nested maps).
  function flowsets(v, rel,   k, rest, val, j) {
    while (1) {
      j = index(rel, "."); k = j ? substr(rel, 1, j - 1) : rel; rest = j ? substr(rel, j + 1) : ""
      val = flowval(v, k)
      if (val == none) return 0
      if (rest == "" || val !~ /^\{/) return 1
      v = val; rel = rest
    }
  }
  # A user file sets p, or replaces a list or scalar above it; helm merges maps, flow maps too.
  function sets(src, p,   a) {
    if ((src, p) in ut) return 1
    for (a = parent(p); a != ""; a = parent(a)) {
      if ((src, a) in ut) {
        if (ut[src, a] == "scalar" && uv[src, a] ~ /^\{/) return flowsets(uv[src, a], substr(p, length(a) + 2))
        if (ut[src, a] ~ /^(scalar|block|list|emptylist)$/) return 1
      }
    }
    if ((src, ".") in ut) return flowsets(uv[src, "."], p)
    return 0
  }
  BEGIN { sq = sprintf("%c", 39); none = sprintf("%c", 1) }
  FILENAME == ARGV[1] { if (!($0 in seen)) { seen[$0] = 1; srcs[++ns] = $0 }; next }
  FILENAME == ARGV[4] { ut[$4, $1] = $2; uv[$4, $1] = $3; next }
  {
    s = (FILENAME == ARGV[2]) ? "o" : "n"; p = $1; t = $2
    # helm replaces a list whole, so a list is compared as one value: everything under it, in order
    for (a = parent(p); a != ""; a = parent(a)) if ((s, a) in lt) sig[s, a] = sig[s, a] "\n" p "\t" t "\t" norm($3)
    if (t == "list" || t == "emptylist") { lt[s, p] = t; if (s == "n") lists[p] = 1; next }
    if (index(p, "[]")) next
    if (t == "blockline") { blk[s, p] = blk[s, p] "\n" $3; next }
    if (t != "scalar" && t != "block") next
    if (s == "n") path[p] = 1
    rows[s, p]++
    if (t == "block") { isblk[s, p] = 1; next }
    v = norm($3)
    if (rows[s, p] == 1) { one[s, p] = v; shown[s, p] = $4 }
  }
  function report(p, os, nw, flip,   i, cnt, list, base, b) {
    cnt = 0; list = ""; base = 0
    for (i = 1; i <= ns; i++) if (sets(srcs[i], p)) {
      cnt++; b = srcs[i]; sub(/.*\//, "", b); list = list (list == "" ? "" : ", ") b
      if (b == "values.yaml") base = 1
    }
    if (base || (ns > 0 && cnt == ns)) return
    print p ": " os " -> " nw flip (cnt ? "  (set in: " list ")" : "")
  }
  END {
    for (p in lists) {
      if (!(("o", p) in lt) || index(p, "[]") || sig["o", p] == sig["n", p]) continue
      report(p, lt["o", p] == "emptylist" ? "[]" : "<list>", lt["n", p] == "emptylist" ? "[]" : "<list>", "")
    }
    for (p in path) {
      if (!(("o", p) in rows)) continue
      flip = ""
      if ((("o", p) in isblk) || (("n", p) in isblk)) {
        ov = (("o", p) in isblk) ? blk["o", p] : one["o", p]
        nv = (("n", p) in isblk) ? blk["n", p] : one["n", p]
        if (ov == nv) continue
        os = (("o", p) in isblk) ? "<block>" : short(shown["o", p])
        nw = (("n", p) in isblk) ? "<block>" : short(shown["n", p])
      } else {
        if (one["o", p] == one["n", p]) continue
        os = short(shown["o", p]); nw = short(shown["n", p])
        if (boolish(one["o", p]) && boolish(one["n", p]) && truthy(one["o", p]) != truthy(one["n", p])) flip = "  [boolean flip]"
      }
      report(p, os, nw, flip)
    }
  }' "$TMP/user.srcs" "$TMP/old.cmp" "$TMP/new.cmp" "$TMP/user" | LC_ALL=C sort > "$TMP/def.changed"

# USER_TAGS_DEFAULT_MOVED: a non-empty tag a --user file pins, whose default moved away from it.
awk -F'\t' '
  function norm(v,   q) {
    if (v ~ /^".*"$/ || v ~ /^\x27.*\x27$/) {
      q = substr(v, 2, length(v) - 2)
      return (tolower(q) ~ /^(true|false|yes|no|on|off|null|~)$/) ? "\"" q "\"" : q
    }
    if (v == "~" || tolower(v) == "null") v = "null"
    return v
  }
  function short(v) { return length(v) > 60 ? substr(v, 1, 57) "..." : v }
  FILENAME == ARGV[1] || FILENAME == ARGV[2] {
    s = (FILENAME == ARGV[1]) ? "o" : "n"
    if ($2 == "scalar" && !index($1, "[]") && !((s, $1) in raw)) { raw[s, $1] = $3; shown[s, $1] = $4 }
    next
  }
  {
    p = $1
    if ($2 != "scalar" || index(p, "[]") || (p != "tag" && p !~ /[.]tag$/)) next
    if ($3 == "" || $3 == "\x27\x27" || $3 == "\"\"") next
    if (!(("o", p) in raw) || !(("n", p) in raw)) next
    nv = norm(raw["n", p])
    if (norm(raw["o", p]) == nv || norm($3) == nv) next
    print p ": " short(shown["o", p]) " -> " short(shown["n", p]) "    pinned " $3 "    (" $4 ")"
  }' "$TMP/old.cmp" "$TMP/new.cmp" "$TMP/user" | LC_ALL=C sort -u > "$TMP/u.tagsmoved"

# NEW_OPTIONS: top-most added paths (parent in the old defaults), scored against the --user files.
awk -F'\t' '
  function parent(a,   i) {
    if (a ~ /\[\]$/) return substr(a, 1, length(a) - 2)
    for (i = length(a); i > 0; i--) if (substr(a, i, 1) == ".") return substr(a, 1, i - 1)
    return ""
  }
  function short(v) { return length(v) > 60 ? substr(v, 1, 57) "..." : v }
  function medium(p,   n, s, i, x) {
    n = split(p, s, ".")
    for (i = 1; i <= n; i++) { x = s[i]; gsub(/\[\]/, "", x); if (tolower(x) in kw) return 1 }
    return 0
  }
  function strim(s) { gsub(/^ +| +$/, "", s); return s }
  # flowval(v, k): the raw value of key k at the top level of the one-line flow map v, else none.
  function flowval(v, k,   i, c, d, q, key, val, st) {
    d = 0; q = ""; key = ""; val = ""; st = 0
    for (i = 1; i <= length(v); i++) {
      c = substr(v, i, 1)
      if (q != "") {
        if (c == q) q = ""
        if (st) val = val c; else if (q != "" && d == 1) key = key c
        continue
      }
      if (c == "\"" || c == sq) { q = c; if (st) val = val c; continue }
      if (c == "{" || c == "[") { d++; if (d == 1) { st = 0; key = ""; val = "" } else if (st) val = val c; continue }
      if (c == "}" || c == "]") {
        d--
        if (d == 0) return (st && strim(key) == k) ? strim(val) : none
        if (st) val = val c
        continue
      }
      if (d == 1 && c == ",") { if (st && strim(key) == k) return strim(val); st = 0; key = ""; val = ""; continue }
      if (d == 1 && !st && c == ":") { st = 1; continue }
      if (st) val = val c; else if (d == 1) key = key c
    }
    return none
  }
  # flowsets(v, rel): the flow map v sets the dotted path rel below it (helm merges nested maps).
  function flowsets(v, rel,   k, rest, val, j) {
    while (1) {
      j = index(rel, "."); k = j ? substr(rel, 1, j - 1) : rel; rest = j ? substr(rel, j + 1) : ""
      val = flowval(v, k)
      if (val == none) return 0
      if (rest == "" || val !~ /^\{/) return 1
      v = val; rel = rest
    }
  }
  # flowget(v, rel): the raw value at the dotted path rel inside the flow map v, else none.
  function flowget(v, rel,   k, j) {
    while (1) {
      j = index(rel, "."); k = j ? substr(rel, 1, j - 1) : rel; rel = j ? substr(rel, j + 1) : ""
      v = flowval(v, k)
      if (v == none || rel == "") return v
      if (v !~ /^\{/) return none
    }
  }
  # flowabove(src, p): the one-line flow map in src that holds p, "." at the root, else "".
  function flowabove(src, p,   a) {
    for (a = parent(p); a != ""; a = parent(a)) {
      if (!((src, a) in ut) || ut[src, a] == "map") continue
      return (ut[src, a] == "scalar" && uv[src, a] ~ /^\{/) ? a : ""
    }
    return ((src, ".") in ut) ? "." : ""
  }
  function below(a, p) { return a == "." ? p : substr(p, length(a) + 2) }
  function flowset(p,   i, a) {
    for (i = 1; i <= ns; i++) {
      a = flowabove(srcs[i], p)
      if (a != "" && flowsets(uv[srcs[i], a], below(a, p))) return 1
    }
    return 0
  }
  function flowconf(src, q,   a, v) {
    if ((a = flowabove(src, q)) == "") return 0
    v = flowget(uv[src, a], below(a, q))
    return (v ~ /^\{/ && v !~ /^\{[ ]*\}$/)
  }
  BEGIN {
    sq = sprintf("%c", 39); none = sprintf("%c", 1)
    n = split("poddisruptionbudget pdb topologyspreadconstraints resources securitycontext podsecuritycontext networkpolicy servicemonitor priorityclassname terminationgraceperiodseconds revisionhistorylimit readinessprobe livenessprobe startupprobe", k, " ")
    for (i = 1; i <= n; i++) kw[k[i]] = 1
  }
  FILENAME == ARGV[1] { if (!($0 in seen)) { seen[$0] = 1; srcs[++ns] = $0 }; next }
  FILENAME == ARGV[2] {
    op[$0] = 1; s = $0; pre = ""
    while ((j = index(s, "[]")) > 0) { pre = pre substr(s, 1, j + 1); op[pre] = 1; s = substr(s, j + 2) }
    next
  }
  FILENAME == ARGV[3] {
    if ($2 != "blockline" && !($1 in nt)) { nt[$1] = $2; nv[$1] = $4 }
    for (a = parent($1); a != ""; a = parent(a)) kid[a] = 1
    next
  }
  FILENAME == ARGV[4] {
    ut[$4, $1] = $2; uv[$4, $1] = $3
    if ($1 == ".") next
    uset[$1] = 1
    for (a = parent($1); a != ""; a = parent(a)) { under[$4, a] = 1; uset[a] = 1 }
    if ($2 == "scalar" && $3 ~ /^\{/ && $3 !~ /^\{[ ]*\}$/) under[$4, $1] = 1
    next
  }
  {
    p = $0; q = parent(p)
    if (p ~ /\[\]$/ || (q != "" && !(q in op)) || (p in uset) || flowset(p)) next
    t = nt[p]
    if (t == "map") v = (p in kid) ? "<map>" : "null"
    else if (t == "list") v = "<list>"
    else if (t == "emptymap") v = "{}"
    else if (t == "emptylist") v = "[]"
    else if (t == "block") v = "<block>"
    else v = short(nv[p])
    list = ""
    if (q != "" && !index(p, "[]"))
      for (i = 1; i <= ns; i++) if (((srcs[i], q) in under) || flowconf(srcs[i], q)) { b = srcs[i]; sub(/.*\//, "", b); list = list (list == "" ? "" : ", ") b }
    if (list != "") print "1\t" p "\tHIGH " p " = " v "  (parent set in: " list ")"
    else if (medium(p)) print "2\t" p "\tMEDIUM " p " = " v
    else print "3\t" p "\tLOW " p " = " v
  }' "$TMP/user.srcs" "$TMP/old.p" "$TMP/new.cmp" "$TMP/user" "$TMP/def.added" \
  | LC_ALL=C sort | awk -F'\t' '{ print "F" NR " " $3 }' > "$TMP/def.options"

echo "=== Values diff: $(basename "$(dirname "$OLD")") -> $(basename "$(dirname "$NEW")") ${PREFIX:+(subchart key: $PREFIX)} ==="
echo ""
if [ -n "$USERS" ]; then
  section "USER_KEYS_REMOVED — you set these; the new version no longer defines them" "$TMP/u.removed"
  section "USER_KEYS_RETYPED" "$TMP/u.retyped"
  section "USER_KEYS_DEPRECATED — still accepted, but upstream marks them deprecated" "$TMP/u.dep"
  section "USER_KEYS_NOT_IN_DEFAULTS — set by you, absent from both values.yaml files (often documented only in comments or the schema): confirm they still apply" "$TMP/u.unknown"
  section "USER_IMAGE_TAGS — pinned tags to review" "$TMP/u.tags"
  section "USER_TAGS_DEFAULT_MOVED — pinned tags whose upstream default moved" "$TMP/u.tagsmoved"
fi
section "DEFAULTS_REMOVED" "$TMP/def.removed"
section "DEFAULTS_RETYPED" "$TMP/def.retyped"
section "DEFAULTS_ADDED" "$TMP/def.added"
section "DEFAULTS_CHANGED — the value moved and you do not override it" "$TMP/def.changed"
section "NEW_OPTIONS — new in this version, scored against your values" "$TMP/def.options"

echo "SUMMARY user_removed=$(grep -c . "$TMP/u.removed" || true) user_deprecated=$(grep -c . "$TMP/u.dep" || true) user_retyped=$(grep -c . "$TMP/u.retyped" || true) user_unknown=$(grep -c . "$TMP/u.unknown" || true) defaults_removed=$(grep -c . "$TMP/def.removed" || true) defaults_added=$(grep -c . "$TMP/def.added" || true) defaults_changed=$(grep -c . "$TMP/def.changed" || true) defaults_flipped=$(grep -c "\[boolean flip\]" "$TMP/def.changed" || true) options_high=$(grep -c '^F[0-9]* HIGH ' "$TMP/def.options" || true) options_medium=$(grep -c '^F[0-9]* MEDIUM ' "$TMP/def.options" || true) options_low=$(grep -c '^F[0-9]* LOW ' "$TMP/def.options" || true) user_tags_moved=$(grep -c . "$TMP/u.tagsmoved" || true)"
