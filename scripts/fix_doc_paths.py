#!/usr/bin/env python3
"""Update src/.../Unit.pas references in docs, AGENTS.md and Makefile after the
Wirthy. rename.

Only rewrites a path when the referenced file no longer exists and the renamed
one does - so a doc that cites a unit which was never there, or cites tests/
(which were NOT renamed), is left alone.
"""
import os
import re
import sys

PAT = re.compile(r"\b(src/[a-z]+/)([A-Za-z][A-Za-z0-9_.]*)\.pas\b")


def main():
    roots = sys.argv[1:] or ["docs", "AGENTS.md", "Makefile"]
    files = []
    for r in roots:
        if os.path.isfile(r):
            files.append(r)
        else:
            for dp, _dn, fns in os.walk(r):
                for fn in fns:
                    if fn.endswith(".md"):
                        files.append(os.path.join(dp, fn))
    changed = 0
    for path in files:
        with open(path, encoding="utf-8", errors="replace") as f:
            text = f.read()

        def repl(m):
            old = m.group(1) + m.group(2) + ".pas"
            if os.path.exists(old):
                return m.group(0)          # still there - nothing to do
            new = m.group(1) + "Wirthy." + m.group(2) + ".pas"
            if os.path.exists(new):
                return new
            return m.group(0)              # a unit that never existed

        new_text = PAT.sub(repl, text)
        if new_text != text:
            with open(path, "w", encoding="utf-8") as f:
                f.write(new_text)
            changed += 1
    print("updated %d files" % changed)


if __name__ == "__main__":
    main()
