# chartvalues.py — compose a chart's values.yaml with its vendored subcharts' defaults.
# Imported by changed-defaults.sh and silent-noop.sh after they set sys.dont_write_bytecode.
# Needs PyYAML. Reads directories and .tgz archives in memory; writes nothing.
import io
import os
import tarfile
import zlib

import yaml

MAX_ARCHIVE_BYTES = 64 * 1024 * 1024
MAX_DEPTH = 16


class ChartValuesError(Exception):
    def __init__(self, path, reason):
        Exception.__init__(self, path, reason)
        self.path, self.reason = path, reason


def _why(e):
    return type(e).__name__ + ": " + " ".join(str(e).split())


def _is_chart_file(segs):
    # values.yaml and Chart.yaml, or a charts/ subchart (dir or .tgz) holding them, at any depth
    while True:
        if len(segs) == 1:
            return segs[0] in ("values.yaml", "Chart.yaml")
        if len(segs) == 2 and segs[0] == "charts" and segs[1].endswith(".tgz"):
            return True
        if len(segs) >= 3 and segs[0] == "charts":
            segs = segs[2:]
            continue
        return False


def _read(path, limit=None):
    try:
        with open(path, "rb") as f:
            data = f.read() if limit is None else f.read(limit + 1)
    except OSError as e:
        raise ChartValuesError(path, _why(e))
    if limit is not None and len(data) > limit:
        raise ChartValuesError(path, "archive file size exceeds the %d byte limit" % MAX_ARCHIVE_BYTES)
    return data


def _collect_dir(root, budget):
    out = {}

    def scan(d, rel, depth):
        if depth > MAX_DEPTH:
            raise ChartValuesError(d, "subcharts nested deeper than %d levels" % MAX_DEPTH)
        for name in ("values.yaml", "Chart.yaml"):
            p = os.path.join(d, name)
            if os.path.islink(p):
                raise ChartValuesError(p, "symlink not followed")
            if os.path.isfile(p):
                out[rel + name] = (_read(p), p)
        cd = os.path.join(d, "charts")
        if os.path.islink(cd):
            raise ChartValuesError(cd, "symlink not followed")
        if not os.path.isdir(cd):
            return
        for e in sorted(os.listdir(cd)):
            if e.startswith("._"):
                continue
            p = os.path.join(cd, e)
            if os.path.islink(p):
                raise ChartValuesError(p, "symlink not followed")
            if os.path.isdir(p):
                scan(p, rel + "charts/" + e + "/", depth + 1)
            elif e.endswith(".tgz") and os.path.isfile(p):
                data = _read(p, max(budget[0], 0))
                budget[0] -= len(data)
                out[rel + "charts/" + e] = (data, p)

    scan(root, "", 0)
    return out


def _gunzip(data, disp, budget):
    # every inflated byte is charged before tarfile parses it, extension headers included
    out = io.BytesIO()
    while data:
        d = zlib.decompressobj(31)
        while True:
            chunk = d.decompress(data, 65536)
            data = d.unconsumed_tail
            budget[0] -= len(chunk)
            if budget[0] < 0:
                raise ChartValuesError(disp, "decompressed size exceeds %d bytes" % MAX_ARCHIVE_BYTES)
            out.write(chunk)
            if d.eof:
                break
            if not chunk and not data:
                raise ChartValuesError(disp, "not a readable chart archive: gzip stream ended early")
        data = d.unused_data.lstrip(b"\0")
    return out.getvalue()


def _read_archive(data, disp, budget):
    out, top = {}, ""
    try:
        tf = tarfile.open(fileobj=io.BytesIO(_gunzip(data, disp, budget)), mode="r:")
        for m in tf:
            if not m.isfile():
                continue
            segs = [s for s in m.name.split("/") if s not in ("", ".")]
            if len(segs) < 2 or any(s.startswith("._") for s in segs) or not _is_chart_file(segs[1:]):
                continue
            top = top or segs[0]
            out["/".join(segs[1:])] = (tf.extractfile(m).read(), disp + "!/" + "/".join(segs))
    except (tarfile.TarError, OSError, EOFError, zlib.error) as e:
        raise ChartValuesError(disp, "not a readable chart archive: " + _why(e))
    return out, top


def _load(entry, required, path):
    if entry is None:
        if required:
            raise ChartValuesError(path, "file not found")
        return {}
    data, disp = entry
    try:
        d = yaml.safe_load(io.StringIO(data.decode("utf-8")))
    except Exception as e:
        raise ChartValuesError(disp, _why(e))
    if d is None:
        return {}
    if not isinstance(d, dict):
        raise ChartValuesError(disp, "top level is a %s, not a mapping" % type(d).__name__)
    return d


