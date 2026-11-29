#!/usr/bin/env bash
# redact-text-test.sh — the diagnostics redactor masks credential values in free text and leaves
# the rest of a helm error readable. Offline. Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
R="${HERE}/../lib/helmup/redact-text.sh"
fail=0; n=0
want() { # $1 input line, $2 expected output line
  n=$((n + 1))
  got=$(printf '%s\n' "$1" | bash "$R")
  [ "$got" = "$2" ] || { fail=$((fail + 1)); echo "FAIL: '$1' -> '$got', want '$2'"; }
}
want 'Error: execution error at (c/templates/t.yaml:1:3): db password: pw40 is too short' \
     'Error: execution error at (c/templates/t.yaml:1:3): db password: <redacted> is too short'
want 'coalesce.go: token=tk41, user=bob'          'coalesce.go: token=<redacted>, user=bob'
want 'value "x" for key password: "pw 42" bad'     'value "x" for key password: <redacted> bad'
want 'url https://u:pw43@h/x'                      'url https://<redacted>@h/x'
want 'hdr eyJab.eyJcd.sig44 end'                   'hdr <redacted> end'
want '--auth=au45 --bypass=ok'                     '--auth=<redacted> --bypass=ok'
want 'Error: template: c/templates/d.yaml:4: unexpected EOF' 'Error: template: c/templates/d.yaml:4: unexpected EOF'
want 'Authorization: Bearer abc.def-ghi'          'Authorization: <redacted>'
want 'authorization=Basic dXNlcjpwdw==, next'     'Authorization: <redacted>, next'
want 'got bearer Zm9vYmFy here'                   'got Bearer <redacted> here'
want 'basic auth is enabled'                      'basic auth is enabled'
want 'privateKey: pk73 tls.key=tk74 ok'            'privateKey: <redacted> tls.key=<redacted> ok'
want 'key: name not found'                        'key: name not found'
want 'password="pre\"Esc75" rest'                 'password=<redacted> rest'
want 'flag --password Sp112 next'                 'flag --password <redacted> next'
want 'set key=Ke113 ok'                           'set key=<redacted> ok'
want 'unknown flag: --password'                   'unknown flag: --password'
want 'run --password --verbose now'               'run --password --verbose now'
want 'monkey=banana'                              'monkey=banana'
want 'flag --private-key Pk115 --auth Au116 next' 'flag --private-key <redacted> --auth <redacted> next'
want 'by --author bob, --keyring ring1 ok'        'by --author bob, --keyring ring1 ok'
want 'flag --password -DashSecret42 next'         'flag --password <redacted> next'
want 'run --password -v now'                      'run --password -v now'
want 'run --key=Kq132 --keyring=ring ok'          'run --key=<redacted> --keyring=ring ok'
# --values: a secret from the values file is masked even when the text quotes it bare.
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
printf 'token: Bare49Value\nreplicas: 3\n' > "$TMP/v.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'Error: execution error at (c/templates/t.yaml:1:3): Bare49Value' 'replicas is 3' | bash "$R" --values "$TMP/v.yaml")
want_v=$(printf '%s\n' 'Error: execution error at (c/templates/t.yaml:1:3): <redacted>' 'replicas is 3')
[ "$got" = "$want_v" ] || { fail=$((fail + 1)); echo "FAIL: --values masking: $got"; }
# --values: a short secret is masked as a whole token only; a secret's Base64 form is masked.
printf 'auth:\n  password: ab1\n  token: Tok53Secret\n' > "$TMP/s.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'pw is ab1 here' 'tab1x and ab12 stay' "enc $(printf Tok53Secret | base64) end" | bash "$R" --values "$TMP/s.yaml")
[ "$got" = "$(printf '%s\n' 'pw is <redacted> here' 'tab1x and ab12 stay' 'enc <redacted> end')" ] || { fail=$((fail + 1)); echo "FAIL: short/base64 masking: $got"; }
# --values: every line of a block scalar under a credential-like key is masked too.
printf 'tls:\n  key: |\n    -----BEGIN KEY-----\n    MIIEblockline50xyz\n    -----END KEY-----\n  note: |\n    plain multi line text here\n' > "$TMP/b.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'line 3: MIIEblockline50xyz' 'note: plain multi line text here' | bash "$R" --values "$TMP/b.yaml")
[ "$got" = "$(printf '%s\n' 'line 3: <redacted>' 'note: plain multi line text here')" ] || { fail=$((fail + 1)); echo "FAIL: block scalar masking: $got"; }
# --values: a credential block's whole value (literal, stripped or folded) is masked in Base64 too.
printf 'tls:\n  key: |\n    LineOne124\n      Indented125\n\n    LineTwo126\nauth:\n  token: |-\n    Strip127\n    Strip128\n  password: >\n    Fold129 a\n    Fold130 b\n\n    Para131\n' > "$TMP/bk.yaml"
n=$((n + 1))
got=$(printf 'a %s b\nc %s d\ne %s f\n' "$(printf 'LineOne124\n  Indented125\n\nLineTwo126\n' | base64 | tr -d '\n')" \
  "$(printf 'Strip127\nStrip128' | base64 | tr -d '\n')" "$(printf 'Fold129 a Fold130 b\nPara131\n' | base64 | tr -d '\n')" \
  | bash "$R" --values "$TMP/bk.yaml")
