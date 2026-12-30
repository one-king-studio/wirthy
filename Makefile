# wirthy — developer Makefile
#
#   make            build the server (debug)
#   make test       build & run the fpcunit suite
#   make check      all gates: tests + leak check + library isolation
#   make release    build an optimized server
#   make clean      remove build artifacts
#   make help       show this message
#
# Recipes use '>' rather than a TAB. RECIPEPREFIX (GNU Make >= 3.82) buys us
# that: a Makefile whose indentation cannot be silently mangled by an editor,
# a patch, or a heredoc. There is no TAB anywhere in this file.

.RECIPEPREFIX = >

FPC      ?= fpc
CC       ?= cc
AR       ?= ar

# Optional project-local compiler config.
#
# FPC reads ~/.fpc.cfg and /etc/fpc.cfg before anything else, so a user-level
# config naming ONE unit tree shadows a DIFFERENT FPC installation. The symptom
# is `Can't find unit system`: the compiler starts, then is pointed at the old
# tree's units. Every FPC install that ships its own config keeps it at
# <root>/lib/fpc/etc/fpc.cfg, so derive it from the compiler actually in use.
# -n ignores the default configs; @<file> loads the matching one.
#
# Override explicitly if the layout is unusual:
#   make check FPC=/path/to/fpc FPC_CFG=/path/to/fpc.cfg
FPC_CFG     ?=
FPC_BIN     := $(shell command -v $(firstword $(FPC)) 2>/dev/null)
FPC_ROOT_CFG := $(wildcard $(dir $(FPC_BIN))../lib/fpc/etc/fpc.cfg)
ifneq ($(strip $(FPC_CFG)),)
FPCARGS  := -n @$(FPC_CFG)
else ifneq ($(strip $(FPC_ROOT_CFG)),)
FPCARGS  := -n @$(FPC_ROOT_CFG)
else
FPCARGS  :=
endif

SRC      := src
TESTS    := tests
EXAMPLES := examples
APPS     := apps
BUILD    := build
DEBUG_BIN   := $(BUILD)/debug/bin
RELEASE_BIN := $(BUILD)/release/bin
DBGUNITS := $(BUILD)/units/debug
RELUNITS := $(BUILD)/units/release
LEAKUNITS := $(BUILD)/units/leak
ISOLUNITS := $(BUILD)/units/isolation

# Language and strictness. Every unit self-declares {$mode delphi}, so the
# command line does NOT force -Mdelphi: -Sh keeps ansistrings, -Sew turns
# warnings into errors.
MODE      := -Sh
STRICT    := -vw -Sew
DEBUG     := $(MODE) $(STRICT) -O- -Crtio -Sa -gl
RELEASE   := $(MODE) $(STRICT) -O2 -CX -XX -Xs
# -gh links heaptrc into the test binary for leak checking.
LEAKFLAGS := $(MODE) $(STRICT) -O- -Crtio -Sa -gh -gl
# heaptrc: exit 203 if anything is still allocated; stay quiet when clean.
HEAPTRC   := haltonnotreleased:skipifnoleaks

# --- Library unit paths -----------------------------------------------------
#
# The architecture is a set of extractable libraries, not one pile of units.
# Each -Fu names a library root; a library may use the ones ABOVE it in the
# order and nothing below it. That one-way rule is what keeps a module liftable
# into its own package later (see docs/guidelines/architecture.md).
#
# THE ORDER LIVES IN wirthy.mk, ONCE. It used to be copied here, in the
# architecture test, in AGENTS.md and in docs/guidelines/architecture.md - and
# the copies drifted: `src/net` was in this file and the test but missing from
# both docs, so a reader following the doc got `NetProtocol` unresolved at once.
# The Makefile derives its paths from that table; tests/TestArchitecture.pas
# reads the same table for the gate; the docs point at it.
#
include $(CURDIR)/wirthy.mk

LIBDIRS := $(patsubst %,$(SRC)/%,$(WIRTHY_LIBS))

FU       := $(call wirthy-fu-all)
FU_TESTS := $(FU) -Fu$(TESTS) -Fu$(EXAMPLES)

# mbedTLS static archives. Fetched, not committed (deps/ is gitignored), so the
# library path comes from wirthy.mk, which adds it ONLY when it exists - a
# checkout without `make tls-deps` must still build the plaintext server. NetTls
# is the only unit that needs it.
MBEDTLS_DIR := $(WIRTHY_MBEDTLS_DIR)
TLS_LDFLAGS := $(WIRTHY_TLS_LDFLAGS)

