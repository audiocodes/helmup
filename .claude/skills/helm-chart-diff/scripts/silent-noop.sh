#!/usr/bin/env bash
# silent-noop.sh — list operator overrides the target chart drops or never declares, at any depth.
# Usage: bash silent-noop.sh <operator-values> <deployed> <target> [<root>]
# <deployed> and <target> are values.yaml files, or chart dirs composed with their vendored subcharts.
# Portability: macOS /bin/bash 3.2 and BSD userland. Exit 0 walked, 2 NOT CHECKED (on stdout).
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 - "${1:-}" "${2:-}" "${3:-}" "${4:-}" "$HERE" <<'PY'
import os, sys
sys.dont_write_bytecode = True
try:
    import yaml
except ImportError:
    print("SILENT NO-OP CHECK: NOT CHECKED (PyYAML unavailable in this image)")
    sys.exit(2)
def not_checked(why):
    print(f"SILENT NO-OP CHECK: NOT CHECKED ({why})")
    sys.exit(2)
def load(p, side):
    if not p: not_checked(f"{side}: not resolved")
    try:
        with open(p) as f: d = yaml.safe_load(f)
    except FileNotFoundError:
        not_checked(f"{side} {p}: file not found")
    except Exception as e:
        not_checked(f"{side} {p}: {type(e).__name__}: {' '.join(str(e).split())}")
    if d is None: return {}                      # an empty file is a true zero, not a gap
    if not isinstance(d, dict): not_checked(f"{side} {p}: top level is a {type(d).__name__}, not a mapping")
    return d
def load_tree(p, side):
    global chartvalues
    if not (p and os.path.isdir(p)): return load(p, side), [], {}
    sys.path.insert(0, sys.argv[5])
    import chartvalues
    try:
        return chartvalues.compose(p)
    except chartvalues.ChartValuesError as e:
        not_checked(f"{side} {e.path}: {e.reason}")
user = load(sys.argv[1], "operator values file")
old, old_rows, old_glob = load_tree(sys.argv[2], "deployed chart values")
new, new_rows, new_glob = load_tree(sys.argv[3], "target chart values")
if not new: not_checked(f"target chart values {sys.argv[3]}: empty")
root = sys.argv[4]
if root and user and not isinstance(user.get(root), dict):
    not_checked(f"operator values file {sys.argv[1]}: no '{root}' block")
def sub(m, k): return m[k] if isinstance(m.get(k), dict) else {}
skipped = sum(1 for k in user if k not in (root, "global")) if root else 0
wglob = sub(user, "global") if root else {}      # helm copies the wrapper's global into the dependency
if root:
    old_glob = {}                                # the root's own subcharts only, not wrapper siblings
    for r in old_rows:
        if not r[0].startswith(root + "."): continue
        n = old
        for k in r[0].split("."): n = sub(n, k)
        if isinstance(n.get("global"), dict): old_glob = chartvalues.merge(old_glob, n["global"])
    user, old = sub(user, root), sub(old, root)
# a subchart's global default is declared for the operator's top-level global
if old_glob: old = chartvalues.merge({"global": old_glob}, old, True)
if new_glob: new = chartvalues.merge({"global": new_glob}, new, True)
leaves = {}
def index(m, path=()):
    for k, v in m.items():
        p = path + (str(k),)
        leaves.setdefault(str(k), []).append(".".join(p))
        if isinstance(v, dict) and v: index(v, p)
index(new)
def empty(v): return v is None or (isinstance(v, (dict, list)) and not v)
removed, never = [], []
def walk(u, o, n, path=(), pre=None):
    for k, uv in u.items():
        p = path + (str(k),)
        if empty(uv): continue                   # "accept whatever the chart declares here"
        oh, nh = k in o, k in n
        if isinstance(uv, dict) and (oh or nh) \
           and (not oh or isinstance(o[k], dict)) and (not nh or isinstance(n[k], dict)):
            walk(uv, sub(o, k), sub(n, k), p, pre); continue
        key = ".".join((((root,) if root else ()) if pre is None else pre) + p)
        if oh and not nh: removed.append(key)
        elif not oh and not nh: never.append((key, sorted(leaves.get(str(k), []))))
walk(user, old, new)
if wglob:
    kept = len(never)                            # a global the dependency lacks may be the wrapper's own
    walk(wglob, sub(old, "global"), sub(new, "global"), ("global",), ())
    del never[kept:]
print(f"=== Silent No-Op Check: {len(removed)} removed by upgrade, {len(never)} never declared ===")
if skipped:
    print(f"  NOT COMPARED: {skipped} key(s) outside the '{root}' block — "
          "they belong to the wrapper chart, not the upgraded dependency")
line = chartvalues.subcharts_line(old_rows, new_rows, root) if old_rows or new_rows else ""
if line: print("  " + line)
for k in sorted(removed): print(f"  REMOVED BY UPGRADE: {k}")
for k, sim in sorted(never):
    print(f"  NEVER DECLARED: {k}" + (f"  similarPaths: {', '.join(sim)}" if sim else ""))
PY
