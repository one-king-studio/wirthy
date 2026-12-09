#!/bin/sh
# fetch-mbedtls.sh — pin, verify and build mbedTLS for wirthy.
#
# The deps/ convention (deps/README.md): pin a revision you can patch, checksum
# it, and keep the fetch script as the assertion that the tree carries the
# expected code — never a `sed` patch applied at build time.
#
# Nothing here is committed: deps/ is gitignored. This script is the
# reproducible path from a clean checkout to the static archives.
#
# VERIFIED on FPC 3.3.1 / x86-64: builds three archives and links with
#   {$linklib mbedtls}{$linklib mbedx509}{$linklib mbedcrypto}
# `-k-lmbedtls` does NOT work (archive ordering); see docs/features/Tls.
set -eu

VERSION=3.6.7
URL="https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-${VERSION}/mbedtls-${VERSION}.tar.bz2"
# Pinned: a changed upstream tarball is a changed dependency, and this must fail
# loudly rather than silently accept it.
SHA256=a7e8bcbec0e6f761b4af24f25677626b35f762f68eef79c08677a363212d11f6

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
DEPS="$ROOT/deps"
SRC="$DEPS/mbedtls-${VERSION}"
TARBALL="$DEPS/mbedtls-${VERSION}.tar.bz2"

mkdir -p "$DEPS"

if [ ! -f "$TARBALL" ]; then
  echo "fetching mbedtls ${VERSION}..."
  curl -fsSL -o "$TARBALL" "$URL"
fi

echo "$SHA256  $TARBALL" | sha256sum -c - >/dev/null 2>&1 || {
  echo "fetch-mbedtls: CHECKSUM MISMATCH for $TARBALL" >&2
  echo "  expected $SHA256" >&2
  echo "  got      $(sha256sum "$TARBALL" | cut -d' ' -f1)" >&2
  echo "Refusing to build a dependency that is not the one pinned." >&2
  exit 1
}
echo "checksum ok"

if [ ! -d "$SRC" ]; then
  tar xf "$TARBALL" -C "$DEPS"
fi

# Static archives only: no shared object, no runtime dependency.
if [ ! -f "$SRC/library/libmbedcrypto.a" ]; then
  echo "building static libraries..."
  make -C "$SRC" -j"$(nproc 2>/dev/null || echo 2)" lib >/dev/null
fi

for a in libmbedtls.a libmbedx509.a libmbedcrypto.a; do
  [ -f "$SRC/library/$a" ] || { echo "missing $a" >&2; exit 1; }
done

echo "ok: $SRC/library/{libmbedtls,libmbedx509,libmbedcrypto}.a"