[ "$got" = "$(printf '%s\n' 'a <redacted> b' 'c <redacted> d' 'e <redacted> f')" ] || { fail=$((fail + 1)); echo "FAIL: whole-block Base64: $got"; }
# --values: an anchored or tagged block header (&pw |) is still a block.
printf 'auth:\n  password: &pw !!str |\n    AnchOne134\n    AnchTwo135\n' > "$TMP/ab.yaml"
n=$((n + 1))
got=$(printf 'x %s y\n' "$(printf 'AnchOne134\nAnchTwo135\n' | base64 | tr -d '\n')" | bash "$R" --values "$TMP/ab.yaml")
[ "$got" = 'x <redacted> y' ] || { fail=$((fail + 1)); echo "FAIL: anchored block Base64: $got"; }
# --values: a generic block (value: |) inside a list item named like a credential, name before
# or after the block; a block under a plain name stays visible.
printf 'env:\n  - name: DB_PASSWORD\n    value: |\n      multiline-secret-54\n  - value: |\n      after-name-secret-55\n    name: API_TOKEN\n  - name: LOG_CONFIG\n    value: |\n      level=debug-plain-text\n' > "$TMP/e.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x multiline-secret-54 y' 'x after-name-secret-55 y' 'x level=debug-plain-text y' | bash "$R" --values "$TMP/e.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> y' 'x <redacted> y' 'x level=debug-plain-text y')" ] || { fail=$((fail + 1)); echo "FAIL: env-item block masking: $got"; }
# --values: a boolean or null under a credential key seeds nothing; a secret beside it does.
printf 'automountServiceAccountToken: true\nauth:\n  enabled: false\n  token: null\n  password: Real56Secret\n' > "$TMP/t.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'readOnly is true, nullable false' 'got Real56Secret' | bash "$R" --values "$TMP/t.yaml")
[ "$got" = "$(printf '%s\n' 'readOnly is true, nullable false' 'got <redacted>')" ] || { fail=$((fail + 1)); echo "FAIL: boolean/null seeding: $got"; }
# --values: a quoted secret is masked as YAML decodes it, and as written in the file.
printf 'a:\n  password: "Qu\\"ot57\\\\ed"\n  token: '\''It'\'''\''s58Secret'\''\n' > "$TMP/q.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Qu"ot57\ed y' 'src "Qu\"ot57\\ed"' "x It's58Secret y" | bash "$R" --values "$TMP/q.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> y' 'src "<redacted>"' 'x <redacted> y')" ] || { fail=$((fail + 1)); echo "FAIL: quoted scalar decoding: $got"; }
# --values: each credential leaf of a flow collection is masked alone; plain leaves stay visible.
printf 'db: {user: admin59, password: Flow59Secret}\nargs: [--password, Flag60Value, --api-key=Eq61Value, --verbose]\n' > "$TMP/f.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Flow59Secret by admin59' 'x Flag60Value Eq61Value --verbose' | bash "$R" --values "$TMP/f.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> by admin59' 'x <redacted> <redacted> --verbose')" ] || { fail=$((fail + 1)); echo "FAIL: flow leaf seeding: $got"; }
# --values: a root flow mapping is seeded, and a quoted credential flag in a flow sequence too.
printf '{db: {password: Root117}, replicas: 2}\n' > "$TMP/rf.yaml"
printf 'args: [\x27--password\x27, Quo120, "--api-key=Quo121", --verbose]\n' > "$TMP/qf.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Root117 Quo120 Quo121 --verbose y' | bash "$R" --values "$TMP/rf.yaml" --values "$TMP/qf.yaml")
[ "$got" = 'x <redacted> <redacted> <redacted> --verbose y' ] || { fail=$((fail + 1)); echo "FAIL: root flow and quoted flow flags: $got"; }
# --values: every leaf of a flow under a credential key, and a flow over several lines, is seeded.
printf 'credentials: {user: Fu143, region: euw}\nlabels: {team: core144}\ndb: {user: admin,\n  password: Mf141}\nargs: [--password,\n  Mf142]\n' > "$TMP/mf.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Fu143 Mf141 Mf142 core144 y' | bash "$R" --values "$TMP/mf.yaml")
[ "$got" = 'x <redacted> <redacted> <redacted> core144 y' ] || { fail=$((fail + 1)); echo "FAIL: flow under credential key / multi-line flow: $got"; }
# --values: a secret that prefixes a longer one leaves none of the longer one visible.
printf 'tokenA: Pre62\ntokenB: Pre62LongerTail\n' > "$TMP/o.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Pre62LongerTail y' 'x Pre62 y' | bash "$R" --values "$TMP/o.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> y' 'x <redacted> y')" ] || { fail=$((fail + 1)); echo "FAIL: overlapping secrets: $got"; }
# --values: an alias resolves to its anchor's value; a tag or an anchor is not part of the secret.
printf 'common: &shared Anch64Shared\ndb:\n  password: *shared\nauth:\n  token: &tk Tok65Anchored\n  apiKey: !!str Tag66Key\n' > "$TMP/a.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Anch64Shared y' 'x Tok65Anchored y' 'x Tag66Key y' 'shared is common' | bash "$R" --values "$TMP/a.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> y' 'x <redacted> y' 'x <redacted> y' 'shared is common')" ] || { fail=$((fail + 1)); echo "FAIL: anchors and tags: $got"; }
# --values: an anchor set inside a flow collection resolves a credential alias elsewhere.
printf 'common: {x: &pw Flow76Anchor}\ndb:\n  password: *pw\n' > "$TMP/fa.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Flow76Anchor y' | bash "$R" --values "$TMP/fa.yaml")
[ "$got" = 'x <redacted> y' ] || { fail=$((fail + 1)); echo "FAIL: flow anchor alias: $got"; }
# --values: a quoted or plain credential over several lines is masked line by line and folded whole.
printf 'auth:\n  password: "Multi94First\n    Multi95Second"\n  token: Plain96First\n    Plain97Second\n  enabled: true\n' > "$TMP/m.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Multi95Second y' 'x Multi94First Multi95Second y' 'x Plain97Second y' 'x Plain96First Plain97Second y' 'enabled is true' | bash "$R" --values "$TMP/m.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> y' 'x <redacted> y' 'x <redacted> y' 'x <redacted> y' 'enabled is true')" ] || { fail=$((fail + 1)); echo "FAIL: multi-line scalar: $got"; }
# --values: an acronym-cased or run-together credential key seeds its value.
printf 'DBPass: Acro98Value\nsigningkey: Low99Value\nmonkey: Plain100Shown\n' > "$TMP/ak.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Acro98Value Low99Value Plain100Shown y' | bash "$R" --values "$TMP/ak.yaml")
[ "$got" = 'x <redacted> <redacted> Plain100Shown y' ] || { fail=$((fail + 1)); echo "FAIL: acronym and run-together keys: $got"; }
# --values: \x, \u and \U escapes in a double-quoted secret are decoded to UTF-8.
printf 'a:\n  password: "Uni\\u00e9code67\\x41\\U0001F511"\n' > "$TMP/u.yaml"
n=$((n + 1))
got=$(printf '%s\n' "x Uni$(printf '\303\251')code67A$(printf '\360\237\224\221') y" | bash "$R" --values "$TMP/u.yaml")
[ "$got" = 'x <redacted> y' ] || { fail=$((fail + 1)); echo "FAIL: unicode escapes: $got"; }
# --values: a block under a connection-string key is masked.
printf 'connectionString: |\n  Conn68BlockValue\n' > "$TMP/c.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Conn68BlockValue y' | bash "$R" --values "$TMP/c.yaml")
[ "$got" = 'x <redacted> y' ] || { fail=$((fail + 1)); echo "FAIL: connection-string block: $got"; }
# --values: a generic block (data: |) under a credential-like key is masked; under a plain one not.
printf 'credentials:\n  data: |\n    Gen69BlockSecret\nnotes:\n  data: |\n    plain-notes-visible\n' > "$TMP/g.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Gen69BlockSecret y' 'x plain-notes-visible y' | bash "$R" --values "$TMP/g.yaml")
[ "$got" = "$(printf '%s\n' 'x <redacted> y' 'x plain-notes-visible y')" ] || { fail=$((fail + 1)); echo "FAIL: generic block under credential key: $got"; }
# --values: a mapping alias on a credential path seeds its anchor's generic leaves, not its others.
printf 'defaults: &creds\n  data: MapAlias141\n  user: shown142\ncredentials: *creds\nother: &plain\n  data: Plain143Shown\nnotes: *plain\n' > "$TMP/ma.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x MapAlias141 shown142 Plain143Shown y' | bash "$R" --values "$TMP/ma.yaml")
[ "$got" = 'x <redacted> shown142 Plain143Shown y' ] || { fail=$((fail + 1)); echo "FAIL: mapping alias: $got"; }
# --values: in a double-quoted secret, a \ ending a line joins the next line with no space.
printf 'auth:\n  password: "Cont144First\\\n    Cont145Second"\n' > "$TMP/bc.yaml"
n=$((n + 1))
got=$(printf '%s\n' 'x Cont144FirstCont145Second y' | bash "$R" --values "$TMP/bc.yaml")
[ "$got" = 'x <redacted> y' ] || { fail=$((fail + 1)); echo "FAIL: escaped line break: $got"; }
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
