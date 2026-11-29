#!/usr/bin/env bash
# markers.sh — the "# helmup: " comments an upgrade leaves in a wrapper's values files.
# Usage:
#   markers.sh strip <file>...      delete every line that starts, after indentation, with "# helmup: "
#   markers.sh record <file> --from <v> --to <v> [--prefix <key>] --old <values.yaml> --new <values.yaml>
#                     [--user <file>]... [--pins-only]
#                                   strip <file>, then read values-diff.sh (same --prefix/--old/--new/
#                                   --user) and write, in one pass:
#                                   - at its top, below a leading "---", one line counting the
#                                     DEFAULTS_CHANGED rows: "<from> -> <to>: <n> upstream defaults
#                                     changed (<i> image tags, <f> boolean flips, <o> other)";
#                                   - above the deepest key <file> has on each image-tag row's path
#                                     (never the --prefix root), "<path> <old> -> <new> (inherited)";
#                                     at most 30, none under a section that is off: an "enabled" on
#                                     the path a --user file sets false (and none sets true), or that
#                                     none sets and the new default has false;
#                                   - above each tag <file> pins whose default moved away from it
#                                     (USER_TAGS_DEFAULT_MOVED), "upstream default tag <old> -> <new>,
#                                     pin kept", unless it is under a section that is off.
#                                   --pins-only writes the pin lines alone, for a non-base file.
#   markers.sh list <file>...       print "<file>:<line>: <marker>" for every marker line
# Only "# helmup: " lines are ever removed, so a run never leaves an earlier run's markers behind.
# Every other byte is kept: line endings, a missing final newline, the file's mode.
# Output: "STRIPPED <n> <file>" / "RECORDED <n> <file> images=<i> flips=<f> other=<o> placed=<p>
# pins=<k>"; exit 0, 1 on a bad argument or a failed diff, which leaves <file> unchanged.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "markers.sh: $1" >&2; exit 1; }
MARK='^[ \t]*# helmup: '
CAP=30
WORK=$(mktemp -d "${TMPDIR:-/tmp}/helmup-markers.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf "$WORK"' EXIT

# rewrite FILE [BLOCKFILE [INSFILE]]: drop marker lines, insert BLOCKFILE's lines at the top (after
# "---"), and each "k<TAB>text" of INSFILE above kept line k, at that line's indentation.
rewrite() {
  local f="$1" blk="${2:-/dev/null}" ins="${3:-/dev/null}" nl=1 tmp="$WORK/out"
  [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ] && nl=0
  awk -v nl="$nl" -v blk="$blk" -v ins="$ins" -v mark="$MARK" -v cnt="$WORK/count" '
    function out(s) { if (n++) printf "\n"; printf "%s", s }
    function insert(   l) { while ((getline l < blk) > 0) out(l cr); done = 1 }
    function place(   j, ind) {
      if (!(k in nat)) return
      match($0, /^[ \t]*/); ind = substr($0, 1, RLENGTH)
      for (j = 1; j <= nat[k]; j++) out(ind at[k, j] cr)
    }
    BEGIN { while ((getline l < ins) > 0) { t = index(l, "\t"); i = substr(l, 1, t - 1) + 0; at[i, ++nat[i]] = substr(l, t + 1) } }
    NR == 1 { cr = ($0 ~ /\r$/) ? "\r" : "" }
    $0 ~ mark { stripped++; next }
    { k++ }
    !done && k == 1 && $0 ~ /^---\r?$/ { out($0); insert(); next }
    !done { insert() }
    { place(); out($0) }
    END { if (!done) insert(); if (n && nl) printf "\n"; print stripped + 0 > cnt }
  ' "$f" > "$tmp" || die "cannot rewrite $f"
  cat "$tmp" > "$f" || die "cannot write $f"
  REWRITE_STRIPPED=$(cat "$WORK/count")
}

check_file() {
  [ -f "$1" ] && [ ! -L "$1" ] || die "not a regular file: $1"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
  -h|--help) usage; exit 0 ;;
  strip)
    [ $# -gt 0 ] || die "strip needs at least one file"
    for f in "$@"; do check_file "$f"; done
    for f in "$@"; do rewrite "$f"; echo "STRIPPED ${REWRITE_STRIPPED} $f"; done ;;
  list)
    [ $# -gt 0 ] || die "list needs at least one file"
    for f in "$@"; do
      check_file "$f"
      awk -v f="$f" -v mark="$MARK" '$0 ~ mark { s = $0; sub(/\r$/, "", s); sub(/^[ \t]*/, "", s); print f ":" NR ": " s }' "$f"
    done ;;
  record)
    f="${1:-}"; [ -n "$f" ] && shift || die "record needs a file"
    check_file "$f"
    FROM=""; TO=""; PREFIX=""; OLD=""; NEW=""; PINS_ONLY=0; set -- "$@"; args=()
    : > "$WORK/users"
    while [ $# -gt 0 ]; do
      case "$1" in
        --from) FROM="${2:-}"; shift 2 || die "--from needs a value" ;;
        --to) TO="${2:-}"; shift 2 || die "--to needs a value" ;;
        --prefix) PREFIX="${2:-}"; args+=(--prefix "$PREFIX"); shift 2 || die "--prefix needs a value" ;;
        --old) OLD="${2:-}"; args+=(--old "$OLD"); shift 2 || die "--old needs a file" ;;
        --new) NEW="${2:-}"; args+=(--new "$NEW"); shift 2 || die "--new needs a file" ;;
        --user) args+=(--user "${2:-}"); printf '%s\n' "${2:-}" >> "$WORK/users"; shift 2 || die "--user needs a file" ;;
        --pins-only) PINS_ONLY=1; shift ;;
        *) die "unknown argument: $1" ;;
      esac
    done
    [ -n "$FROM" ] && [ -n "$TO" ] && [ -n "$OLD" ] && [ -n "$NEW" ] || die "record needs --from, --to, --old and --new"
    for v in "$FROM" "$TO"; do
      case "$v" in *[!A-Za-z0-9._+-]*) die "--from and --to must be chart versions; $f is unchanged" ;; esac
    done
    case "$PREFIX" in *[!A-Za-z0-9._-]*) die "--prefix must be a chart key; $f is unchanged" ;; esac
    export HELMUP_PRE="$PREFIX"
    # Every read happens before the one write, so a failure leaves the file as it was.
    diff=$(bash "${HERE}/values-diff.sh" "${args[@]}") || die "values-diff.sh failed; $f is unchanged"
    section() { printf '%s\n' "$diff" | awk -v s="--- $1" 'index($0, s) == 1 { on = 1; next } /^--- / { on = 0 } on && /^  [^ (]/ { print substr($0, 3) }'; }
    if [ "$PINS_ONLY" = 1 ]; then : > "$WORK/rows"; else section DEFAULTS_CHANGED > "$WORK/rows"; fi
    section USER_TAGS_DEFAULT_MOVED > "$WORK/moved"
    : > "$WORK/pins"; : > "$WORK/uen"
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      if [ "$s" -ef "$f" ]; then
        HELMUP_SUF="    ($s)" awk 'BEGIN { suf = ENVIRON["HELMUP_SUF"] } length($0) > length(suf) && substr($0, length($0) - length(suf) + 1) == suf' "$WORK/moved" >> "$WORK/pins"
      fi
      bash "${HERE}/values-diff.sh" --paths "$s" > "$WORK/paths" || die "values-diff.sh failed on $s; $f is unchanged"
      awk -F'\t' 'BEGIN { pre = ENVIRON["HELMUP_PRE"] }
        $2 == "scalar" { p = $1; if (pre != "") { if (index(p, pre ".") != 1) next; p = substr(p, length(pre) + 2) }
                         if (p == "enabled" || p ~ /[.]enabled$/) print p "\t" $3 }' "$WORK/paths" >> "$WORK/uen"
    done < "$WORK/users"
    bash "${HERE}/values-diff.sh" --paths "$NEW" > "$WORK/paths" || die "values-diff.sh failed on $NEW; $f is unchanged"
    awk -F'\t' '$2 == "scalar" && ($1 == "enabled" || $1 ~ /[.]enabled$/) { print $1 "\t" $3 }' "$WORK/paths" > "$WORK/nen"
    awk -v mark="$MARK" '$0 !~ mark' "$f" > "$WORK/stripped" || die "cannot read $f"
    bash "${HERE}/values-diff.sh" --lines "$WORK/stripped" > "$WORK/lines" || die "values-diff.sh failed on $f; $f is unchanged"
    awk -F'\t' -v cap="$CAP" -v cnt="$WORK/plan" '
      function parent(a,   i) { for (i = length(a); i > 0; i--) if (substr(a, i, 1) == ".") return substr(a, 1, i - 1); return "" }
      function keyoff(k) { return (k in uon) ? 0 : (k in uoff) ? 1 : (k in noff) }
      function off(p,   a) {
        if (keyoff("enabled")) return 1
        for (a = parent(p); a != ""; a = parent(a)) if (keyoff(a ".enabled")) return 1
        return 0
      }
      # The deepest key on the path that the file has as its own line; never the --prefix root.
      function anchor(p,   c) {
        for (c = (pre == "" ? p : pre "." p); c != "" && c != pre; c = parent(c)) if (c in at) return at[c]
        return 0
      }
      BEGIN { pre = ENVIRON["HELMUP_PRE"] }
      FILENAME == ARGV[1] { v = tolower($2); if (v == "false") uoff[$1] = 1; else if (v != "" && v != "null" && v != "~") uon[$1] = 1; next }
      FILENAME == ARGV[2] { if (tolower($2) == "false") noff[$1] = 1; next }
      FILENAME == ARGV[3] { if (!($1 in at)) at[$1] = $2; next }
      FILENAME == ARGV[4] {
        i = index($0, ": "); if (!i) next
        p = substr($0, 1, i - 1); rest = substr($0, i + 2); setin = ""
        j = index(rest, "  (set in: ")
        if (j && substr(rest, length(rest)) == ")") { setin = substr(rest, j + 11, length(rest) - j - 11); rest = substr(rest, 1, j - 1) }
        N++
        if (p == "tag" || p ~ /[.]tag$/) {
          ni++
          if ((j = index(rest, "  [boolean flip]"))) rest = substr(rest, 1, j - 1)
          if (off(p) || !(k = anchor(p))) next
          img[++nimg] = p; ik[nimg] = k
          it[nimg] = "# helmup: " p " " rest " (inherited" (setin == "" ? "" : ", set in: " setin) ")"
        } else if (index(rest, "  [boolean flip]")) nf++
        else no++
        next
      }
      {
        i = index($0, ": "); if (!i) next
        p = substr($0, 1, i - 1); rest = substr($0, i + 2)
        if (!(j = index(rest, "    pinned ")) || (p in seen)) next
        seen[p] = 1
        if (off(p) || !(k = anchor(p))) next
        pins++; print k "\t2\t" p "\t# helmup: upstream default tag " substr(rest, 1, j - 1) ", pin kept"
      }
      END {
        for (x = 1; x <= nimg; x++) {
          v = x
          for (y = x - 1; y >= 1 && img[o[y]] > img[v]; y--) o[y + 1] = o[y]
          o[y + 1] = v
        }
        for (x = 1; x <= nimg && placed < cap; x++) { placed++; print ik[o[x]] "\t1\t" img[o[x]] "\t" it[o[x]] }
        print N + 0, ni + 0, nf + 0, no + 0, placed + 0, pins + 0 > cnt
      }' "$WORK/uen" "$WORK/nen" "$WORK/lines" "$WORK/rows" "$WORK/pins" \
      | LC_ALL=C sort -t "$(printf '\t')" -k1,1n -k2,2n -k3,3 | cut -f1,4- > "$WORK/ins" || die "cannot plan the markers; $f is unchanged"
    read -r N ni nf no placed pins < "$WORK/plan" || die "cannot plan the markers; $f is unchanged"
    parts=""
    part() { [ "$1" -gt 0 ] || return 0; [ -n "$parts" ] && parts="$parts, "; if [ "$1" -eq 1 ]; then parts="$parts$1 $2"; else parts="$parts$1 $3"; fi; }
    part "$ni" "image tag" "image tags"; part "$nf" "boolean flip" "boolean flips"; part "$no" other other
    top=/dev/null
    if [ "$N" -gt 0 ]; then
      if [ "$N" -eq 1 ]; then word="upstream default changed"; else word="upstream defaults changed"; fi
      printf '# helmup: %s -> %s: %s %s (%s)\n' "$FROM" "$TO" "$N" "$word" "$parts" > "$WORK/top"; top="$WORK/top"
    fi
    rewrite "$f" "$top" "$WORK/ins"
    echo "RECORDED ${N} $f images=${ni} flips=${nf} other=${no} placed=${placed} pins=${pins}" ;;
  *) usage >&2; exit 1 ;;
esac