# SQLite: the vendored amalgamation, compiled to build/lib/libsqlite3.a by
# `make libsqlite`. The path comes from wirthy.mk and is added only when the
# amalgamation is present, so a checkout without it still builds the
# memory-only cache.
SQLITE_DIR := $(WIRTHY_SQLITE_DIR)
SQLITE_LIBDIR := $(WIRTHY_SQLITE_LIBDIR)
SQLITE_AR := $(SQLITE_LIBDIR)/libsqlite3.a
SQLITE_LDFLAGS := $(WIRTHY_SQLITE_LDFLAGS)
SQLITE_CCFLAGS := -O2 -fPIC -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_FTS5

ASYNC_SRCS := $(filter-out %.Test.pas,$(wildcard $(SRC)/async/*.pas))
# Unit tests are COLOCATED: src/support/Arena.pas has src/support/Arena.Test.pas
# beside it, and src/async/AsyncFuture.pas has AsyncFuture.Test.pas (a dotted
# unit name, which FPC accepts). LIB_SRCS is the server's dependency list, so the
# .Test.pas files are filtered out of it; TEST_SRCS is what the test binary
# depends on, so they live there instead.
LIB_SRCS   := $(filter-out %.Test.pas,$(wildcard $(SRC)/*/*.pas))
TEST_SRCS  := $(wildcard $(TESTS)/*.pas) $(wildcard $(SRC)/*/*.Test.pas)

SUITE  ?=
TARGET ?= test
ARGS   ?=
# Benchmark knobs: the port to listen on, and seconds per measurement.
PORT ?= 18080
DUR  ?= 5
# Multiplies every per-measurement duration in scripts/bench_all.sh. 1 is about
# three minutes; SCALE=0.2 is a quick pass. bench_all.sh scales the request
# COUNT for poc.sh too, with a floor of 10,000 - a smaller count would measure
# connection setup rather than the server.
SCALE ?= 1
TESTARGS := --format=plain
ifneq ($(SUITE),)
TESTARGS += --suite=$(SUITE)
else
TESTARGS += --all
endif

.PHONY: all server test test-leak async-isolation cache-isolation queue-isolation check watch release clean help mem-probe buf-probe poc libsqlite

all: server

