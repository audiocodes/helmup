#!/usr/bin/env bash
# redact-text.sh — mask credentials in free text (stdin -> stdout), such as helm diagnostics.
# Usage: redact-text.sh [--values FILE]... [--chart DIR]...  (secrets masked even when quoted bare)
# Portability: macOS /bin/bash 3.2 + BSD userland (POSIX awk: no IGNORECASE, no gensub).
HERE="$(cd "$(dirname "$0")" && pwd)"
secrets=$(mktemp); encoded=$(mktemp); sorted=$(mktemp); blocks=$(mktemp); flat=$(mktemp); unpack=$(mktemp -d)
trap 'rm -rf "$secrets" "$encoded" "$sorted" "$blocks" "$flat" "$unpack"' EXIT
# Helm renders subchart defaults too: DIR's values.yaml and every one under charts/, .tgz unpacked.
chart_values() {
  local d="$1" s x f c
  local -a m
  [ -f "$d/values.yaml" ] && printf '%s\n' "$d/values.yaml"
  for s in "$d"/charts/*; do
    if [ -d "$s" ]; then
      chart_values "$s"
    elif [ -f "$s" ]; then
      case "$s" in *.tgz|*.tar.gz) ;; *) continue ;; esac
      x=$(mktemp -d "$unpack/sub.XXXXXX") || continue
      m=()
      while IFS= read -r f; do m+=("$f"); done < <(tar -tzf "$s" 2>/dev/null | grep -E '(^|/)values\.yaml$|/charts/[^/]+\.(tgz|tar\.gz)$')
      [ ${#m[@]} -gt 0 ] && tar -xzf "$s" -C "$x" "${m[@]}" 2>/dev/null
      for c in "$x"/*; do [ -d "$c" ] && chart_values "$c"; done
    fi
  done
}
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --chart)
      shift; [ $# -gt 0 ] || break
      while IFS= read -r f; do args+=(--values "$f"); done < <(chart_values "$1")
      shift ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- ${args[@]+"${args[@]}"}
# One key classifier for both seed passes: values-diff.sh sensitive() and its generic leaves.
SENS_AWK='
  function sens(k,   lk) {
    lk = tolower(k)
    return lk ~ /(password|passwd|passphrase|pwd|secret|token|credential|auth|cert|private|apikey|api_key|accesskey|access_key|salt|jwt|bearer|dsn)/ \
        || lk ~ /(^|[-_])key$/ || lk == "key" || k ~ /[A-Za-z0-9]Key$/ || lk ~ /(^|[-_.])pass$/ || k ~ /[A-Za-z0-9]Pass$/ \
        || lk ~ /(signing|encryption|master|client|tls|ssl|ssh|private|license|session|hmac|gpg|pgp|sops|kms|root|admin|db|user|redis|mysql|postgres|smtp|ldap|mail|bind|keystore|truststore)[-_.]?(key|pass)$/ \
        || lk ~ /(^|[-_])key[-_]?data$/ || lk ~ /conn(ection)?[-_]?str/ \
        || lk ~ /(database|db|redis|mongo|mongodb|postgres|postgresql|mysql|mariadb|amqp|rabbitmq|kafka|broker|sql)[-_]?(url|uri)$/
  }
  function generic(k) { return tolower(k) ~ /^(value|values|data|stringdata|content|contents|raw|plain|plaintext|b64|base64)$/ }'
while [ $# -gt 0 ]; do
  case "$1" in
    --values)
      if [ -n "${2:-}" ] && [ -r "$2" ]; then
        # A flow collection over several lines is joined into one, so it is seeded as a one-line one.
        awk '
          function depth(s,   i, c, q, d) {
            d = 0; q = ""
            for (i = 1; i <= length(s); i++) {
              c = substr(s, i, 1)
              if (q != "") { if (c == q) q = "" }
              else if (c == "\"" || c == "\x27") q = c
              else if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t]/)) break
              else if (c == "[" || c == "{") d++
              else if (c == "]" || c == "}") d--
            }
            return d
          }
          open {
            match($0, /^ */)
            if (RLENGTH > oind || $0 ~ /^[ ]*[]}]/) {
              l = $0; sub(/^ +/, "", l); buf = buf " " l; d += depth($0)
              if (d <= 0) { print buf; open = 0 }
              next
            }
            print buf; open = 0
          }
          {
            v = $0; sub(/^ */, "", v); sub(/^(- )+/, "", v)
            if (v !~ /^[[{]/) sub(/^["\x27]?[^:"\x27]*["\x27]?:[ ]+/, "", v)
            if (v ~ /^[[{]/ && (d = depth($0)) > 0) { match($0, /^ */); oind = RLENGTH; buf = $0; open = 1; next }
            print
          }
          END { if (open) print buf }' "$2" > "$flat"
        # Raw and redacted flattenings line up one to one: a <redacted> line names a raw secret.
        # Skip booleans and null: no secret, and a seeded "true" would be masked everywhere.
        paste -d '\n' <(bash "$HERE/values-diff.sh" --paths "$flat" | cut -f1,3) \
                      <(bash "$HERE/values-diff.sh" --paths "$flat" --redact | cut -f3) \
          | LC_ALL=C awk -v rawfile="$flat" "$SENS_AWK"'
              BEGIN {
                E["n"] = "\n"; E["t"] = "\t"; E["\t"] = "\t"; E["r"] = "\r"; E["a"] = "\007"; E["b"] = "\b"
                E["v"] = "\013"; E["f"] = "\f"; E["e"] = "\033"; E["0"] = ""; E[" "] = " "; E["\""] = "\""
                E["/"] = "/"; E["\\"] = "\\"; E["N"] = utf8(133); E["_"] = utf8(160); E["L"] = utf8(8232); E["P"] = utf8(8233)
                # A root flow mapping ({db: {password: x}}) has no key path for values-diff to flatten.
                while ((getline line < rawfile) > 0) if (line ~ /^[[{]/) flow(line, 1)
                close(rawfile)
              }
              function seed(v) { if (v != "" && tolower(v) !~ /^(true|false|yes|no|on|off|null|~)$/) print v }
              function cflag(v) { return tolower(v) ~ /^--?[a-z0-9_-]*(password|passwd|passphrase|secret|token|apikey|api-key|api_key|credential|auth|pass|key)[a-z0-9_-]*$/ }
              function hex(h,   i, d, v) {
                v = 0
                for (i = 1; i <= length(h); i++) {
                  d = index("0123456789abcdef", tolower(substr(h, i, 1)))
                  if (!d) return -1
                  v = v * 16 + d - 1
                }
                return v
              }
              # LC_ALL=C makes %c print one byte, so a code point is written out as its UTF-8 bytes.
              function utf8(cp) {
                if (cp < 128) return sprintf("%c", cp)
                if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + cp % 64)
                if (cp < 65536) return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + int(cp / 64) % 64, 128 + cp % 64)
                return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + int(cp / 4096) % 64, 128 + int(cp / 64) % 64, 128 + cp % 64)
              }
              # The scalar as YAML reads it: escapes decoded in "...", doubled quotes in '\''...'\''.
              function unquote(s,   q, out, i, c, n, w, h, cp) {
                q = substr(s, 1, 1)
                if (length(s) < 2 || (q != "\"" && q != "\x27") || substr(s, length(s), 1) != q) return s
                s = substr(s, 2, length(s) - 2)
                if (q == "\x27") { gsub(/\x27\x27/, "\x27", s); return s }
                out = ""
                for (i = 1; i <= length(s); i++) {
                  c = substr(s, i, 1)
                  if (c == "\\" && i < length(s)) {
                    n = substr(s, ++i, 1)
                    w = (n == "x") ? 2 : (n == "u") ? 4 : (n == "U") ? 8 : 0
                    if (w) {
                      h = substr(s, i + 1, w); cp = hex(h)
                      if (length(h) == w && cp > 0 && cp < 1114112) { c = utf8(cp); i += w } else c = "\\" n
                    } else if (n in E) c = E[n]
                    else c = "\\" n
                  }
                  out = out c
                }
                return out
              }
              # Drop a node'\''s tags and anchor; an alias resolves to the value its anchor named.
              function node(v,   name) {
                name = ""
                while (v ~ /^[!&][^ ]+[ ]+/) {
                  if (substr(v, 1, 1) == "&") { name = v; sub(/[ ].*/, "", name); name = substr(name, 2) }
                  sub(/^[^ ]+[ ]+/, "", v)
                }
                if (name != "") anchor[name] = v
                if (v ~ /^[*][^ ]+$/ && (substr(v, 2) in anchor)) v = anchor[substr(v, 2)]
                return v
              }
              # One scalar to the flattener: record each leaf'\''s anchor; seed only credential leaves.
              # A flow under a credential key (credentials: {user: x}) seeds every leaf.
              function psens(p) { sub(/(\[\])+$/, "", p); sub(/.*[.]/, "", p); return sens(p) }
              function flow(v, doseed, all,   i, c, q, tok, n, t, k, val, w, u, prev) {
                split("", toks); n = 0; tok = ""; q = ""
                for (i = 1; i <= length(v); i++) {
                  c = substr(v, i, 1)
                  if (q != "") {
                    tok = tok c
                    if (q == "\"" && c == "\\" && i < length(v)) tok = tok substr(v, ++i, 1)
                    else if (c == q) q = ""
                  } else if (c == "\"" || c == "\x27") { q = c; tok = tok c }
                  else if (index("[]{},", c)) { toks[++n] = tok; tok = "" }
                  else tok = tok c
                }
                toks[++n] = tok; prev = ""
                for (i = 1; i <= n; i++) {
                  t = toks[i]; sub(/^[ ]+/, "", t); sub(/[ ]+$/, "", t)
                  if (t == "") continue
                  if (match(t, /^("[^"]*"|\x27[^\x27]*\x27|[^:"\x27]+):([ ]|$)/)) {
                    k = substr(t, 1, RLENGTH); sub(/:[ ]*$/, "", k); gsub(/["\x27]/, "", k); sub(/[ ]+$/, "", k)
                    val = substr(t, RLENGTH + 1); sub(/^[ ]+/, "", val)
                    w = node(val)
                    if (doseed && (all || sens(k) || generic(k))) seed(unquote(w))
                    prev = ""
                  } else {
                    w = node(t); u = unquote(w)
                    if (doseed && (all || cflag(prev))) seed(u)
                    else if (doseed && match(u, /^--?[A-Za-z0-9_-]+=/) && cflag(substr(u, 1, RLENGTH - 1))) seed(unquote(substr(u, RLENGTH + 1)))
                    prev = u
                  }
                }
              }
              # A mapping alias on a credential path (x: *a) seeds its anchor'\''s generic leaves.
              function alias_leaves(src, dst,   ns, sg, s, k, ctx, j) {
                ns = split(dst, sg, "."); ctx = 0
                for (s = 1; s <= ns; s++) { k = sg[s]; gsub(/\[\]/, "", k); if (sens(k)) ctx = 1 }
                if (!ctx) return
                for (j = 1; j <= nleaf; j++) {
                  if (index(lp[j], src) != 1 || substr(lp[j], length(src) + 1, 1) !~ /[.[]/) continue
                  k = lp[j]; sub(/(\[\])+$/, "", k); sub(/.*[.]/, "", k)
                  if (generic(k)) seed(unquote(node(lr[j])))
                }
              }
              NR % 2 {
                t = index($0, "\t"); pth = substr($0, 1, t - 1); raw = substr($0, t + 1); val = node(raw); if (val ~ /^[[{]/) flow(val, 0)
                lp[++nleaf] = pth; lr[nleaf] = raw
                r = raw; while (r ~ /^![^ ]+[ ]+/) sub(/^[^ ]+[ ]+/, "", r)
                if (r ~ /^&[^ ]+$/) amap[substr(r, 2)] = pth
                else if (r ~ /^[*][^ ]+$/ && (substr(r, 2) in amap)) alias_leaves(amap[substr(r, 2)], pth)
                next
              }
              $0 == "<redacted>" {
                # Seed the source text too: a YAML parse error echoes the line as written.
                stripped = raw; gsub(/^["\x27]|["\x27]$/, "", stripped); seed(stripped)
                if (unquote(val) != stripped) seed(unquote(val))
                if (val ~ /^[[{]/) flow(val, 1, psens(pth))
              }' >> "$secrets"
        # Block scalars flatten to no value: take each line of a credential block from the file.
        awk -v blkfile="$blocks" "$SENS_AWK"'
          function nl(n,   s) { s = ""; while (n-- > 0) s = s "\n"; return s }
          # The whole block as YAML reads it (literal or folded, chomped), for its Base64 form.
          function wholeblock(b,   ci, i, last, val, gap, l, more, prevmore, started, lit) {
            ci = -1; lit = (substr(bhdr[b], 1, 1) == "|")
            for (i = 1; i <= brn[b]; i++) if (braw[b, i] !~ /^[ ]*$/) { match(braw[b, i], /^ */); if (ci < 0 || RLENGTH < ci) ci = RLENGTH }
            last = brn[b]; while (last > 0 && braw[b, last] ~ /^[ ]*$/) last--
            if (last == 0) return
            val = ""; gap = 0; prevmore = 0; started = 0
            for (i = 1; i <= last; i++) {
              l = braw[b, i]
              if (l ~ /^[ ]*$/) { gap++; continue }
              l = substr(l, ci + 1); more = (l ~ /^[ \t]/)
              if (!started) val = nl(gap) l
              else if (lit || more || prevmore) val = val "\n" nl(gap) l
              else val = val (gap ? nl(gap) : " ") l
              started = 1; gap = 0; prevmore = more
            }
            if (bhdr[b] ~ /\+/) val = val "\n" nl(brn[b] - last)
            else if (bhdr[b] !~ /-/) val = val "\n"
            gsub(/\n/, "\001", val); print val >> blkfile
          }
          inblk {
            match($0, /^ */)
            if (RLENGTH > bind || $0 ~ /^[ ]*$/) {
              braw[nb, ++brn[nb]] = $0
              l = $0; sub(/^ +/, "", l); sub(/ +$/, "", l)
              if (l != "") bl[nb, ++bn[nb]] = l
              next
            }
            inblk = 0
          }
          {
            match($0, /^ */); ind = RLENGTH; rest = substr($0, ind + 1)
            if (rest == "" || rest ~ /^#/) next
            if (cur && ind <= itemind[cur] && rest !~ /^- /) cur = 0
            if (rest ~ /^- /) { items++; itemind[items] = ind; cur = items; rest = substr(rest, 3); ind += 2 }
            if (cur && rest ~ /^["\x27]?name["\x27]?:[ ]*[^ ]/) {
              v = rest; sub(/^[^:]*:[ ]*/, "", v); sub(/[ ]+#.*$/, "", v); gsub(/["\x27]/, "", v); iname[cur] = v
            }
            # The keys still open above this line, so a generic block under a credential key counts.
            while (sd && sind[sd] >= ind) sd--
            k = ""
            if (match(rest, /^["\x27]?[A-Za-z0-9_.-]+["\x27]?:([ ]|$)/)) { k = substr(rest, 1, RLENGTH); sub(/:[ ]*$/, "", k); gsub(/["\x27]/, "", k) }
            if (k != "") {
              anc = 0
              for (j = 1; j <= sd; j++) if (sens(skey[j])) anc = 1
              v = rest; sub(/^["\x27]?[A-Za-z0-9_.-]+["\x27]?:[ ]*/, "", v)
              vh = v; while (vh ~ /^[&!][^ ]*[ ]+/) sub(/^[&!][^ ]*[ ]+/, "", vh)
              if (vh ~ /^[|>][-+0-9]*[ ]*([ ]#.*)?$/) { nb++; bkey[nb] = k; bitem[nb] = cur; banc[nb] = anc; bind = ind; inblk = 1; bhdr[nb] = vh }
              else if (v != "" && v !~ /^#/ && v !~ /^[&!*][^ ]*([ ]+#.*)?$/) {
                # A plain or quoted scalar may go on over deeper lines, which YAML folds into it.
                nb++; bkey[nb] = k; bitem[nb] = cur; banc[nb] = anc; bind = ind; inblk = 1; bfold[nb] = 1
                bn[nb] = 1; bl[nb, 1] = v
              }
              sd++; sind[sd] = ind; skey[sd] = k
            }
          }
          END {
            for (b = 1; b <= nb; b++) {
              if (bfold[b] && bn[b] < 2) continue
              if (!(sens(bkey[b]) || (generic(bkey[b]) && (banc[b] || (bitem[b] && sens(iname[bitem[b]])))))) continue
              all = ""; glue = ""; dq = (bfold[b] && substr(bl[b, 1], 1, 1) == "\"")
              for (i = 1; i <= bn[b]; i++) {
                l = bl[b, i]
                if (bfold[b] && i == 1) sub(/^["\x27]/, "", l)
                if (bfold[b] && i == bn[b]) sub(/["\x27]$/, "", l)
                # In "...", a line ending in an unescaped \ joins the next with no space.
                p = l; sep = " "
                if (dq && match(p, /[\\]+$/) && RLENGTH % 2) { p = substr(p, 1, length(p) - 1); sep = "" }
                all = all glue p; glue = sep
                print l
              }
              if (bfold[b]) print all
              if (bhdr[b] != "") wholeblock(b)
            }
          }' "$2" >> "$secrets"
      fi
      shift 2 ;;
    *) shift ;;
  esac
done
# A template can b64enc a secret, so each one's Base64 form, padded and unpadded, is masked too.
if command -v base64 >/dev/null 2>&1 && [ -s "$secrets" ]; then
  while IFS= read -r s; do
    e=$(printf '%s' "$s" | base64 | tr -d '\n')
    printf '%s\n%s\n' "$e" "${e%%=*}"
  done < "$secrets" > "$encoded"
  while IFS= read -r s; do
    e=$(printf '%s' "$s" | tr '\001' '\n' | base64 | tr -d '\n')
    printf '%s\n%s\n' "$e" "${e%%=*}"
  done < "$blocks" >> "$encoded"
  cat "$encoded" >> "$secrets"
fi
# Longest first: a secret that prefixes a longer one would otherwise leave the longer one's tail.
awk '{ print length($0) "\t" $0 }' "$secrets" | sort -t "$(printf '\t')" -k1,1nr | cut -f2- > "$sorted"
awk -v secrets="$sorted" '
  # A secret under 4 characters is masked only as a whole token: it would hit ordinary words.
  BEGIN { while ((getline s < secrets) > 0) { if (length(s) >= 4) known[++nk] = s; else if (s != "") short[++ns] = s } }
  function mask_short(s,   i, p, out, before, after, t) {
    for (i = 1; i <= ns; i++) {
      t = short[i]; out = ""
      while ((p = index(s, t)) > 0) {
        before = (p > 1) ? substr(s, p - 1, 1) : ""
        after = substr(s, p + length(t), 1)
        if (before !~ /[A-Za-z0-9_]/ && after !~ /[A-Za-z0-9_]/) out = out substr(s, 1, p - 1) "<redacted>"
        else out = out substr(s, 1, p - 1 + length(t))
        s = substr(s, p + length(t))
      }
      s = out s
    }
    return s
  }
  function mask_known(s,   i, p, out) {
    for (i = 1; i <= nk; i++) {
      out = ""
      while ((p = index(s, known[i])) > 0) { out = out substr(s, 1, p - 1) "<redacted>"; s = substr(s, p + length(known[i])) }
      s = out s
    }
    return s
  }
  # Matches on a lowercase copy of the same length, so the offsets hold for the original.
  function subst_ci(s, re, rep,   low, out, tail) {
    out = ""; low = tolower(s); tail = s
    while (match(low, re)) {
      out = out substr(tail, 1, RSTART - 1) rep
      tail = substr(tail, RSTART + RLENGTH); low = substr(low, RSTART + RLENGTH)
    }
    return out tail
  }
  # Value after a credential key (1), key= (2) or --flag[ =] (3): to a closing quote or , ; } ] ).
  function mask_after(s, mode,   low, out, tail, q, v, e, c, m) {
    out = ""; low = tolower(s); tail = s
    while (1) {
      if (mode == 1) m = match(low, /(password|passwd|passphrase|pwd|secret|token|apikey|api_key|api-key|access_key|access-key|accesskey|credential|authorization|privkey|private[-_.]?key|(tls|ssh|client|signing|encryption|master)[-_.]?key|key[-_]?data|conn(ection)?[-_]?str(ing)?|(^|[^a-z])(pass|auth))[a-z0-9_.-]*["\x27]?[ ]*[=:][ ]*/)
      else if (mode == 2) m = match(low, /(^|[^a-z0-9_.-])key[ ]*=[ ]*/)
      else m = match(low, /(^|[ \t])--?([a-z0-9_-]*(password|passwd|passphrase|secret|token|apikey|api-key|api_key|credential|private[-_]?key)[a-z0-9_-]*|([a-z0-9_]+-)*(pass|auth|key)(-[a-z0-9_]+)*)([ ]+|=)/)
      if (!m) break
      out = out substr(tail, 1, RSTART + RLENGTH - 1)
      tail = substr(tail, RSTART + RLENGTH); low = substr(low, RSTART + RLENGTH)
      # A next option (--verbose, -v) is not the value; a dash-led password (-Dash42) is.
      if (mode == 3 && (substr(tail, 1, 2) == "--" || tail ~ /^-[A-Za-z]([ \t]|$)/)) continue
      q = substr(tail, 1, 1)
      if (q == "\"" || q == "\x27") {
        for (e = 2; e <= length(tail); e++) {
          c = substr(tail, e, 1)
          if (c == "\\" && q == "\"") e++
          else if (c == q) break
        }
        v = (e <= length(tail)) ? e : length(tail)
      } else {
        v = match(tail, /[ ,;}\])]/) ? RSTART - 1 : length(tail)
      }
      if (v > 0) { out = out "<redacted>"; tail = substr(tail, v + 1); low = substr(low, v + 1) }
    }
    return out tail
  }
  {
    line = mask_short(mask_known($0))
    # An Authorization header keeps only its name; a bearer token is masked anywhere.
    line = subst_ci(line, "authorization[\"\x27]?[ ]*[:=][ ]*[\"\x27]?(bearer|basic|digest|negotiate|ntlm|token)[ ]+[^ ,;\"\x27}\\])]+", "Authorization: <redacted>")
    line = subst_ci(line, "bearer[ ]+[a-z0-9._~+\\/=-]+", "Bearer <redacted>")
    line = subst_ci(line, "eyj[a-z0-9_-]+[.][a-z0-9_-]+[.][a-z0-9_-]*", "<redacted>")
    line = subst_ci(line, ":\\/\\/[^\\/@ ]*:[^\\/@ ]*@", "://<redacted>@")
    print mask_after(mask_after(mask_after(line, 1), 2), 3)
  }'
