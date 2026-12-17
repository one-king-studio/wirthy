#!/usr/bin/env python3
"""Rename ONE library's units into the Wirthy. namespace.

WHY A BATCH AT A TIME. The all-at-once rename touched ~300 files in one go and
nothing could be verified in between. This does one library per run so the tree
can be built and the suite run after every step.

WHAT IT DOES, for the library named on the command line (e.g. `support`):
  1. src/<lib>/<Unit>.pas            -> src/<lib>/Wirthy.<Unit>.pas
     src/<lib>/<Unit>.Test.pas       -> src/<lib>/Wirthy.<Unit>.Test.pas
  2. `unit <Unit>;`                  -> `unit Wirthy.<Unit>;`
  3. every identifier in a `uses` clause across the tree that names one of THIS
     library's units, prefixed with `Wirthy.`

WHAT IT LEAVES ALONE: qualified references (`EventWire.FrameEncode`). Most
`Name.` hits are VARIABLES, not unit qualifiers - `Arena.Init(...)` in the app
and `Resp.Body` in the parser tests share a name with a unit - so a regex here
would corrupt them. They are found by compiling and repaired by
scripts/fix_qualifiers.py, one reported line at a time.
"""
import os
import re
import sys

ROOTS = ["src", "tests", "examples", "apps", "scripts"]
SRC = "src"
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
UNIT_DECL = re.compile(r"^\s*unit\s+([A-Za-z_][A-Za-z0-9_.]*)\s*;",
                       re.MULTILINE | re.IGNORECASE)


def units_of(lib):
    """The unit names declared in src/<lib>, as they are NOW (before renaming)."""
    names = set()
    d = os.path.join(SRC, lib)
    if not os.path.isdir(d):
        return names
    for fn in sorted(os.listdir(d)):
        if not fn.endswith(".pas"):
            continue
        with open(os.path.join(d, fn), encoding="utf-8", errors="replace") as f:
            m = UNIT_DECL.search(f.read())
        if m:
            names.add(m.group(1))
    return names


def skip_comment_or_string(text, i):
    """If i starts a comment or a string literal, return the index past it."""
    n = len(text)
    if text.startswith("{", i):
        j = text.find("}", i + 1)
        return n if j < 0 else j + 1
    if text.startswith("(*", i):
        j = text.find("*)", i + 2)
        return n if j < 0 else j + 2
    if text.startswith("//", i):
        j = text.find("\n", i)
        return n if j < 0 else j + 1
    if text[i] == "'":
        j = i + 1
        while j < n:
            if text[j] == "'":
                if j + 1 < n and text[j + 1] == "'":
                    j += 2
                    continue
                return j + 1
            if text[j] == "\n":
                return j + 1
            j += 1
        return n
    return None


def rewrite_uses(text, names):
    """Prefix unit names in names with Wirthy. inside every `uses` clause."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        nxt = skip_comment_or_string(text, i)
        if nxt is not None:
            out.append(text[i:nxt])
            i = nxt
            continue
        m = IDENT.match(text, i)
        if m and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] in "_.")):
            word = m.group(0)
            if word.lower() == "uses":
                out.append(word)
                i = m.end()
                while i < n:
                    nxt = skip_comment_or_string(text, i)
                    if nxt is not None:
                        out.append(text[i:nxt])
                        i = nxt
                        continue
                    if text[i] == ";":
                        out.append(";")
                        i += 1
                        break
                    mm = IDENT.match(text, i)
                    if mm:
                        tok = mm.group(0)
                        # A token that follows a '.' is part of a qualified name
                        # already (Wirthy.X), so never prefix it again.
                        follows_dot = i > 0 and text[i - 1] == "."
                        if tok in names and not follows_dot:
                            out.append("Wirthy." + tok)
                        else:
                            out.append(tok)
                        i = mm.end()
                        continue
                    out.append(text[i])
                    i += 1
                continue
            out.append(word)
            i = m.end()
            continue
        out.append(text[i])
        i += 1
    return "".join(out)


def rewrite_unit_decl(text):
    def repl(m):
        name = m.group(1)
        if name.startswith("Wirthy."):
            return m.group(0)
        return "unit Wirthy.%s;" % name
    return UNIT_DECL.sub(repl, text, count=1)


def main():
    if len(sys.argv) != 2:
        print("usage: rename_ns_batch.py <library>", file=sys.stderr)
        return 2
    lib = sys.argv[1].strip("/").replace(SRC + "/", "")
    d = os.path.join(SRC, lib)
    if not os.path.isdir(d):
        print("no such library: %s" % d, file=sys.stderr)
        return 2

    names = units_of(lib)
    print("library %s: %d units: %s" % (lib, len(names), ", ".join(sorted(names))))
    if not names:
        return 0

    # 1. The files.
    renamed = []
    for fn in sorted(os.listdir(d)):
        if not fn.endswith(".pas") or fn.startswith("Wirthy."):
            continue
        old = os.path.join(d, fn)
        new = os.path.join(d, "Wirthy." + fn)
        os.rename(old, new)
        renamed.append(new)
        print("renamed %s -> %s" % (old, new))

    # 2. Unit declarations (for ANY file of this library still declaring an
    #    unprefixed name - so a re-run after a partial failure finishes the job)
    #    and uses clauses (everywhere, for the names of this library's units).
    touched = 0
    for root in ROOTS:
        for dirpath, _dirnames, filenames in os.walk(root):
            for fn in filenames:
                if not (fn.endswith(".pas") or fn.endswith(".lpr")):
                    continue
                path = os.path.join(dirpath, fn)
                with open(path, encoding="utf-8", errors="replace") as f:
                    text = f.read()
                new = rewrite_uses(text, names)
                if os.path.dirname(path) == d:
                    m = UNIT_DECL.search(new)
                    if m and m.group(1) in names:
                        new = rewrite_unit_decl(new)
                if new != text:
                    with open(path, "w", encoding="utf-8") as f:
                        f.write(new)
                    touched += 1
    print("rewrote %d files" % touched)
    return 0


if __name__ == "__main__":
    sys.exit(main())