# Per-connection memory calibration: measures the cost of connection state and
# buffers at 10,000 connections. See docs/research/memory-per-connection.md.
mem-probe:
> @mkdir -p $(DEBUG_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/support -FU$(RELUNITS) -FE$(DEBUG_BIN) \
>     -o$(DEBUG_BIN)/mem-probe $(EXAMPLES)/mem_probe.pas
> @for m in arena contig indiv buffers objects; do $(DEBUG_BIN)/mem-probe $$m; done

# Read-buffer strategy calibration: fixed vs dynamic vs size-class slab under a
# realistic request-size mix. See docs/research/memory-per-connection.md.
buf-probe:
> @mkdir -p $(DEBUG_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/support -FU$(RELUNITS) -FE$(DEBUG_BIN) \
>     -o$(DEBUG_BIN)/buf-probe $(EXAMPLES)/buf_probe.pas
> @for m in none fixed8k alloc slab; do $(DEBUG_BIN)/buf-probe $$m; done

# Supervisor bus ceiling: one no-listener TReactorCore loop draining N
# socketpair fds, to find out how many events/s the event bus supervisor can
# absorb before it becomes the bottleneck. See docs/research/event-bus-ceiling.md.
bus-bench:
> @mkdir -p $(DEBUG_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support -Fu$(SRC)/net \
>     -FU$(RELUNITS) -FE$(DEBUG_BIN) \
>     -o$(DEBUG_BIN)/bus-bench $(EXAMPLES)/bus_bench.pas
> @for n in 1 2 4 8; do echo "--- $$n pairs"; $(DEBUG_BIN)/bus-bench $$n 4; done

# The FULL bus path: publish -> frame -> route -> fan out -> decode -> pump.
# bus-bench measures the supervisor's READ side only (and says so in its own
# header); this covers everything between a worker's Publish and a listener
# running, so a regression in any step shows up as a number.
buspath-bench:
> @mkdir -p $(DEBUG_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support -Fu$(SRC)/net \
>     -Fu$(SRC)/events -FU$(RELUNITS) -FE$(DEBUG_BIN) \
>     -o$(DEBUG_BIN)/buspath-bench $(EXAMPLES)/buspath_bench.pas
> @$(DEBUG_BIN)/buspath-bench

# What logging costs, and whether the fire-and-forget path holds up. Reports the
# REJECTED call (what an idle-level server pays per request), the accepted
# enqueue (a copy and a push, no I/O), the drain, and the sink cost that is
# deliberately NOT on the reactor's stack. See docs/features/Logging/.
log-bench:
> @mkdir -p $(DEBUG_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support -Fu$(SRC)/log \
>     -FU$(RELUNITS) -FE$(DEBUG_BIN) \
>     -o$(DEBUG_BIN)/log-bench $(EXAMPLES)/logbench.pas
> @$(DEBUG_BIN)/log-bench

# TWO REAL PROCESSES EXCHANGING AN EVENT. The last unverified claim in Events,
# and an example rather than a test because a forked fpcunit test hangs the
# runner. Needs the mbedTLS flags because it links the server (the reactor), not
# just the bus.
# WHAT THE QUEUE COSTS. Four numbers with their harness: the in-process store
# (the durable enqueue's SQLite cost, no socket), PUSH unpipelined and x64
# pipelined, POP+NACK (a job processed), and the BPOP wakeup - the waiter
# registry's own latency. Needs the SQLite archive (the queue is a database),
# which is why it carries SQLITE_LDFLAGS like the server does.
$(RELEASE_BIN)/queue-bench: $(EXAMPLES)/queue_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) $(SQLITE_LDFLAGS) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/net -Fu$(SRC)/container -Fu$(SRC)/work -Fu$(SRC)/config \
>     -Fu$(SRC)/log -Fu$(SRC)/events -Fu$(SRC)/cluster -Fu$(SRC)/cache \
>     -Fu$(SRC)/queue -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/queue_bench.pas

queue-bench: $(RELEASE_BIN)/queue-bench
> @$(RELEASE_BIN)/queue-bench 3

# WHAT THE CACHE-FILL GATE BUYS, priced in-process: no socket, no reactor, no
# HTTP. The headline is a COUNT - producer runs: 1 with the gate, N without -
# because a stampede gate does not make the producer faster, it makes it run
# fewer times. The producer is DeriveFromFile (a real disk read with O_DIRECT
# plus a byte scan), NOT a Sleep, so the cost is real work.
#
# Two runs, because they price two different things: the page-cached file is
# ~1 ms of CPU scan (still enough to show the count), and the 64 MiB O_DIRECT
# file is a real disk read (~52 ms) where the stampede is 3.3 SECONDS of work.
# The file is built once here; it is gitignored (build/).
$(RELEASE_BIN)/cache-fill-bench: $(EXAMPLES)/cache_fill_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/net -Fu$(SRC)/container -Fu$(SRC)/work -Fu$(SRC)/config \
>     -Fu$(SRC)/log -Fu$(SRC)/events -Fu$(SRC)/cluster -Fu$(SRC)/cache \
>     -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/cache_fill_bench.pas

cache-fill-bench: $(RELEASE_BIN)/cache-fill-bench
> @mkdir -p build/bench
> @[ -f build/bench/fill-64mb.bin ] || dd if=/dev/zero of=build/bench/fill-64mb.bin bs=1M count=64 2>/dev/null
> @[ -f build/bench/static-1048576.bin ] || dd if=/dev/zero of=build/bench/static-1048576.bin bs=1024 count=1024 2>/dev/null
> @echo '--- page-cached 1 MiB (CPU scan, ~1 ms a run) ---'
> @$(RELEASE_BIN)/cache-fill-bench build/bench/static-1048576.bin 64 20
> @echo
> @echo '--- 64 MiB with O_DIRECT (real disk, ~52 ms a run) ---'
> @$(RELEASE_BIN)/cache-fill-bench build/bench/fill-64mb.bin 64 10 direct

# WHAT A FUSED PASS BUYS OVER THE VALUE MODEL. Does skipping the graph pay, for a
# payload that is only passing through? Three arms on one JSON document: the
# current decode+encode path, a fused text-to-text span copier (no arena, no
# TSerializable, no allocation), and the memcpy floor. Measured 5.40x - see
# docs/research/transcoding.md.
$(RELEASE_BIN)/transcode-bench: $(EXAMPLES)/transcode_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/transcode_bench.pas

transcode-bench: $(RELEASE_BIN)/transcode-bench
> @$(RELEASE_BIN)/transcode-bench 20000

# DOES COLUMNAR STORAGE PAY? Three layouts over the same 5-column rows - the row
# map the drivers build today, column-major with boxed cells, and column-major
# with typed arrays - measured for memory and for build / column-scan / filter /
# random-row. Settled the dataframe's layout: columns are 0.31x the memory and
# ~13x faster on a column scan. See docs/features/Data_Frame/.
$(RELEASE_BIN)/transform-bench: $(EXAMPLES)/transform_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/transform_bench.pas

transform-bench: $(RELEASE_BIN)/transform-bench
> @$(RELEASE_BIN)/transform-bench 200000

# WHAT A FIREWALL DECISION COSTS, and whether a compiler or an FSA would pay.
# Three arms on the pure rule engine: rule-count scaling (match at the first,
# middle, last rule and no match), the per-call sort/allocation inside
# FirewallEvaluate against the same walk pre-sorted, and the per-condition-kind
# price. The short answer: the condition work is 30-900 ns, but FirewallEvaluate
# rebuilds a priority sort with an O(n^2) insertion sort EVERY CALL - 1000
# rules = 50 us/eval, and reversed priorities = 666 us/eval. See
# docs/research/firewall-rule-cost.md.
$(RELEASE_BIN)/firewall-bench: $(EXAMPLES)/firewall_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) $(SQLITE_LDFLAGS) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/net -Fu$(SRC)/container -Fu$(SRC)/log -Fu$(SRC)/config \
>     -Fu$(SRC)/storage \
>     -Fu$(SRC)/http \
>     -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/firewall_bench.pas

firewall-bench: $(RELEASE_BIN)/firewall-bench
> @$(RELEASE_BIN)/firewall-bench 200000

# WHAT A DATA FRAME COSTS ON A WIDE, LARGE TABLE. The layout argument is settled
# above; this prices the chosen layout (boxed columns) at scale: 64 columns x
# 200,000 rows = 12.8M cells, in ops/s and bytes/row (arena AND RSS).
TRANSFORM_BENCH_ROWS ?= 200000
TRANSFORM_BENCH_COLS ?= 64
TRANSFORM_BENCH_REPS ?= 5
$(RELEASE_BIN)/dataframe-bench: $(EXAMPLES)/dataframe_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/dataframe_bench.pas

dataframe-bench: $(RELEASE_BIN)/dataframe-bench
> @$(RELEASE_BIN)/dataframe-bench $(TRANSFORM_BENCH_ROWS) $(TRANSFORM_BENCH_COLS) $(TRANSFORM_BENCH_REPS)

# WHAT A CONTRACT CHECK COSTS. The runtime schema of a TSerializable value:
# ns per check for the shapes a caller checks (a scalar, a 10-field record, a
# depth-3 record, an array, a union, a pattern, a coercion), the boundary gate,
# the contract's text form, and the error path - plus whether a PASSING check
# allocates. See docs/features/Validation/Validation_v1.SPEC.md Performance.
CONTRACT_BENCH_ITERS ?= 200000
CONTRACT_BENCH_REPS ?= 5
$(RELEASE_BIN)/contract-bench: $(EXAMPLES)/contract_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/contract -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/contract_bench.pas

contract-bench: $(RELEASE_BIN)/contract-bench
> @$(RELEASE_BIN)/contract-bench $(CONTRACT_BENCH_ITERS) $(CONTRACT_BENCH_REPS)

# WHAT THE POSTGRES DRIVER COSTS, and whether the reactor claim holds.
#
# TWO ARMS. `parse` is the in-process floor - a recorded 16-column DataRow fed
# to PgParseDataRow, no server - so it prices OUR side (framing, per-type
# decoding, building the row map in the arena). `fanout` is the claim itself:
# N connections on ONE thread driven by the multiplexer, all in flight at once.
# If that number is flat in N, one thread is the cap and the feature's headline
# ("thousands of queries in flight on one thread") is false.
#
# IT NEEDS A SERVER. `make pg-bench` starts a private SCRAM cluster under
# build/pgbench on a fixed port (54400) and stops it after; `make pg-bench-parse`
# needs nothing. pgbench is run beside the fan-out arm as the reference client -
# the same reason `ab` is used for the HTTP numbers: our own load generator
# cannot be trusted to referee our own server.
#
# USAGE: make pg-bench PG_BENCH_DUR=2 PG_BENCH_N=64   (or `make pg-bench-parse` alone)
PG_BIN ?= /usr/pgsql-19/bin
PG_BENCH_PORT ?= 54400
PG_BENCH_N ?= 64
PG_BENCH_DUR ?= 2

$(RELEASE_BIN)/pg-bench: $(EXAMPLES)/pg_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/net -Fu$(SRC)/container -Fu$(SRC)/work -Fu$(SRC)/config \
>     -Fu$(SRC)/log -Fu$(SRC)/events -Fu$(SRC)/cluster -Fu$(SRC)/cache \
>     -Fu$(SRC)/queue -Fu$(SRC)/contract -Fu$(SRC)/storage \
>     -Fu$(SRC)/database -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/pg_bench.pas

pg-bench-parse: $(RELEASE_BIN)/pg-bench
> @$(RELEASE_BIN)/pg-bench parse 16 20000

# THE PIPELINE, END TO END, on rows from a real Postgres:
#   query -> contract gate IN -> the frame's in-place transform -> gate OUT -> JSON
# Priced in ns per row (best of REPS). Uses the SAME private cluster as pg-bench.
PIPELINE_BENCH_ROWS ?= 50000
PIPELINE_BENCH_REPS ?= 5
$(RELEASE_BIN)/pipeline-bench: $(EXAMPLES)/pipeline_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/net -Fu$(SRC)/container -Fu$(SRC)/work -Fu$(SRC)/config \
>     -Fu$(SRC)/log -Fu$(SRC)/events -Fu$(SRC)/cluster -Fu$(SRC)/cache \
>     -Fu$(SRC)/queue -Fu$(SRC)/contract -Fu$(SRC)/storage \
>     -Fu$(SRC)/database $(TLS_LDFLAGS) -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/pipeline_bench.pas

pipeline-bench: $(RELEASE_BIN)/pipeline-bench
> @mkdir -p build/pgbench
> @[ -f build/pgbench/pw ] || printf 'pencil\n' > build/pgbench/pw
> @[ -d build/pgbench/data ] || $(PG_BIN)/initdb -D $(CURDIR)/build/pgbench/data \
>     -U postgres --auth=scram-sha-256 --pwfile=build/pgbench/pw --no-sync \
>     > build/pgbench/initdb.log 2>&1
> @$(PG_BIN)/pg_ctl -D $(CURDIR)/build/pgbench/data stop -m immediate \
>     > build/pgbench/stale.log 2>&1 || true
> @$(PG_BIN)/pg_ctl -D $(CURDIR)/build/pgbench/data -l $(CURDIR)/build/pgbench/pg.log \
>     -o "-p $(PG_BENCH_PORT) -k $(CURDIR)/build/pgbench -c listen_addresses=127.0.0.1 -c max_connections=200" \
>     start > build/pgbench/ctl.log 2>&1
> @$(PG_BIN)/pg_isready -h 127.0.0.1 -p $(PG_BENCH_PORT) > /dev/null
> @$(RELEASE_BIN)/pipeline-bench 127.0.0.1 $(PG_BENCH_PORT) postgres pencil postgres \
>     $(PIPELINE_BENCH_ROWS) $(PIPELINE_BENCH_REPS)
> @$(PG_BIN)/pg_ctl -D $(CURDIR)/build/pgbench/data stop -m immediate \
>     > build/pgbench/stop.log 2>&1 || true

pg-bench: $(RELEASE_BIN)/pg-bench
> @mkdir -p build/pgbench
> @[ -f build/pgbench/pw ] || printf 'pencil\n' > build/pgbench/pw
> @[ -d build/pgbench/data ] || $(PG_BIN)/initdb -D $(CURDIR)/build/pgbench/data \
>     -U postgres --auth=scram-sha-256 --pwfile=build/pgbench/pw --no-sync \
>     > build/pgbench/initdb.log 2>&1
> @$(PG_BIN)/pg_ctl -D $(CURDIR)/build/pgbench/data stop -m immediate \
>     > build/pgbench/stale.log 2>&1 || true
> @$(PG_BIN)/pg_ctl -D $(CURDIR)/build/pgbench/data -l $(CURDIR)/build/pgbench/pg.log \
>     -o "-p $(PG_BENCH_PORT) -k $(CURDIR)/build/pgbench -c listen_addresses=127.0.0.1 -c max_connections=200" \
>     start > build/pgbench/ctl.log 2>&1
> @$(PG_BIN)/pg_isready -h 127.0.0.1 -p $(PG_BENCH_PORT) > /dev/null
> @echo '--- the parse floor (in process, no server) ---'
> @$(RELEASE_BIN)/pg-bench parse 16 20000
> @echo
> @echo '--- the reactor claim: N connections on ONE thread ---'
> @for n in 1 2 4 8 32 64 128; do \
>    $(RELEASE_BIN)/pg-bench fanout 127.0.0.1 $(PG_BENCH_PORT) postgres pencil postgres $$n $(PG_BENCH_DUR); \
>  done
> @echo
> @echo '--- the reference client (pgbench, same query, extended protocol) ---'
> @printf 'SELECT 1::int4 AS id;\n' > build/pgbench/q.sql
> @PGPASSWORD=pencil $(PG_BIN)/pgbench -h 127.0.0.1 -p $(PG_BENCH_PORT) \
>     -U postgres -d postgres -f build/pgbench/q.sql -c $(PG_BENCH_N) -j 1 \
>     -T $(PG_BENCH_DUR) -n -M extended 2>&1 | grep -E 'tps|latency'
> @$(PG_BIN)/pg_ctl -D $(CURDIR)/build/pgbench/data stop -m immediate \
>     > build/pgbench/stop.log 2>&1 || true

# THE /pg ROUTE AS AN INTEGRATED TEST AND BENCHMARK.
#
# THE CLAIM: a web server serves a route tied to a real Postgres query; the rows
# are transformed and validated against contracts before the response is JSON;
# and the SAME route can be cache-backed so the difference is measurable. TLS
# piggybacks (same assertions and same measurement over https://, one flag
# apart) rather than living in a script of its own.
#
# IT ASSERTS BEFORE IT MEASURES: a 200 with the right JSON cannot happen unless
# the query ran, the filter/derive happened, both contract gates passed and the
# encoder framed it. Then cache HIT (bytes identical, fill_hits up, producer_runs
# unchanged), then --no-cache (a producer per request), then TLS, then wrk req/s
# for the cache on/off arms plain and TLS.
#
# REUSES the private cluster `make pg-bench` starts (build/pgbench, port 54400):
# run that once to start it. No Postgres means SKIPPED WITH A REASON (exit 0),
# never a red gate for a missing tool.
#
# USAGE: make pg-integrated        PG_DUR=3 PG_ROWS=200 ... for the knobs
pg-integrated: release
> @chmod +x scripts/pg_integrated.sh
> @scripts/pg_integrated.sh

# WHAT THE MYSQL DRIVER COSTS. Two arms, the same two the Postgres bench asks:
# `parse` is the in-process floor (a 16-column result set fed to
# TMyQueryResult - no server), and `seq` is the blocking client against the
# local MySQL: one connection, one query at a time. mysqlslap (MySQL's own) is
# run beside it as the reference client.
#
# THERE IS NO FANOUT ARM: the Postgres bench drives N connections on one
# thread because Wirthy.DbConnProtocol is a reactor adapter. MySQL has no such
# adapter yet - the units are pure and one could be written over the
# multiplexer, but a number for something not built would be fiction.
#
# USAGE: make my-bench            (needs a local MySQL on 127.0.0.1:3306, root, no password)
#        make my-bench-parse      (no server)
MY_BENCH_PORT ?= 3306
MY_BENCH_DUR ?= 2

$(RELEASE_BIN)/my-bench: $(EXAMPLES)/my_bench.pas $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) -Fu$(SRC)/async -Fu$(SRC)/support \
>     -Fu$(SRC)/net -Fu$(SRC)/container -Fu$(SRC)/work -Fu$(SRC)/config \
>     -Fu$(SRC)/log -Fu$(SRC)/events -Fu$(SRC)/cluster -Fu$(SRC)/cache \
>     -Fu$(SRC)/queue -Fu$(SRC)/contract -Fu$(SRC)/storage \
>     -Fu$(SRC)/database -FU$(RELUNITS) -FE$(RELEASE_BIN) \
>     -o$@ $(EXAMPLES)/my_bench.pas

my-bench-parse: $(RELEASE_BIN)/my-bench
> @$(RELEASE_BIN)/my-bench parse 16 100 200

my-bench: $(RELEASE_BIN)/my-bench
> @echo '--- the parse floor (in process, no server) ---'
> @$(RELEASE_BIN)/my-bench parse 16 100 200
> @echo
> @echo '--- sequential throughput, the blocking client ---'
> @$(RELEASE_BIN)/my-bench seq 127.0.0.1 $(MY_BENCH_PORT) root "" $(MY_BENCH_DUR)
> @echo
> @echo '--- N connections on ONE thread (the reactor claim) ---'
> @for n in 1 2 4 8 32 64; do \
>    $(RELEASE_BIN)/my-bench fanout 127.0.0.1 $(MY_BENCH_PORT) root "" $$n $(MY_BENCH_DUR); \
>  done
> @echo
> @echo '--- the reference client (mysqlslap, same query) ---'
> @mysqlslap -h 127.0.0.1 -P $(MY_BENCH_PORT) -u root --create-schema= -c 1 \
>     --iterations=1 --number-of-queries=20000 --query="SELECT 1 AS id" 2>&1 \
>     | grep -E 'Average number of seconds|Number of clients'

# TWO REAL PROCESSES EXCHANGING AN EVENT. The last unverified claim in Events,
# and an example rather than a test because a forked fpcunit test hangs the
# runner. Needs the mbedTLS flags because it links the server (the reactor), not
# just the bus.
bus-cluster: $(EXAMPLES)/bus_cluster.pas
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) $(TLS_LDFLAGS) $(SQLITE_LDFLAGS) $(FU) -FU$(RELUNITS) \
>     -FE$(RELEASE_BIN) -o$(RELEASE_BIN)/bus-cluster $(EXAMPLES)/bus_cluster.pas
> @$(RELEASE_BIN)/bus-cluster 18200 /tmp/bus_cluster.txt 2 3000 & \
>    sleep 1; curl -s -o /dev/null http://127.0.0.1:18200/publish || true; wait

# The POC measurement: N concurrent connections on ONE thread. Builds the two
# binaries, then runs the sweep. Needs `ab` as the reference client - see
# scripts/poc.sh for why our own load generator is not trusted for this.
$(DEBUG_BIN)/loadgen: $(EXAMPLES)/loadgen.pas
> @mkdir -p $(DEBUG_BIN) $(DBGUNITS)
> $(FPC) $(FPCARGS) $(DEBUG) -Fu$(SRC)/support -FU$(DBGUNITS) -FE$(DEBUG_BIN) -o$@ $<

poc: server $(DEBUG_BIN)/loadgen
> @chmod +x scripts/poc.sh
> @scripts/poc.sh $(PORT)

# THE benchmark: every measurement the project quotes, one run. bench_all.sh
# owns the order and the per-phase durations, and reports a summary that
# distinguishes a phase that PASSED from one that was SKIPPED for a missing tool
# - because "skipped" must not read as "passed".
#
# It normalises what used to be six scripts plus three make targets with no
# entry point that covered more than one of them: throughput and file serving,
# TLS vs plain, 10k connections on one thread, TLS at 10k, worker scaling, and
# what logging costs the request path.
#
# SCALE multiplies the per-measurement duration. 1 is about three minutes;
# `make bench SCALE=0.2` is a quick pass.
# Build the vendored SQLite static archive; fetches the amalgamation if missing.
libsqlite: $(SQLITE_AR)

$(SQLITE_AR): $(SQLITE_DIR)/sqlite3.c
> @mkdir -p $(SQLITE_LIBDIR)
> $(CC) $(SQLITE_CCFLAGS) -c -o $(SQLITE_LIBDIR)/sqlite3.o $<
> $(AR) rcs $@ $(SQLITE_LIBDIR)/sqlite3.o

$(SQLITE_DIR)/sqlite3.c:
> @scripts/fetch-sqlite.sh

bench: release
> @chmod +x scripts/bench_all.sh scripts/bench.sh scripts/poc.sh \
>     scripts/scale_workers.sh scripts/logcost.sh
> @scripts/bench_all.sh $(SCALE)

# THE CROSS-RUNTIME COMPARABLE — ours against Go+Redis and Node+Redis on the
# same two routes, on this machine, through the same client. Every other bench
# here compares wirthy against itself, which answers "did we regress?" and not
# "is this fast?". Run it when a figure needs an outside reference, not on
# every pass.
#
# It starts its own Redis on 6399 and seeds the 1 KiB value Go and Node GET, so
# it needs redis-server/redis-cli, wrk, and whichever of go/node you want to
# compare against — a missing runtime is SKIPPED WITH A REASON.
#
# ONE ASYMMETRY, stated in the script and in docs/research/benchmarks.md: ours
# reads an IN-PROCESS store, Go and Node cross loopback to Redis. That is the
# deployment difference being priced, not a like-for-like speedup.
compare-bench: release
> @chmod +x scripts/compare/compare.sh
> @scripts/compare/compare.sh


$(DEBUG_BIN)/wirthy-server: $(APPS)/server/WirthyServer.lpr $(LIB_SRCS)
> @mkdir -p $(DEBUG_BIN) $(DBGUNITS)
> $(FPC) $(FPCARGS) $(DEBUG) $(TLS_LDFLAGS) $(SQLITE_LDFLAGS) $(FU) -FU$(DBGUNITS) -FE$(DEBUG_BIN) -o$@ $<

server: $(DEBUG_BIN)/wirthy-server
> @echo "built $(DEBUG_BIN)/wirthy-server"

$(DEBUG_BIN)/wirthy-tests: $(TESTS)/WirthyTests.pas $(TEST_SRCS) $(LIB_SRCS)
> @mkdir -p $(DEBUG_BIN) $(DBGUNITS)
> $(FPC) $(FPCARGS) $(DEBUG) $(TLS_LDFLAGS) $(SQLITE_LDFLAGS) $(FU_TESTS) -FU$(DBGUNITS) -FE$(DEBUG_BIN) -o$@ $<

$(DEBUG_BIN)/wirthy-tests-leak: $(TESTS)/WirthyTests.pas $(TEST_SRCS) $(LIB_SRCS)
> @mkdir -p $(DEBUG_BIN) $(LEAKUNITS)
> $(FPC) $(FPCARGS) $(LEAKFLAGS) $(TLS_LDFLAGS) $(SQLITE_LDFLAGS) $(FU_TESTS) -FU$(LEAKUNITS) -FE$(DEBUG_BIN) -o$@ $<

test: $(DEBUG_BIN)/wirthy-tests
> $(DEBUG_BIN)/wirthy-tests $(TESTARGS)

test-leak: $(DEBUG_BIN)/wirthy-tests-leak
> HEAPTRC=$(HEAPTRC) $(DEBUG_BIN)/wirthy-tests-leak $(TESTARGS)

# The isolation gate for the Async Core: this program uses ONLY the
# async units, with no other library root on the search path. If Async ever
# grows a dependency on the framework, this target stops compiling — which is
# what keeps the library extractable. Same gate [hildi](https://github.com/one-king-studio/hildi) used.
async-isolation: $(ASYNC_SRCS) $(EXAMPLES)/async_standalone.pas
> @mkdir -p $(DEBUG_BIN) $(ISOLUNITS)
> $(FPC) $(FPCARGS) $(DEBUG) -Fu$(SRC)/async -FU$(ISOLUNITS) -FE$(DEBUG_BIN) \
>     -o$(DEBUG_BIN)/async-standalone $(EXAMPLES)/async_standalone.pas
> $(DEBUG_BIN)/async-standalone

# THE ISOLATION GATE FOR THE CACHE. The program uses ONLY the cache closure -
# `$(call wirthy-fu,cache)` is async support net container work config log
# events cluster cache - with no http or server root on the search path. If the
# cache ever reaches into src/http this stops compiling, which is what proves
# the plan's check: "if the cache needs anything from http to run, the
# structure is wrong".
cache-isolation: $(EXAMPLES)/cache_standalone.pas
> @mkdir -p $(DEBUG_BIN) $(ISOLUNITS)
> $(FPC) $(FPCARGS) $(DEBUG) $(call wirthy-fu,cache) -FU$(ISOLUNITS) \
>     -FE$(DEBUG_BIN) -o$(DEBUG_BIN)/cache-standalone \
>     $(EXAMPLES)/cache_standalone.pas
> $(DEBUG_BIN)/cache-standalone

# THE ISOLATION GATE FOR THE QUEUE. The program uses ONLY the queue closure -
# `$(call wirthy-fu,queue)` - with no http or server root on the search path.
# If the queue ever reaches into src/http this stops compiling. That is the
# SPEC's own test of the structure, made mechanical.
queue-isolation: $(EXAMPLES)/queue_standalone.pas
> @mkdir -p $(DEBUG_BIN) $(ISOLUNITS)
> $(FPC) $(FPCARGS) $(DEBUG) $(SQLITE_LDFLAGS) $(call wirthy-fu,queue) -FU$(ISOLUNITS) \
>     -FE$(DEBUG_BIN) -o$(DEBUG_BIN)/queue-standalone \
>     $(EXAMPLES)/queue_standalone.pas
> $(DEBUG_BIN)/queue-standalone

# THE BOOT SMOKE GATE. Every other test builds its own container, reactor and
# cluster, so it proves the UNITS work; nothing proved the APPLICATION is wired
# up. Both wiring bugs of the logging and bus work lived there and passed a green
# check. This boots the release binary the way an operator does, sends two real
# requests, and fails if that does not work.
# BOTH PATHS: single worker AND a 2-worker cluster. The cluster path used to be
# excluded because --once-ms was not honoured there, so a run never stopped -
# that is fixed (TCluster.DeadlineMs), and the exclusion is gone with it.
boot-smoke: $(RELEASE_BIN)/wirthy-server
> @scripts/boot_smoke.sh 1
> @scripts/boot_smoke.sh 2

# The gate. Nothing is done until this passes.
check: test test-leak async-isolation cache-isolation queue-isolation boot-smoke
> @echo "check: all gates passed"

watch:
> @scripts/watch.sh $(TARGET)

$(RELEASE_BIN)/wirthy-server: $(APPS)/server/WirthyServer.lpr $(LIB_SRCS)
> @mkdir -p $(RELEASE_BIN) $(RELUNITS)
> $(FPC) $(FPCARGS) $(RELEASE) $(TLS_LDFLAGS) $(SQLITE_LDFLAGS) $(FU) -FU$(RELUNITS) -FE$(RELEASE_BIN) -o$@ $<

release: $(RELEASE_BIN)/wirthy-server
> @echo "built $(RELEASE_BIN)/wirthy-server"

clean:
> rm -rf $(BUILD)

help:
> @echo "wirthy — Free Pascal web framework (Laravel-parity), spec-driven"
> @echo ""
> @echo "  make                  build the server (debug)"
> @echo "  make test             build & run the whole fpcunit suite"
> @echo "  make test SUITE=<name>  one suite or one test method"
> @echo "  make test-leak        the suite under heaptrc (exit 203 on leaks)"
> @echo "  make async-isolation  the Async Core extraction gate"
> @echo "  make check            all gates: test + test-leak + async-isolation"
> @echo "  make release          optimized, stripped server"
> @echo "  make watch            auto-rerun TARGET on source changes"
> @echo "  make clean            remove build artifacts"
> @echo ""
> @echo "Benchmarks (print numbers; they do not assert):"
> @echo "  make poc [PORT=..]    concurrency sweep: 1k/5k/10k connections, RSS, rps"
> @echo "  make bench [DUR=..]   request rate + buffered vs sendfile static files"
> @echo "  make compare-bench    the cross-runtime comparable: ours vs Go+Redis vs Node+Redis"
> @echo "  make pg-integrated    the /pg route end to end: query->contracts->JSON, cache ON/OFF, TLS"
> @echo "  make mem-probe        per-connection memory: arena vs slab vs buffers"
> @echo "  make buf-probe        read-buffer strategy comparison"
