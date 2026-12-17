#!/usr/bin/env python3
"""Repair qualified unit references broken by the Wirthy. rename.

`EventWire.FrameEncode` was a QUALIFIED UNIT reference while `Arena.Init(...)`
in the app is a local variable of type TArena that happens to share a name with
a unit. A regex cannot tell them apart, so this does not guess: it compiles,
reads the compiler's own "Identifier not found" errors, and rewrites exactly the
qualifier the compiler says it cannot find.

Run it until the compiler reports no unit-name errors.
"""
import re
import subprocess
import sys

FPC = "fpc"
FPCARGS = [
    "-n", "@/home/johnrcui/.fpcenv/current/lib/fpc/etc/fpc.cfg",
    "-Sh", "-vw", "-Sew", "-O-", "-Crtio", "-Sa", "-gl",
]
LIBS = ["async", "support", "net", "container", "work", "config", "log",
        "events", "cluster", "cache", "queue", "validation", "storage",
        "database", "session", "auth", "view", "http", "server"]
ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
TARGET = sys.argv[2] if len(sys.argv) > 2 else "tests/WirthyTests.pas"

ERR = re.compile(r"(\S+\.pas)\((\d+),(\d+)\)\s+(?:Error|Fatal): "
                 r"(?:Identifier not found|Class types|Type mismatch).*?\"([A-Za-z_][A-Za-z0-9_]*)\"")


def names(root):
    out = set()
    import os
    src = os.path.join(root, "src")
    for lib in os.listdir(src):
        d = os.path.join(src, lib)
        if os.path.isdir(d):
            for fn in os.listdir(d):
                if fn.endswith(".pas"):
                    out.add(fn[len("Wirthy."):-len(".pas")] if fn.startswith("Wirthy.") else fn[:-4])
    return out


def compile(root):
    cmd = FPC + " " + " ".join(FPCARGS)
    cmd += " -Fl" + root + "/deps/mbedtls-3.6.7/library"
    for lib in LIBS:
        cmd += " -Fu" + root + "/src/" + lib
    cmd += " -Fu" + root + "/tests -Fu" + root + "/examples"
    cmd += " -FU" + root + "/build/units -FE" + root + "/build/bin"
    cmd += " -o" + root + "/build/bin/wirthy-tests " + root + "/" + TARGET
    p = subprocess.run(cmd, shell=True, capture_output=True, text=True, cwd=root)
    return p.stdout + p.stderr


def main():
    known = names(ROOT)
    fixed = 0
    for round_no in range(60):
        out = compile(ROOT)
        hits = ERR.findall(out)
        if not hits:
            errtail = [l for l in out.splitlines() if "Error:" in l or "Fatal:" in l]
            print("round %d: no unit-qualifier errors left" % round_no)
            for l in errtail[:10]:
                print("  still:", l)
            return 0 if not errtail else 1
        prog = 0
        for path, line_no, col, ident in hits:
            if ident not in known:
                continue
            import os
            full = os.path.join(ROOT, path) if not os.path.isabs(path) else path
            if not os.path.exists(full):
                # fpc prints just the basename for a unit found through -Fu.
                base = os.path.basename(path)
                full = None
                for dirpath, _dn, fns in os.walk(os.path.join(ROOT, "src")):
                    if base in fns:
                        full = os.path.join(dirpath, base)
                        break
                if full is None:
                    for dirpath, _dn, fns in os.walk(ROOT):
                        if "build" in dirpath or "deps" in dirpath:
                            continue
                        if base in fns:
                            full = os.path.join(dirpath, base)
                            break
                if full is None:
                    print("could not locate %s" % path)
                    continue
            with open(full, encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
            i = int(line_no) - 1
            if i >= len(lines):
                continue
            old = lines[i]
            new = re.sub(r"(?<![A-Za-z0-9_.])(?<!Wirthy\.)\b" + re.escape(ident) + r"\.",
                         "Wirthy." + ident + ".", old)
            if new != old:
                lines[i] = new
                with open(full, "w", encoding="utf-8") as f:
                    f.writelines(lines)
                print("fixed %s:%s  %s. -> Wirthy.%s." % (path, line_no, ident, ident))
                fixed += 1
                prog += 1
        if prog == 0:
            print("round %d: %d errors, none a known unit qualifier" % (round_no, len(hits)))
            for path, line_no, _c, ident in hits:
                print("  %s:%s  %s" % (path, line_no, ident))
            return 1
    return 1


if __name__ == "__main__":
    sys.exit(main())
