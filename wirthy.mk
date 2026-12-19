# wirthy.mk — the consumer surface for vendoring wirthy into an application.
#
# Wirthy is a batteries-included runtime you vendor WHOLE (a git submodule is
# enough) and then pick libraries from. A consumer writes:
#
#   include $(WIRTHY_DIR)/wirthy.mk
#   WIRTHY_LDFLAGS := $(call wirthy-fu,http log) $(WIRTHY_TLS_LDFLAGS)
#
# and gets the closure of those libraries over the one-way dependency table.
#
# THIS FILE HOLDS THE ONLY COPY OF THAT TABLE. It is the order the build uses,
# the order tests/TestArchitecture.pas enforces, and the order the documentation
# points at. Three hand-maintained copies of one ladder is how `src/net` came to
# be missing from the docs while the Makefile and the gate both had it.
#
# See docs/guidelines/architecture.md for the rule and
# docs/design/batteries-and-drivers.md for what the split means.

# Where wirthy lives. Derived from this file's own location so a submodule at
# any path works without configuration; override it to point elsewhere.
WIRTHY_DIR ?= $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))

# THE ONE-WAY TABLE, leaf-most first. A library may use the ones BEFORE it and
# nothing after. Index 0 (`async`) uses nothing of ours; the last may use
# anything. One word per library, and the names are the directory names under
# src/.
WIRTHY_LIBS := async support net container work config log events cluster \
               cache queue validation storage database session auth view http \
               server

WIRTHY_SRC ?= $(WIRTHY_DIR)/src

# --- the closure ----------------------------------------------------------
#
# A library may use anything above it, so the closure of a REQUESTED set is the
# table truncated at the LAST member of that set that appears in it: asking for
# `http` brings async..http, asking for `log cache` brings async..cache.
#
# _wirthy_walk TABLE REQUESTED: emit table words until REQUESTED is exhausted,
# removing each emitted word from REQUESTED as it goes.
_wirthy_walk = $(if $(strip $(2)),$(if $(1),$(firstword $(1)) \
  $(call _wirthy_walk,$(wordlist 2,$(words $(1)),$(1)), \
    $(filter-out $(firstword $(1)),$(2)))))

# $(call wirthy-closure,lib lib ...) -> the libraries those need, in order.
wirthy-closure = $(call _wirthy_walk,$(WIRTHY_LIBS),$(strip $(1)))

# $(call wirthy-fu,lib lib ...) -> -Fu flags for that closure.
wirthy-fu = $(foreach lib,$(call wirthy-closure,$(1)),-Fu$(WIRTHY_SRC)/$(lib))

# Every library root, in order. What this repo's own build uses, and what a
# consumer that wants the lot (the `server` closure) ends up with.
wirthy-fu-all = $(foreach lib,$(WIRTHY_LIBS),-Fu$(WIRTHY_SRC)/$(lib))

# --- SQLite ---------------------------------------------------------------
#
# The vendored amalgamation is fetched into deps/sqlite3/ by
# scripts/fetch-sqlite.sh and is NOT committed (deps/ is gitignored). Compiled
# to build/lib/libsqlite3.a by `make libsqlite`, and the library path is added
# only when the amalgamation is actually there - a checkout without it must
# still build the memory-only cache.
WIRTHY_SQLITE_DIR ?= $(WIRTHY_DIR)/deps/sqlite3
WIRTHY_SQLITE_LIBDIR ?= $(WIRTHY_DIR)/build/lib
ifneq ($(wildcard $(WIRTHY_SQLITE_DIR)/sqlite3.c),)
WIRTHY_SQLITE_LDFLAGS := -Fl$(WIRTHY_SQLITE_LIBDIR)
else
WIRTHY_SQLITE_LDFLAGS :=
endif

# --- TLS ------------------------------------------------------------------
#
# mbedTLS is fetched into deps/ by scripts/fetch-tls.sh and is NOT committed, so
# the library path is added only when it is actually there. A checkout without
# it must still build the plaintext server.
WIRTHY_MBEDTLS_DIR ?= $(WIRTHY_DIR)/deps/mbedtls-3.6.7/library
ifneq ($(wildcard $(WIRTHY_MBEDTLS_DIR)),)
WIRTHY_TLS_LDFLAGS := -Fl$(WIRTHY_MBEDTLS_DIR)
else
WIRTHY_TLS_LDFLAGS :=
endif
