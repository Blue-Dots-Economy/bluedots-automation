#!/usr/bin/env python3
"""Set dotted keys in a YAML file in place, keeping its comments and every other line.

    VALUES='{"global.s3.bucket": "b", "global.cloud.postgres.host": null}' set-yaml-values.py FILE

A null value removes the key (and any parent left empty). A missing FILE is copied from ../template/<name> next to its folder.
"""
import json, os, re, shutil, stat, sys

def indent_of(l): return len(l) - len(l.lstrip(" "))
def is_content(l): return l.strip() != "" and not l.lstrip().startswith("#")

def block_end(lines, i, ind):
    j = i + 1
    while j < len(lines) and (not is_content(lines[j]) or indent_of(lines[j]) > ind): j += 1
    while j > i + 1 and not is_content(lines[j - 1]): j -= 1  # trailing blanks/comments belong to what follows
    return j

def find(lines, start, end, ind, key):
    pat = re.compile(r"^ {%d}%s:(\s|$)" % (ind, re.escape(key)))
    return next((i for i in range(start, end) if pat.match(lines[i])), None)

def child_indent(lines, i, end, ind):
    return next((indent_of(lines[j]) for j in range(i + 1, end) if is_content(lines[j])), ind + 2)

def set_path(lines, path, val):
    keys = path.split(".")
    start, end, ind, chain = 0, len(lines), 0, []
    for n, k in enumerate(keys):
        i = find(lines, start, end, ind, k)
        if i is None:
            if val is None: return
            out = []
            for m, kk in enumerate(keys[n:]):
                last = n + m == len(keys) - 1
                out.append(" " * (ind + 2 * m) + kk + ":" + (" " + json.dumps(val) if last else ""))
            lines[end:end] = out
            return
        chain.append(i)
        if n == len(keys) - 1:
            if val is None:
                lines[i:block_end(lines, i, ind)] = []
                for p in reversed(chain[:-1]):  # drop parents left with no content
                    pe = block_end(lines, p, indent_of(lines[p]))
                    if not any(is_content(l) for l in lines[p + 1:pe]) and indent_of(lines[p]) > 0: lines[p:pe] = []
                    else: break
                return
            m = re.match(r"^(\s*%s:\s*)(\"(?:[^\"\\]|\\.)*\"|'[^']*'|[^#\s][^#]*?)?(\s+#.*)?\s*$" % re.escape(k), lines[i])
            if not m: sys.exit(f"cannot set {path}: unexpected line {lines[i]!r}")
            lines[i] = f"{' ' * ind}{k}: {json.dumps(val)}{m.group(3) or ''}"
            return
        end_k = block_end(lines, i, ind)
        ind, start, end = child_indent(lines, i, end_k, ind), i + 1, end_k

def main():
    path = sys.argv[1]
    if not os.path.exists(path):
        tmpl = os.path.join(os.path.dirname(os.path.abspath(path)), "..", "template", os.path.basename(path))
        if not os.path.exists(tmpl): sys.exit(f"{path} is missing and there is no template at {tmpl}")
        shutil.copyfile(tmpl, path); os.chmod(path, stat.S_IRUSR | stat.S_IWUSR)
    values = json.loads(os.environ["VALUES"])
    lines = open(path).read().split("\n")
    for k, v in values.items(): set_path(lines, k, v)
    open(path, "w").write("\n".join(lines))

main()
