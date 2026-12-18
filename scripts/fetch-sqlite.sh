#!/bin/sh
# fetch-sqlite.sh — pin, verify and unpack the SQLite amalgamation for wirthy.
#
# The deps/ convention (deps/README.md): pin a revision you can patch, checksum
# it, and keep the fetch script as the assertion that the tree carries the
# expected code — never a `sed` patch applied at build time.
#
# Nothing here is committed: deps/ is gitignored. This script is the
# reproducible path from a clean checkout to deps/sqlite3/sqlite3.c.
#
# WHY A VENDORED AMALGAMATION (Cache_v1.SPEC.md decision 17): the cache's disk
# mode and the queue's durability both need SQLite with a KNOWN version. Linking
# the host's libsqlite3 would mean the behaviour of WAL, the busy handler and
# the on-disk format depended on whatever the machine happened to have. A static
# archive built from a pinned amalgamation means one version everywhere, and no
# SQLDB / dlopen / runtime .so.
#
# NOT YET BUILT HERE: the link line below (one object, archive it, then
#   -Fl<dir> -k<dir>/libsqlite3.a) is the shape hildi's Makefile uses, quoted
#   from it - this repo has not compiled sqlite3.c or linked it yet.
# -Fl is required as well as -k: the binding declares `external 'sqlite3'`,
# which makes the linker emit -lsqlite3 — and without a library path that
# resolves against the host's libsqlite3, defeating the whole point. (Same trap
# hildi's Makefile documents.)
set -eu

VERSION=3.53.4
AMALGAMATION=3530400
YEAR=2026
URL="https://www.sqlite.org/${YEAR}/sqlite-amalgamation-${AMALGAMATION}.zip"
# Pinned: a changed upstream tarball is a changed dependency, and this must fail
# loudly rather than silently accept it.
SHA256=1e71ddf93849c6a6ecf58b827c0692073d2dd7ee40196158068f7b29f422e87d

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DEPS="$ROOT/deps"
SRC="$DEPS/sqlite3"
ZIP="$DEPS/sqlite-amalgamation-${AMALGAMATION}.zip"

mkdir -p "$DEPS"

if [ ! -f "$ZIP" ]; then
  echo "fetching sqlite amalgamation ${VERSION}..."
  curl -fsSL -o "$ZIP" "$URL"
fi

echo "$SHA256  $ZIP" | sha256sum -c - >/dev/null 2>&1 || {
  echo "fetch-sqlite: CHECKSUM MISMATCH for $ZIP" >&2
  echo "  expected $SHA256" >&2
  echo "  got      $(sha256sum "$ZIP" | cut -d' ' -f1)" >&2
  echo "Refusing to build a dependency that is not the one pinned." >&2
  exit 1
}

mkdir -p "$SRC"
rm -rf "$SRC/.unpack"
mkdir -p "$SRC/.unpack"
unzip -q -o "$ZIP" -d "$SRC/.unpack"
# Only the three sources the binding needs. shell.c is the CLI, not ours.
cp "$SRC/.unpack/sqlite-amalgamation-${AMALGAMATION}/sqlite3.c" "$SRC/"
cp "$SRC/.unpack/sqlite-amalgamation-${AMALGAMATION}/sqlite3.h" "$SRC/"
cp "$SRC/.unpack/sqlite-amalgamation-${AMALGAMATION}/sqlite3ext.h" "$SRC/"
rm -rf "$SRC/.unpack"

# Record what was unpacked, so `make` can tell a stale tree from a fresh one.
echo "${VERSION}" > "$SRC/VERSION"

echo "sqlite ${VERSION} unpacked into deps/sqlite3"
