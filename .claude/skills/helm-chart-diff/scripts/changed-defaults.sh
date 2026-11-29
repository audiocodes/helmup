#!/usr/bin/env bash
# changed-defaults.sh — list chart defaults that moved between two values.yaml files, at every depth.
# Usage: bash changed-defaults.sh <deployed> <target> [<operator>] [<root>]
# <deployed> and <target> are values.yaml files, or chart dirs composed with their vendored subcharts.
# Portability: macOS /bin/bash 3.2 and BSD userland. Exit 0 walked, 2 NOT CHECKED (on stdout).
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 - "${1:-}" "${2:-}" "${3:-/dev/null}" "${4:-}" "$HERE" <<'PY'
import os, sys
sys.dont_write_bytecode = True
try:
    import yaml
except ImportError:
    print("  CHANGED DEFAULTS: NOT CHECKED (PyYAML unavailable in this image)")
    sys.exit(2)
def load(p, side, optional=False):
    try:
        with open(p) as f: d = yaml.safe_load(f)
    except FileNotFoundError:
        if optional: return {}
        why = "file not found"
    except Exception as e:
        why = type(e).__name__ + ": " + " ".join(str(e).split())
    else:
        if d is None: return {}
        if isinstance(d, dict): return d
        why = "top level is a " + type(d).__name__ + ", not a mapping"
    print(f"  CHANGED DEFAULTS: NOT CHECKED ({side} {p}: {why})")
    sys.exit(2)
def load_tree(p, side):
    global chartvalues
    if not os.path.isdir(p): return load(p, side), []
    sys.path.insert(0, sys.argv[5])
    import chartvalues
    try:
        tree, rows, _ = chartvalues.compose(p)
    except chartvalues.ChartValuesError as e:
        print(f"  CHANGED DEFAULTS: NOT CHECKED ({side} {e.path}: {e.reason})")
        sys.exit(2)
    return tree, rows
old, old_rows = load_tree(sys.argv[1], "deployed chart values")
new, new_rows = load_tree(sys.argv[2], "target chart values")
user = load(sys.argv[3], "operator values file", optional=True)
root = sys.argv[4]
vendored = bool(root) and any(r[0] == root for r in old_rows)
wglob = {}
if root:
    if not isinstance(old.get(root), dict):
        print(f"  CHANGED DEFAULTS: NOT CHECKED (deployed chart values {sys.argv[1]}: no '{root}' block)")
        sys.exit(2)
    if not old[root]:
        print(f"  CHANGED DEFAULTS: NOT CHECKED (deployed chart values {sys.argv[1]}: "
              f"the '{root}' block is empty)")
        sys.exit(2)
    old = old[root]
    if isinstance(user.get(root), dict) and user[root] == old:
        print(f"  CHANGED DEFAULTS: NOT CHECKED (deployed chart values {sys.argv[1]}: "
              f"the '{root}' block is the operator's own values, not chart defaults)")
        sys.exit(2)
    wglob = user["global"] if isinstance(user.get("global"), dict) else {}
    user = user[root] if isinstance(user.get(root), dict) else {}
def has(m, path):
    for i, k in enumerate(path):
        if not isinstance(m, dict) or k not in m: return False
        if i == len(path) - 1: return True
        m = m[k]
    return False
subkeys = set(r[0] for r in new_rows) | set(r[0][len(root) + 1:] if root else r[0] for r in old_rows)
def overridden(p):
    if has(user, p): return True
    # helm copies the parent's global into each subchart, so global.x overrides <sub>.global.x
    for i, k in enumerate(p):
        if k != "global": continue
        at = ".".join(str(x) for x in p[:i])
        if at in subkeys and has(user, ("global",) + p[i + 1:]): return True
        if (at in subkeys or not at) and has(wglob, p[i + 1:]): return True  # the wrapper's own global
    return False
def empty(v): return v is None or (isinstance(v, (dict, list)) and not v)
def populated(v): return isinstance(v, (dict, list)) and bool(v)
def switch(v): return v is None or isinstance(v, bool)
def walk(o, n, path=()):
    for k, nv in (n or {}).items():
        if k not in (o or {}): continue          # new in this upgrade — reported above
        ov, p = o[k], path + (k,)
        if empty(ov) and empty(nv): continue
        if not empty(ov) and not empty(nv) and isinstance(nv, dict) and isinstance(ov, dict):
            walk(ov, nv, p); continue
        if overridden(p): continue               # the operator overrides it — a no-op
        if ov == nv: continue
        dotted = ".".join(str(k) for k in prefix + p)  # p keeps raw keys: has() looks them up
        if switch(ov) and switch(nv) and bool(ov) != bool(nv):
            kind = "BREAKING (boolean flip — turns something on or off)"
        elif empty(ov) != empty(nv) and (populated(ov) or populated(nv)):
            kind = "BREAKING (empty -> populated — a constraint appears)"
        else:
            kind = "ADDITIVE"
        found.append(f"  CHANGED DEFAULT: {dotted}: {ov!r} -> {nv!r}  [{kind}]")
found = []
prefix = (root,) if root else ()
try:
    walk(old, new)
except Exception as e:
    print(f"  CHANGED DEFAULTS: NOT CHECKED (walk failed: {type(e).__name__}: {' '.join(str(e).split())})")
    sys.exit(2)
if root and vendored:
    print(f"  CHANGED DEFAULTS BASIS: the wrapper's values.yaml under '{root}' over the vendored chart's defaults")
elif root:
    print(f"  CHANGED DEFAULTS BASIS: the wrapper's values.yaml under '{root}' — "
          "a value the wrapper pins reads as its old default, "
          "and a default it does not copy is not compared")
line = chartvalues.subcharts_line(old_rows, new_rows, root) if old_rows or new_rows else ""
if line: print("  " + line)
for line in found: print(line)
PY