def merge(base, over, drop=False):
    # drop: a null in over removes the key base declares, as helm does for a parent over a subchart.
    out = dict(base)
    for k, v in over.items():
        if drop and v is None and k in out:
            del out[k]
        elif isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = merge(out[k], v, drop)
        else:
            out[k] = v
    return out


def _children(files, source, budget):
    dirs, tgzs = {}, {}
    for rel in sorted(files):
        segs = rel.split("/")
        if segs[0] != "charts":
            continue
        if len(segs) == 2:
            tgzs[segs[1]] = files[rel]
        else:
            dirs.setdefault(segs[1], {})["/".join(segs[2:])] = files[rel]
    kids = []
    for d in sorted(dirs):
        name = _load(dirs[d].get("Chart.yaml"), False, "").get("name") or d
        kids.append((str(name), dirs[d], source + "charts/" + d))
    seen = set(k[0] for k in kids)
    for f in sorted(tgzs):
        sub, top = _read_archive(tgzs[f][0], tgzs[f][1], budget)
        name = str(_load(sub.get("Chart.yaml"), False, "").get("name") or top or f[:-4])
        if name not in seen:
            kids.append((name, sub, source + "charts/" + f))
    return kids


def _compose(files, here, source, budget, depth, required):
    if depth > MAX_DEPTH:
        raise ChartValuesError(here, "subcharts nested deeper than %d levels" % MAX_DEPTH)
    values = _load(files.get("values.yaml"), required, os.path.join(here, "values.yaml"))
    chart = _load(files.get("Chart.yaml"), False, "")
    deps = chart.get("dependencies")
    deps = [d for d in deps if isinstance(d, dict)] if isinstance(deps, list) else []
    tree, rows, glob = {}, [], {}
    for name, sub, sub_source in _children(files, source, budget):
        keys = []
        for d in deps:
            if str(d.get("name")) == name:
                key = str(d.get("alias") or d.get("name"))
                if key not in [k[0] for k in keys]:
                    keys.append((key, str(d.get("condition") or "")))
        sub_tree, sub_rows, sub_glob, version = _compose(sub, here, sub_source + "/", budget, depth + 1, False)
        for key, cond in keys or [(name, "")]:
            tree = merge(tree, {key: sub_tree})
            rows.append((key, sub_source, version, cond))
            rows.extend((key + "." + r[0],) + r[1:] for r in sub_rows)
        if isinstance(sub_tree.get("global"), dict):
            glob = merge(glob, sub_tree["global"])
        glob = merge(glob, sub_glob)
    version = chart.get("version")
    return merge(tree, values, True), rows, glob, "" if version is None else str(version)


def compose(chart_dir):
    # Returns (tree, rows, globals_union): the chart's values over its subcharts' defaults,
    # one (dotted key, source, version, condition) row per subchart, and their `global` defaults.
    budget = [MAX_ARCHIVE_BYTES]
    files = _collect_dir(chart_dir, budget)
    tree, rows, glob, _ = _compose(files, chart_dir, "", budget, 0, True)
    return tree, sorted(rows), glob


def subcharts_line(old_rows, new_rows, root=""):
    # The SUBCHARTS: header for two compose() row lists, or "" when neither side has a subchart.
    # With root, old rows nest under it and the root's own row is the chart itself, not a subchart.
    old = {}
    for r in old_rows:
        if not root:
            old[r[0]] = r[1:]
        elif r[0].startswith(root + "."):
            old[r[0][len(root) + 1:]] = r[1:]
    new = dict((r[0], r[1:]) for r in new_rows)

    def side(r):
        return (r[0] + " " + r[1]).strip()

    parts = []
    for key in sorted(set(old) | set(new)):
        o, n = old.get(key), new.get(key)
        if o and n and o[0] == n[0] and o[1] != n[1]:
            what = "%s %s -> %s" % (n[0], o[1], n[1])
        elif o and n:
            what = side(n) if o[:2] == n[:2] else side(o) + " -> " + side(n)
        elif n:
            what = "added, " + side(n)
        else:
            what = "removed, " + side(o)
        cond = (n or o)[2]
        parts.append("%s (%s%s)" % ((root + "." if root else "") + key, what, ", condition: " + cond if cond else ""))
    return "SUBCHARTS: " + ", ".join(parts) if parts else ""
