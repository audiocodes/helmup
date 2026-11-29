#!/usr/bin/env bash
# values-diff-test.sh — fixture test for lib/helmup/values-diff.sh. Offline; needs no helm.
# Portability: macOS /bin/bash 3.2 + BSD userland.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
VD="${HERE}/../lib/helmup/values-diff.sh"
F="${HERE}/fixtures/values-diff"
OUT=$(bash "$VD" --old "$F/old.yaml" --new "$F/new.yaml" --prefix app --user "$F/user.yaml" 2>&1)
rc=$?
fail=0; n=0
check() { # description, grep-pattern, want(present|absent) [section]
  n=$((n + 1))
  local body="$OUT"
  if [ -n "${4:-}" ]; then
    body=$(printf '%s\n' "$OUT" | awk -v s="--- $4" 'index($0, s) == 1 { on = 1; next } /^--- / { on = 0 } on')
  fi
  if printf '%s\n' "$body" | grep -qF -- "$2"; then got=present; else got=absent; fi
  if [ "$got" != "$3" ]; then fail=$((fail + 1)); echo "FAIL: $1 (wanted '$2' $3${4:+ in $4})"; fi
}
[ "$rc" -eq 0 ] || { echo "FAIL: values-diff exited $rc"; printf '%s\n' "$OUT"; exit 1; }
check "a removed key you set is reported"            "legacyMode"            present USER_KEYS_REMOVED
check "a deprecated key you set is reported"         "service.port "         present USER_KEYS_DEPRECATED
check "a key nobody defines is reported"             "typoKey"               present USER_KEYS_NOT_IN_DEFAULTS
check "free-form map children are not unknown"       "podLabels.team"        absent  USER_KEYS_NOT_IN_DEFAULTS
check "free-form list items are not unknown"         "extraArgs"             absent  USER_KEYS_NOT_IN_DEFAULTS
check "list-item keys resolve through []"            "probes[].path"         absent  USER_KEYS_NOT_IN_DEFAULTS
check "image tag pins are listed with their value"   "image.tag = v1.0.0"    present USER_IMAGE_TAGS
check "keys outside --prefix are ignored"            "ignored"               absent
check "inline comments do not leak into values"      "inline comment"        absent
check "removed defaults are listed"                  "legacyMode"            present DEFAULTS_REMOVED
check "added defaults are listed"                    "newFeature.enabled"    present DEFAULTS_ADDED
check "service.port is not removed (still defined)"  "service.port"          absent  DEFAULTS_REMOVED
check "block scalar content is not parsed as keys"   "config.nested"         absent
check "block scalar content is not parsed as keys"   "nested.not"            absent
check "quoted keys are unquoted"                     "quoted.key"            absent  DEFAULTS_ADDED
check "a key with a shared prefix is its own key"    "replicaCountMode"      present DEFAULTS_ADDED
check "summary line is printed"                      "SUMMARY user_removed=1 user_deprecated=1" present
# DEFAULTS_CHANGED: defaults that moved and that the wrapper does not override.
C="${F}/changed"
OUT=$(bash "$VD" --old "$C/old.yaml" --new "$C/new.yaml" --prefix app --user "$C/values.yaml" --user "$C/values-prod.yaml" 2>&1)
[ $? -eq 0 ] || { echo "FAIL: values-diff exited non-zero on the changed-defaults fixture"; printf '%s\n' "$OUT"; exit 1; }
A57=$(printf 'a%.0s' $(seq 1 57))
check "a changed scalar default is listed"          "replicas: 1 -> 2"                                  present DEFAULTS_CHANGED
check "a boolean flip is tagged"                    "ingress.enabled: false -> true  [boolean flip]"    present DEFAULTS_CHANGED
check "an unchanged default is not listed"          "metrics.enabled"                                   absent  DEFAULTS_CHANGED
check "a key the base values.yaml sets is not listed" "logLevel"                                        absent  DEFAULTS_CHANGED
check "a key only one env file sets says which"     "cache.size: 1 -> 2  (set in: values-prod.yaml)"    present DEFAULTS_CHANGED
check "a changed list is one row, by its own path"  "probes: <list> -> <list>"                          present DEFAULTS_CHANGED
check "keys inside a list get no rows of their own" "probes[]"                                          absent  DEFAULTS_CHANGED
check "a list whose items change shape is listed"   "np: <list> -> <list>"                              present DEFAULTS_CHANGED
check "an empty list that fills up is listed"       "tolerations: [] -> <list>"                         present DEFAULTS_CHANGED
check "a changed scalar list prints as <list>"      "extraArgs: <list> -> <list>"                       present DEFAULTS_CHANGED
check "a changed block scalar prints as <block>"    "banner: <block> -> <block>"                        present DEFAULTS_CHANGED
check "a credential-like key is redacted"           "db.password: <redacted> -> <redacted>"             present DEFAULTS_CHANGED
check "a long value is shortened"                   "motd: ${A57}... ->"                                present DEFAULTS_CHANGED
check "quoting alone is not a change"               "port:"                                             absent  DEFAULTS_CHANGED
check "~ and null are the same"                     "mode:"                                             absent  DEFAULTS_CHANGED
check "an added default is not a changed one"       "pullPolicy"                                        absent  DEFAULTS_CHANGED
check "summary counts changed and flipped"          "defaults_changed=10 defaults_flipped=1"             present
n=$((n + 1)); if printf '%s\n' "$OUT" | grep -qE 'oldpw1|newpw2'; then fail=$((fail + 1)); echo "FAIL: a changed credential default leaked"; fi
# A user list replaces the default list, and a scalar replaces the map under it.
OUT=$(bash "$VD" --old "$C/old.yaml" --new "$C/new.yaml" --prefix app --user "$C/values-list.yaml" 2>&1)
check "a list the user sets is not listed"          "probes"                                            absent  DEFAULTS_CHANGED
check "a key under a map the user nulls is not listed" "ingress.enabled"                                absent  DEFAULTS_CHANGED
check "the rest is still listed"                    "replicas: 1 -> 2"                                  present DEFAULTS_CHANGED
# A flow map the user writes is merged like any map: only the keys it names are set.
OUT=$(bash "$VD" --old "$C/old.yaml" --new "$C/new.yaml" --prefix app --user "$C/values-flow.yaml" 2>&1)
check "a key a flow map does not name is listed"    "ingress.enabled: false -> true"                    present DEFAULTS_CHANGED
check "a key a flow map names is not listed"        "cache.size"                                        absent  DEFAULTS_CHANGED
# Nested flow maps are merged too: only the full paths they spell out are set.
OUT=$(bash "$VD" --old "$C/nest-old.yaml" --new "$C/nest-new.yaml" --user "$C/nest-user.yaml" 2>&1)
check "a sibling a nested flow map does not name is listed" "ingress.service.port: 80 -> 8080"          present DEFAULTS_CHANGED
check "the key a nested flow map names is not listed" "ingress.service.type"                            absent  DEFAULTS_CHANGED
check "a quoted key in a flow map is read"          "ingress.className"                                 absent  DEFAULTS_CHANGED
# A flow map written at the --prefix root itself is read the same way.
OUT=$(bash "$VD" --old "$C/old.yaml" --new "$C/new.yaml" --prefix app --user "$C/values-root.yaml" 2>&1)
check "a key a root flow map names is not listed"   "cache.size"                                        absent  DEFAULTS_CHANGED
check "a key a root flow map leaves out is listed"  "replicas: 1 -> 2"                                  present DEFAULTS_CHANGED
# A blank line inside a block is part of it; blank lines after its last line are not.
OUT=$(bash "$VD" --old "$C/blank-old.yaml" --new "$C/blank-new.yaml" 2>&1)
check "a blank line removed inside a block is listed" "inner: <block> -> <block>"                       present DEFAULTS_CHANGED
check "a trailing blank line is not a change"       "tail:"                                             absent  DEFAULTS_CHANGED
# A values file with no keys under --prefix still counts as one that does not set the key.
OUT=$(bash "$VD" --old "$C/old.yaml" --new "$C/new.yaml" --prefix app --user "$C/values-dev.yaml" --user "$C/values-prod.yaml" 2>&1)
check "a file with nothing under the prefix counts" "cache.size: 1 -> 2  (set in: values-prod.yaml)"    present DEFAULTS_CHANGED
# Quotes are kept around true/false/null: "false" is a non-empty string, so it is truthy.
OUT=$(bash "$VD" --old "$C/quote-old.yaml" --new "$C/quote-new.yaml" 2>&1)
check "a quoted false that becomes false flips"     'flag: "false" -> false  [boolean flip]'            present DEFAULTS_CHANGED
check "a quoted null that becomes null is listed"   'mode: "null" -> null'                              present DEFAULTS_CHANGED
check "a quoted number that loses its quotes is not" "port:"                                            absent  DEFAULTS_CHANGED
# A tab inside a value stays part of it, so text after the tab is still compared.
OUT=$(bash "$VD" --old "$C/tab-old.yaml" --new "$C/tab-new.yaml" 2>&1)
check "a block that differs after a tab is listed"  "script: <block> -> <block>"                        present DEFAULTS_CHANGED
# A block's style and chomping are part of its value.
OUT=$(bash "$VD" --old "$C/style-old.yaml" --new "$C/style-new.yaml" 2>&1)
check "a block that changes | to > is listed"       "fold: <block> -> <block>"                          present DEFAULTS_CHANGED
check "a block that changes its chomping is listed" "chomp: <block> -> <block>"                         present DEFAULTS_CHANGED
check "a block with the same indicator is not"      "same:"                                             absent  DEFAULTS_CHANGED
# NEW_OPTIONS: top-most added defaults, scored against the files that configure their parent.
O="${F}/options"
OUT=$(bash "$VD" --old "$O/old.yaml" --new "$O/new.yaml" --prefix app --user "$O/user.yaml" --user "$O/user-prod.yaml" 2>&1)
[ $? -eq 0 ] || { echo "FAIL: values-diff exited non-zero on the new-options fixture"; printf '%s\n' "$OUT"; exit 1; }
check "an option under a configured section is HIGH"  "HIGH ingress.pathType = Prefix  (parent set in: user-prod.yaml)" present NEW_OPTIONS
check "a reliability knob is MEDIUM"                  "MEDIUM podDisruptionBudget.enabled = false"   present NEW_OPTIONS
check "an unused component is LOW"                    "LOW notifications = <map>"                    present NEW_OPTIONS
check "children of an added path are not listed"      "notifications.slack.channel"                  absent  NEW_OPTIONS
check "a list-item option is never HIGH"              "MEDIUM extraContainers[].resources"           present NEW_OPTIONS
check "IDs follow tier order"                         "F1 HIGH"                                      present NEW_OPTIONS
check "summary counts the tiers"                      "options_high=1 options_medium=2 options_low=3" present
check "a key written with no value reads as null"     "LOW schedulerName = null"                     present NEW_OPTIONS
check "a credential-like default is redacted"         "LOW apiToken = <redacted>"                    present NEW_OPTIONS
check "a list that fills up is not a new option"      "extraArgs"                                    absent  NEW_OPTIONS
n=$((n + 1)); if printf '%s\n' "$OUT" | grep -q 'tok-s3cret'; then fail=$((fail + 1)); echo "FAIL: a new credential default leaked"; fi
# --lines and USER_TAGS_DEFAULT_MOVED, on inline fixtures.
LT=$(mktemp -d -t helmup-vd-test.XXXXXX)
trap 'rm -rf "$LT"' EXIT
printf 'a:\n  b: 1\n  list:\n    - name: x\n      v: 1\n    - plain\n  s: |\n    text\n    more: 3\n  after: 2\n' > "$LT/lines.yaml"
OUT=$(bash "$VD" --lines "$LT/lines.yaml" 2>&1)
lcheck() { n=$((n + 1)); if printf '%s\n' "$OUT" | grep -qxF -- "$2"; then :; else fail=$((fail + 1)); echo "FAIL: $1 (wanted '$2')"; fi; }
lcheck "--lines gives a nested key its own line"      "a.b	2"
lcheck "--lines gives a list its key's line"          "a.list	3"
lcheck "--lines gives a list item key the item line"  "a.list[].name	4"
lcheck "--lines gives a scalar list item its line"    "a.list[]	6"
lcheck "--lines counts past a block scalar"           "a.after	10"
n=$((n + 1)); if printf '%s\n' "$OUT" | grep -q 'more'; then fail=$((fail + 1)); echo "FAIL: --lines read a key inside a block scalar"; fi
printf 'x:\n  tag: 1\ny:\n  tag: 1\nz:\n  tag: 1\nw:\n  tag: 5\n' > "$LT/old.yaml"
printf 'x:\n  tag: 2\ny:\n  tag: 2\nz:\n  tag: 2\nw:\n  tag: 5\n' > "$LT/new.yaml"
printf "x:\n  tag: 0\ny:\n  tag: 2\nz:\n  tag: ''\nw:\n  tag: 0\n" > "$LT/user.yaml"
OUT=$(bash "$VD" --old "$LT/old.yaml" --new "$LT/new.yaml" --user "$LT/user.yaml" 2>&1)
check "a pin whose default moved away is listed"      "x.tag: 1 -> 2    pinned 0    ($LT/user.yaml)" present USER_TAGS_DEFAULT_MOVED
check "a pin equal to the new default is not"         "y.tag"                                       absent  USER_TAGS_DEFAULT_MOVED
check "an empty pin is not"                           "z.tag"                                       absent  USER_TAGS_DEFAULT_MOVED
check "a pin whose default did not move is not"       "w.tag"                                       absent  USER_TAGS_DEFAULT_MOVED
n=$((n + 1)); if printf '%s\n' "$OUT" | grep -q '^SUMMARY .* user_tags_moved=1$'; then :; else fail=$((fail + 1)); echo "FAIL: SUMMARY does not end with user_tags_moved=1"; fi
# An option a --user file already sets, or sets a key under, is never offered.
OUT=$(bash "$VD" --old "$O/old.yaml" --new "$O/new.yaml" --prefix app --user "$O/user.yaml" --user "$O/user-set.yaml" 2>&1)
[ $? -eq 0 ] || { echo "FAIL: values-diff exited non-zero on the already-set fixture"; printf '%s\n' "$OUT"; exit 1; }
check "an option one file already sets is not offered"     "ingress.pathType"                              absent  NEW_OPTIONS
check "an option a file sets a key under is not offered"   "notifications"                                 absent  NEW_OPTIONS
check "IDs are numbered after the skip, with no gap"       "F1 MEDIUM extraContainers[].resources = {}"    present NEW_OPTIONS
check "the last ID follows the skip too"                   "F4 LOW schedulerName = null"                   present NEW_OPTIONS
check "summary counts only the options listed"             "options_high=0 options_medium=2 options_low=2" present
# A one-line flow map above an option sets it or configures its parent, at the --prefix root too.
FL="${F}/options-flow"
OUT=$(bash "$VD" --old "$FL/old.yaml" --new "$FL/new.yaml" --prefix app --user "$FL/user-flow.yaml" 2>&1)
[ $? -eq 0 ] || { echo "FAIL: values-diff exited non-zero on the flow-map fixture"; printf '%s\n' "$OUT"; exit 1; }
check "a flow map at the parent sets the option"            "podDisruptionBudget.enabled"                   absent  NEW_OPTIONS
check "a sibling the flow map leaves out is still offered"  "HIGH podDisruptionBudget.maxUnavailable = 1  (parent set in: user-flow.yaml)" present NEW_OPTIONS
check "a flow map that names the option skips it"           "ingress.pathType"                              absent  NEW_OPTIONS
check "a sibling of a flow-map option is HIGH"              "HIGH ingress.className = nginx  (parent set in: user-flow.yaml)" present NEW_OPTIONS
OUT=$(bash "$VD" --old "$FL/old.yaml" --new "$FL/new.yaml" --prefix app --user "$FL/user-root.yaml" 2>&1)
[ $? -eq 0 ] || { echo "FAIL: values-diff exited non-zero on the root flow-map fixture"; printf '%s\n' "$OUT"; exit 1; }
check "a --prefix root flow map sets the option"            "podDisruptionBudget.enabled"                   absent  NEW_OPTIONS
check "a sibling under a root flow map is HIGH"             "HIGH podDisruptionBudget.maxUnavailable = 1  (parent set in: user-root.yaml)" present NEW_OPTIONS
check "a flow map above the parent scores it HIGH"          "HIGH ingress.pathType = Prefix  (parent set in: user-root.yaml)" present NEW_OPTIONS
check "a section the root flow map leaves out is not HIGH"  "LOW controller.metrics.port = 9090"            present NEW_OPTIONS
OUT=$(bash "$VD" --old "$FL/old.yaml" --new "$FL/new.yaml" --user "$FL/user-nested.yaml" 2>&1)
[ $? -eq 0 ] || { echo "FAIL: values-diff exited non-zero on the nested flow-map fixture"; printf '%s\n' "$OUT"; exit 1; }
check "a nested flow map above the parent scores it HIGH"   "HIGH controller.metrics.port = 9090  (parent set in: user-nested.yaml)" present NEW_OPTIONS
check "an option outside the nested flow map is not HIGH"   "LOW ingress.className = nginx"                 present NEW_OPTIONS
# --redact: credentials are hidden by their own key name, never by a parent path.
RED=$(printf 'cert-manager:\n  replicaCount: 2\n  webhook:\n    tlsCert: abc\ndb:\n  password: hunter2\n  host: db.local\napi:\n  key: k1\n  keyName: shown\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck() { n=$((n + 1)); if printf '%s\n' "$RED" | grep -qF -- "$2"; then :; else fail=$((fail + 1)); echo "FAIL: $1 (wanted '$2')"; fi; }
rcheck "a password value is redacted"            "db.password	scalar	<redacted>"
rcheck "a bare 'key' value is redacted"          "api.key	scalar	<redacted>"
rcheck "a cert value is redacted"                "cert-manager.webhook.tlsCert	scalar	<redacted>"
rcheck "a parent named cert-manager is not"      "cert-manager.replicaCount	scalar	2"
rcheck "a non-secret sibling stays visible"      "db.host	scalar	db.local"
rcheck "keyName is not mistaken for a key"       "api.keyName	scalar	shown"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -q 'hunter2'; then fail=$((fail + 1)); echo "FAIL: a secret value leaked"; fi
# --redact on env-style lists: the credential is named by the item's "name", not by the "value" key.
RED=$(printf 'extraEnv:\n  - name: DB_PASSWORD\n    value: envpass1\n  - name: LOG_LEVEL\n    value: debug\nenv:\n  - value: envtoken2\n    name: API_TOKEN\nlone:\n  - value: envlone3\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a list value named by a secret is redacted"     "extraEnv[].value	scalar	<redacted>"
rcheck "a list value named by a plain name is shown"    "extraEnv[].value	scalar	debug"
rcheck "the name may follow the value"                  "env[].value	scalar	<redacted>"
rcheck "a list value with no name beside it is redacted" "lone[].value	scalar	<redacted>"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'envpass1|envtoken2|envlone3'; then fail=$((fail + 1)); echo "FAIL: an env-list secret leaked"; fi
# The name belongs to its own list item, wherever it sits in it, and never to a neighbour.
RED=$(printf 'e:\n  - name: DB_PASSWORD\n    description: x\n    value: seppass4\n  - name: LOG_LEVEL\n    value: debug\n  - name: MODE\n  - value: orphan5\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "another item's plain name does not unmask a value" "e[].value	scalar	debug"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'seppass4|orphan5'; then fail=$((fail + 1)); echo "FAIL: a value took a neighbouring item's name"; fi
# Key spellings beyond the obvious: passphrases, and camelCase *Key fields.
RED=$(printf 'tls:\n  passphrase: pp8\n  encryptionKey: ek9\n  signingKey: sk10\n  keyName: shown\n  monkey: banana\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "keyName still is not a key"                 "tls.keyName	scalar	shown"
rcheck "a word merely ending in key is shown"       "tls.monkey	scalar	banana"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'pp8|ek9|sk10'; then fail=$((fail + 1)); echo "FAIL: a passphrase or camelCase key leaked"; fi
# Credentials named as a token or a connection string, and values that carry one under any name.
RED=$(printf 'env:\n  - name: JWT\n    value: jw11\n  - name: DATABASE_URL\n    value: dburl12\n  - name: SERVICE_URL\n    value: https://svc.local/api\nhook: https://u:pw13@hook.local/x\nhdr: eyJab.eyJcd.sig14\nexternalUrl: https://example.com\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a plain service URL is shown"                "env[].value	scalar	https://svc.local/api"
rcheck "a URL without credentials is shown"          "externalUrl	scalar	https://example.com"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'jw11|dburl12|pw13|sig14'; then fail=$((fail + 1)); echo "FAIL: a token or connection credential leaked"; fi
# Credential assignments inside free text: a JAAS line, a bare list entry, a flag.
RED=$(printf 'kafka:\n  jaas: PlainLoginModule required username="u" password="jp15";\nargs:\n  - DB_PASSWORD=bp16\n  - --token=tk17\n  - --verbose\nnote: password reset is handled by IT\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a plain flag stays visible"                  "args[]	scalar	--verbose"
rcheck "prose that mentions a password is shown"     "note	scalar	password reset is handled by IT"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'jp15|bp16|tk17'; then fail=$((fail + 1)); echo "FAIL: a credential assignment in free text leaked"; fi
# Flow collections are one scalar to the flattener: redacted when they could hold a credential.
RED=$(printf 'flowEnv: [{name: DB_PASSWORD, value: flow6}]\nflowMap: {password: flow7}\nargs: [--verbose, --port=80]\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a flow collection without credentials is shown"   "args	scalar	[--verbose, --port=80]"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'flow6|flow7'; then fail=$((fail + 1)); echo "FAIL: a flow-collection secret leaked"; fi
# A generic leaf is named by its ancestors: credentials.value, secret.data, auth.stringData.
RED=$(printf 'credentials:\n  value: cv21\nsecret:\n  data: sd22\napi:\n  auth:\n    stringData: as23\nauth:\n  enabled: true\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a non-generic leaf under auth is shown"      "auth.enabled	scalar	true"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'cv21|sd22|as23'; then fail=$((fail + 1)); echo "FAIL: a generic leaf under a credential leaked"; fi
# pass as a key, and pass/auth/authorization assignments; words that merely contain them show.
RED=$(printf 'credentials:\n  pass: cp25\n  dbPass: cp26\nargs:\n  - --auth=au27\n  - --bypass=true\n  - --passthrough\nnote: oauth is enabled\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "bypass is not pass"                          "args[]	scalar	--bypass=true"
rcheck "passthrough is not pass"                     "args[]	scalar	--passthrough"
rcheck "oauth prose is shown"                        "note	scalar	oauth is enabled"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'cp25|cp26|au27'; then fail=$((fail + 1)); echo "FAIL: a pass or auth credential leaked"; fi
# Each key of a one-line flow collection is tested like a real key.
RED=$(printf "a: {key: fk30}\nb: [{pass: fp31}]\nc: {'apiKey': fa32}\nd: {replicas: 2, image: nginx}\n" | bash "$VD" --redact --paths /dev/stdin)
rcheck "a flow map without credential keys is shown"  "d	scalar	{replicas: 2, image: nginx}"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'fk30|fp31|fa32'; then fail=$((fail + 1)); echo "FAIL: a short credential key in a flow map leaked"; fi
# A credential flag and its value as separate list items, or space-separated in one string.
RED=$(printf 'args:\n  - --password\n  - sp45\n  - --port\n  - "8080"\ncmd: --password sp47 --verbose\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "the flag itself is shown"                    "args[]	scalar	--password"
rcheck "a non-credential flag's value is shown"      'args[]	scalar	"8080"'
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'sp45|sp47'; then fail=$((fail + 1)); echo "FAIL: a separated credential flag value leaked"; fi
# A flow mapping's value key in any YAML quoting.
RED=$(printf "a: {'value': 'sq18'}\nb: {\"value\": \"dq19\"}\nc: {value: pl20}\n" | bash "$VD" --redact --paths /dev/stdin)
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'sq18|dq19|pl20'; then fail=$((fail + 1)); echo "FAIL: a quoted flow-mapping value leaked"; fi
# Acronym-cased and run-together credential suffixes; words that merely end in key or pass show.
RED=$(printf 'DBPass: ac89\nSSHKey: ac90\nsigningkey: lk91\nkeystorepass: lk92\nenv:\n  - name: DBPASS\n    value: ev93\nbypass: on\nmonkey: banana\ncompass: north\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "bypass is shown"                             "bypass	scalar	on"
rcheck "monkey is shown"                             "monkey	scalar	banana"
rcheck "compass is shown"                            "compass	scalar	north"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'ac89|ac90|lk91|lk92|ev93'; then fail=$((fail + 1)); echo "FAIL: an acronym or run-together credential key leaked"; fi
# A flow sequence with a credential --flag=value, or a bare credential flag before its value.
RED=$(printf 'a: [--api-key=fe108]\nb: [--signing-key, fe109]\nc: [--verbose, --port=80]\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a flow of plain flags is shown"              "c	scalar	[--verbose, --port=80]"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'fe108|fe109'; then fail=$((fail + 1)); echo "FAIL: a credential flag in a flow sequence leaked"; fi
# A quoted credential flag in a block list makes the next item its value.
RED=$(printf 'args:\n  - \x27--password\x27\n  - bq122\n  - "--verbose"\n  - shown123\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "the item after a quoted plain flag is shown"  "args[]	scalar	shown123"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -q bq122; then fail=$((fail + 1)); echo "FAIL: the item after a quoted credential flag leaked"; fi
# A credential --flag=value inside a scalar; an env value whose name is blank, null or missing.
RED=$(printf 'extra: "--key=Kv133 --port=80"\nsq: \x27--api-key=Kv140\x27\nplain: "--port=80"\nenv:\n  - name: ""\n    value: Ev137\n  - name: null\n    value: Ev138\n  - value: Ev139\n  - name: LOG_LEVEL\n    value: debug\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a plain --flag=value scalar is shown"         'plain	scalar	"--port=80"'
rcheck "an env value with a plain name is shown"      "env[].value	scalar	debug"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'Kv133|Kv140|Ev137|Ev138|Ev139'; then fail=$((fail + 1)); echo "FAIL: a --key= scalar or an unnamed env value leaked"; fi
# A credential flag's dash-led value, and a quoted scalar that opens with the flag.
RED=$(printf 'cmd: --password -Dash146 --verbose\nq: "--token Q147 --port 80"\nopts: --auth -v\n' | bash "$VD" --redact --paths /dev/stdin)
rcheck "a credential flag before a short option is shown" "opts	scalar	--auth -v"
n=$((n + 1)); if printf '%s\n' "$RED" | grep -qE 'Dash146|Q147'; then fail=$((fail + 1)); echo "FAIL: a dash-led or quoted credential flag value leaked"; fi

echo ""
if [ "$fail" -eq 0 ]; then echo "RESULT: PASS — $n check(s)"; exit 0; fi
printf '%s\n' "$OUT"
echo "RESULT: FAIL — $fail of $n check(s)"; exit 1
