#!/bin/sh
# bench.sh — comprehensive throughput benchmark: plaintext and buffered bodies.
#
# Usage: scripts/bench.sh [port] [duration_seconds]
#
# Two independent questions, measured separately:
#
#   1. REQUEST RATE. Small responses over keep-alive. This is where the reactor
#      and the parser are the cost. Use /health (constant) and /probe (echoes).
#
#   2. FILE SERVING. Two body shapes at matched sizes: /big is generated into
#      the write buffer, /static is read from a file through a bounded buffer
#      (`HttpFileBody.TFileBody`). NEITHER is sendfile any more - the file hook
#      became a bounded-buffer producer when HTTP became a protocol, because a
#      protocol hands out bytes and kernel-to-socket copy is unreachable from
#      it. The rows are still labelled by the old mechanism in the table below;
#      the labels are kept so runs stay comparable, not because the mechanism
#      survives. The interesting column here is BYTES/s, not requests/s,
#      because the response size dominates.
#
# CLIENT CHOICE. `wrk` when installed, `ab` otherwise. wrk is multi-threaded and
# therefore the more trustworthy figure; ab is single-threaded and becomes the
# bottleneck on a fast machine. The script says which one it used, because a
# benchmark that hides its instrument is worthless.
#
# Memory is sampled DURING each run, not after: a post-hoc reading measures an
# idle process.
set -eu

PORT=${1:-18080}
DUR=${2:-5}
# MEASURE WHAT SHIPS. The debug binary is built with -O- and -Crtio (range,
# overflow, stack checks on every operation), so benchmarking it understates the
# server by a large, unknown factor - every figure this script produced before
# was a hobbled build, not the release one. Override with BENCH_BIN when the
# point is the debug build specifically (e.g. leak hunting).
BIN=${BENCH_BIN:-build/release/bin}
SERVER=$BIN/wirthy-server
if [ ! -x "$SERVER" ]; then
  echo "bench: $SERVER is missing - run 'make release' first" >&2
  exit 1
fi
STATIC_DIR=${TMPDIR:-/tmp}/wirthy-bench
SIZES="1024 65536 1048576"

# --- TLS ----------------------------------------------------------------------
# BENCH_TLS=1 runs the WHOLE endpoint table over TLS instead of plaintext. This
# is not a nice-to-have: without it TLS had only ever been measured on /health,
# so the per-endpoint cost was unknown - and /static is the row that matters
# most. Both file paths go through a bounded buffer now, so TLS and plaintext
# pay the same copy; the comparison is still worth making because it prices
# the encrypt/decrypt on top.
if [ "${BENCH_TLS:-0}" = 1 ]; then
  SCHEME=https
  TLSFLAG=--tls-self-signed
  # A self-signed ephemeral certificate cannot be verified in advance, so curl
  # needs -k (otherwise the readiness check fails and the run never starts).
  CURLFLAGS=-sk
else
  SCHEME=http
  TLSFLAG=
  CURLFLAGS=-s
fi

# BENCH_WORKERS=N runs the whole table against a cluster of N workers instead of
# a single process. The table had only ever been measured at one worker, so the
# per-endpoint cost of SCALING was unknown - and the three things most likely to
# behave differently are the ones with per-process state: the /json codec (a
# per-request arena), /big (per-connection buffers) and the memory columns, which
# are summed across the worker tree because the supervisor holds no connection
# state at all.
WORKERS=${BENCH_WORKERS:-1}
WORKERSFLAG=
[ "$WORKERS" -gt 1 ] 2>/dev/null && WORKERSFLAG="--workers $WORKERS"

# --- client selection -------------------------------------------------------
if command -v wrk >/dev/null 2>&1; then
  CLIENT=wrk
elif command -v ab >/dev/null 2>&1; then
  CLIENT=ab
else
  echo "no client: install wrk (better) or ab (apache2-utils)" >&2
  exit 1
fi

# ab cannot speak TLS at all. Refusing loudly beats a run of plaintext numbers
# filed under a TLS heading.
if [ "${BENCH_TLS:-0}" = 1 ] && [ "$CLIENT" != wrk ]; then
  echo "bench: BENCH_TLS=1 needs wrk - ab cannot speak TLS" >&2
  exit 1
fi

[ -x "$SERVER" ] || { echo "no $SERVER — run 'make server' first" >&2; exit 1; }

# --- one static file per size, on a REAL filesystem -------------------------
# NOT tmpfs: a page-cache-resident file on tmpfs measures memcpy and nothing
# about the disk path (/tmp is tmpfs on this machine), so prefer the build tree
# (real disk, and gitignored). The file is read through a bounded buffer, so
# this row prices the read+copy, not a zero-copy sendfile that no longer exists.
mkdir -p build/bench
for SZ in $SIZES; do
  F="build/bench/static-$SZ.bin"
  if [ ! -f "$F" ] || [ "$(wc -c < "$F")" != "$SZ" ]; then
    dd if=/dev/zero of="$F" bs=1024 count=$((SZ / 1024)) 2>/dev/null
  fi
done

cleanup() {
  [ -n "${SPID:-}" ] && kill "$SPID" 2>/dev/null || true
  [ -n "${SAMPLER:-}" ] && kill "$SAMPLER" 2>/dev/null || true
  for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

fuser -k "$PORT/tcp" 2>/dev/null || true
sleep 0.5

# THE ROOT OF THE TREE, not just any wirthy-server. `pgrep -x wirthy-server |
# tail -1` returns A WORKER in cluster mode, so pgrep -P finds no children and
# the memory columns measure one worker instead of the whole tree - silently
# understating RSS exactly when workers > 1. The root is the one whose parent is
# not itself a wirthy-server.
server_root_pid() {
  for P in $(pgrep -x wirthy-server 2>/dev/null); do
    PP=$(awk '{print $4}' "/proc/$P/stat" 2>/dev/null)
    if ! pgrep -x wirthy-server 2>/dev/null | grep -qx "$PP"; then
      echo "$P"
      return 0
    fi
  done
  return 1
}

setsid nohup "$SERVER" --port "$PORT" --file "build/bench/static-1048576.bin" \
  $TLSFLAG $WORKERSFLAG >/tmp/wirthy-bench.log 2>&1 </dev/null &
sleep 1.5
SPID=$(server_root_pid)
[ -n "$SPID" ] || { echo "server did not start; see /tmp/wirthy-bench.log" >&2; exit 1; }

if ! curl $CURLFLAGS -m 5 "$SCHEME://127.0.0.1:$PORT/health" >/dev/null; then
  echo "server not answering on $PORT" >&2
  exit 1
fi

# --- one measurement --------------------------------------------------------
# Total resident KB for SPID and all its descendants.
#
# The parent alone is NOT enough: in cluster mode the listeners are children, so
# sampling only $SPID measures the supervisor - a process that holds no
# connection state at all. A single-worker run has no children, so this is
# correct for both shapes.
rss_tree() {
  T=0
  for P in "$SPID" $(pgrep -P "$SPID" 2>/dev/null); do
    # `2>/dev/null` alone is NOT enough: awk still exits 2 on a missing file,
    # and under `set -e` that killed the whole run (this is how the /pg block
    # came to print a header and no row). A sampler must never abort the bench.
    R=$(awk '/^VmRSS:/{print $2}' "/proc/$P/status" 2>/dev/null || true)
    [ -n "$R" ] && T=$((T + R))
  done
  echo "$T"
}

# High-water mark, summed over the same tree. This catches peaks the 50 ms
# sampler can step over: VmHWM is maintained by the kernel on every page fault,
# so it cannot miss a transient.
hwm_tree() {
  T=0
  for P in "$SPID" $(pgrep -P "$SPID" 2>/dev/null); do
    R=$(awk '/^VmHWM:/{print $2}' "/proc/$P/status" 2>/dev/null || true)
    [ -n "$R" ] && T=$((T + R))
  done
  echo "$T"
}

# Sets: RESULT_RPS RESULT_BYTES_PER_SEC RESULT_P95 RESULT_FAIL
#       RESULT_RSS (sampled peak)  RESULT_SETTLED (after the client stops)
run_one() {
  LABEL=$1
  URL=$2
  CONNS=${3:-50}
  # Optional wrk Lua script. wrk only does GET by default, and ab cannot POST a
  # body cleanly, so a POST row needs this - and a row measured by a different
  # client would not be comparable with the rest.
  SCRIPT=${4:-}

  : >/tmp/wirthy-samples.txt
  (
    while :; do
      R=$(rss_tree)
      [ -n "$R" ] && echo "$R" >>/tmp/wirthy-samples.txt
      sleep 0.05
    done
  ) &
  SAMPLER=$!

  if [ "$CLIENT" = wrk ]; then
    # -t2: two client threads (ab is single-threaded and caps out early).
    # A POST row passes a Lua script; empty expands to nothing, so the GET rows
    # are unchanged.
    SCRIPT_ARG=
    [ -n "$SCRIPT" ] && SCRIPT_ARG="-s $SCRIPT"
    timeout -s KILL $((DUR + 30)) \
      wrk -t2 -c"$CONNS" -d"${DUR}s" --latency $SCRIPT_ARG "$URL" >build/bench/wirthy-client.log 2>&1 || true
  else
    # ab wants a request COUNT, not a duration, and this used to pass
    # CONNS*DUR*20 = 5,000 requests at c=50. At 110k rps that is 45 MILLISECONDS
    # of load: the result was dominated by connection setup and ramp, and the
    # FIRST measured row (/health) came out at 57,650 - half of what the second
    # row measured, because the first run also paid for page-cache warm-up and
    # the client's own socket setup.
    #
    # Size the count from a MEASUREMENT of THIS route, not a guess and not a
    # rate carried over from a previous route: /health and /static 1 MiB differ
    # by ~40x, so a shared rate would ask a 3k-rps route for 550,000 requests,
    # time out mid-run and report a partial figure as if it were a result.
    AB_RATE=$(ab -k -q -n 2000 -c 10 "$URL" 2>/dev/null \
      | awk '/Requests per second/{printf "%.0f", $4}')
    AB_RATE=${AB_RATE:-20000}
    AB_N=$((AB_RATE * DUR))
    [ "$AB_N" -lt 20000 ] && AB_N=20000
    [ "$AB_N" -gt 3000000 ] && AB_N=3000000
    timeout -s KILL $((DUR + 120)) \
      ab -k -q -n "$AB_N" -c "$CONNS" "$URL" >build/bench/wirthy-client.log 2>&1 || true
  fi

  kill "$SAMPLER" 2>/dev/null || true
  SAMPLER=

  RESULT_RSS=$(awk '{if($1>m)m=$1} END{print m+0}' /tmp/wirthy-samples.txt)
  # Kernel-maintained high-water mark: cannot step over a transient the way a
  # 50 ms sample can. Reported alongside the sampled peak so they can be
  # cross-checked - if HWM is far above the sampled peak, the sampler missed it.
  RESULT_HWM=$(hwm_tree)
  # Settled: after the client stopped. Peak alone cannot distinguish "this route
  # needs more memory while working" from "this route RETURNS the memory".
  # Transient vs retained is the whole question for a file-serving path.
  sleep 0.5
  RESULT_SETTLED=$(rss_tree)

  if [ "$CLIENT" = wrk ]; then
    # wrk: "Requests/sec:  12345.67" ; "Transfer/sec:  1.23MB" ; "  95%   12.34ms"
    RESULT_RPS=$(awk '/Requests\/sec:/{printf "%.0f", $2}' build/bench/wirthy-client.log)
    # wrk reports a human string (1.23MB / 456.78KB), so normalise the unit.
    RESULT_BPS=$(awk '/Transfer\/sec:/{
        v=$2; u=v;
        gsub(/[0-9.]/,"",u);
        n=v; gsub(/[A-Za-z]/,"",n);
        if (u=="GB") n=n*1073741824; else if (u=="MB") n=n*1048576;
        else if (u=="KB") n=n*1024;
        printf "%.0f", n
      }' build/bench/wirthy-client.log)
    # wrk prints 50/75/90/99% and NO 95% line, so a /95%/ match always came back
    # empty and the column rendered "?" - a silently missing measurement. Fall
    # back to 99%, which is the nearest wrk actually reports, and the header says
    # which one it is.
    RESULT_P95=$(awk '/^ *95%/{print $2}' build/bench/wirthy-client.log)
    [ -n "$RESULT_P95" ] || RESULT_P95=$(awk '/^ *99%/{print $2}' build/bench/wirthy-client.log)
    # wrk prints the Non-2xx line ONLY when there are non-2xx responses, so an
    # empty match means zero - not "unmeasured". Defaulting to 0 rather than "?"
    # is what makes a clean run distinguishable from a broken parse.
    RESULT_FAIL=$(awk '/Non-2xx/{printf "%.0f", $NF}' build/bench/wirthy-client.log)
    [ -n "$RESULT_FAIL" ] || RESULT_FAIL=0
  else
    RESULT_RPS=$(awk '/Requests per second/{printf "%.0f", $4}' build/bench/wirthy-client.log)
    # ab prints "Transfer rate:  2894965.06 [Kbytes/sec] received" - the value is
    # field 3 AND it is Kbytes, so multiply. Getting either wrong yields a
    # confident zero, which is worse than an obvious failure.
    RESULT_BPS=$(awk '/Transfer rate/{printf "%.0f", $3 * 1024}' build/bench/wirthy-client.log)
    RESULT_P95=$(awk '/^ *95%/{print $2}' build/bench/wirthy-client.log)
    RESULT_FAIL=$(awk '/Failed requests/{print $3}' build/bench/wirthy-client.log)
  fi

  RESULT_RPS=${RESULT_RPS:-0}
  RESULT_BPS=${RESULT_BPS:-0}
  RESULT_P95=${RESULT_P95:-?}
  RESULT_FAIL=${RESULT_FAIL:-?}

  printf '%-26s %10s %12s %10s %8s %12s %12s %12s\n' \
    "$LABEL" "$RESULT_RPS" "$RESULT_BPS" "$RESULT_P95" "${RESULT_FAIL}" \
    "${RESULT_RSS}" "${RESULT_HWM}" "${RESULT_SETTLED}"
}

# Read one counter out of /stats. Absent means 0 - and the caller prints the
# raw value, so a missing route reads as "route not wired" rather than as zero.
#
# ABOVE THE BENCH_ONLY GUARD: it used to sit beside the /cached-slow rows that
# first needed it, which put it inside the guarded block - so a BENCH_ONLY=pg
# run reached the /pg arms with no stat_of and died "command not found".
stat_of() {
  curl $CURLFLAGS -m 5 "$SCHEME://127.0.0.1:$PORT/stats" 2>/dev/null \
    | tr ' ' '\n' | awk -F= -v k="$1" '$1==k {print $2; exit}' || true
}

# BENCH_ONLY=pg runs ONLY the Postgres route's arms and skips this table. It
# exists because the /pg 2x2 is run as its own PHASE by bench_all.sh - twice,
# plain and under BENCH_TLS=1 - and re-running the whole endpoint table to get
# there would triple the cost of `make bench`.
BENCH_ONLY=${BENCH_ONLY:-all}

if [ "$BENCH_ONLY" = all ]; then

echo "wirthy benchmark"
echo "  server  $SERVER (pid $SPID, port $PORT)"
echo "  client  $CLIENT$([ "$CLIENT" = wrk ] && echo ' (multi-threaded, -t2)')"
echo "  duration ${DUR}s per measurement, c=50"
echo
printf '%-26s %10s %12s %10s %8s %12s %12s %12s\n' \
  MEASUREMENT REQ/s BYTES/s p95 FAILURES PEAK_KB HWM_KB SETTLED_KB

# --- 1. request rate --------------------------------------------------------
run_one "/health (constant)"    "$SCHEME://127.0.0.1:$PORT/health" 50
run_one "/probe (echo)"         "$SCHEME://127.0.0.1:$PORT/probe"  50

# --- 1b. the REST endpoint: POST JSON, decode, re-encode, reply JSON ---------
# Both directions go through OUR serialization library (SupportJson over
# SupportValue), so this row prices the codec AND the request-body path - not
# just the router. wrk only does GET, hence the Lua script.
run_one "/json (POST, codec)" "$SCHEME://127.0.0.1:$PORT/json" 50 scripts/post_json.lua

# --- 2. file serving: two body shapes, matched sizes ------------------------
# /big builds the body into the write buffer. /static reads it from a file
# through a bounded buffer (`TFileBody`). The row label still says "sendfile"
# so runs stay comparable; the mechanism has not been sendfile since the file
# hook became a producer. At 1 KiB the difference is noise; at 1 MiB it is the
# whole point.
for SZ in $SIZES; do
  run_one "/big   ${SZ}B buffered" "$SCHEME://127.0.0.1:$PORT/big?n=$SZ" 50
done

# --- 2b. THE SAME BODY, SERVED FROM THE CACHE --------------------------------
# /cache?n=BYTES returns a body of exactly that size from a TCacheStore, so at
# matched sizes the three rows differ only in where the bytes come from:
# /big generates them into the write buffer, /static reads a file through a
# bounded buffer, /cache is a GET hit in the cache. The first request for a size
# populates the key; every later one is the hit the row measures.
#
# ONE known cost, stated: the cache's value is a VIEW into the store's block,
# and the response takes its own copy because the body outlives the handler.
# So this row prices "cache hit + copy into the arena", not a zero-copy path.
for SZ in $SIZES; do
  run_one "/cache ${SZ}B (hit)" "$SCHEME://127.0.0.1:$PORT/cache?n=$SZ" 50
done

# --- 2c. THE CACHE-ASIDE ROUTE, AND WHAT THE FILL GATE DOES ----------------
# /cached-slow?k=KEY is a HIT from TCacheStore, and a MISS goes through
# TCacheFill: one caller becomes the leader and produces the value off-thread
# (a real file read plus a byte scan - DeriveFromFile, NOT a Sleep), and every
# caller that arrives meanwhile PARKS and is answered when the leader is done.
#
# WHY A TTL, AND WHY THIS ROW CANNOT BE ONE-SHOT. With no deadline the FIRST
# request fills the key and every later one is an ordinary hit - a wrk run
# would price the hit path and call it a miss. So the stored value is given a
# SHORT TTL and the key re-expires UNDER LOAD, which is the realistic stampede
# (a hot key aging out) and the only way an HTTP row can measure the gate.
#
# THE CONTRAST IS TWO SERVER RUNS, SAME ROUTE, SAME PRODUCER, ONE FLAG:
#   gate ON   --cached-ttl ...            one producer per expiry
#   gate OFF  --cached-ttl ... --no-fill-gate   every caller runs its own
# and the NUMBER THAT MATTERS is `producer_runs` from /stats - an integer, not
# a ratio from a noise floor. (The in-process probe prices the same claim with
# no socket at all: `make cache-fill-bench`.)
FILL_BYTES=${BENCH_FILL_BYTES:-8388608}
FILL_TTL=${BENCH_FILL_TTL_MS:-50}
FILL_FILE="build/bench/fill-${FILL_BYTES}.bin"
if [ ! -f "$FILL_FILE" ] || [ "$(wc -c < "$FILL_FILE")" != "$FILL_BYTES" ]; then
  dd if=/dev/zero of="$FILL_FILE" bs=1024 count=$((FILL_BYTES / 1024)) 2>/dev/null
fi

# Start a server for the fill rows: same binary, the producer's file, the TTL,
# and (optionally) the gate turned OFF for the contrast arm.
start_fill_server() {
  for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
  sleep 0.5
  setsid nohup "$SERVER" --port "$PORT" --file "$FILL_FILE" \
    --cached-ttl "$FILL_TTL" $1 $TLSFLAG $WORKERSFLAG \
    >/tmp/wirthy-bench.log 2>&1 </dev/null &
  SPID=$(server_root_pid)
  [ -n "$SPID" ] || { echo "fill server restart failed" >&2; return 1; }
  READY=0
  for _ in $(seq 1 60); do
    if curl $CURLFLAGS -m 1 -o /dev/null "$SCHEME://127.0.0.1:$PORT/health" 2>/dev/null; then
      READY=1
      break
    fi
    sleep 0.1
  done
  [ "$READY" = 1 ] || return 1
  return 0
}

run_fill_arm() {
  LABEL=$1
  EXTRA=$2
  if ! start_fill_server "$EXTRA"; then
    echo "$LABEL: server never became ready" >&2
    return
  fi
  BEFORE=$(stat_of producer_runs)
  BEFORE=${BEFORE:-0}
  run_one "$LABEL" "$SCHEME://127.0.0.1:$PORT/cached-slow?k=bench" 50
  AFTER=$(stat_of producer_runs)
  AFTER=${AFTER:-0}
  echo "    -> $LABEL: producer_runs $BEFORE -> $AFTER  (one producer per expiry \
with the gate on; one per CALLER with it off)"
}

run_fill_arm "/cached-slow GATE ON" ""
run_fill_arm "/cached-slow GATE OFF" "--no-fill-gate"

# One server, one configured file: restart per size so --file matches.
for SZ in $SIZES; do
  for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
  sleep 0.5
  setsid nohup "$SERVER" --port "$PORT" --file "build/bench/static-$SZ.bin" \
    $TLSFLAG $WORKERSFLAG >/tmp/wirthy-bench.log 2>&1 </dev/null &
  SPID=$(server_root_pid)
  [ -n "$SPID" ] || { echo "restart failed for $SZ" >&2; continue; }

  # POLL FOR READINESS, do not sleep a guessed interval. A fixed 1.2 s measured a
  # server still starting and reported 1,228 rps for a 1 KiB file - a 75x error
  # that looked like a plausible result. A benchmark must not start before the
  # thing under test is ready.
  READY=0
  for _ in $(seq 1 60); do
    if curl $CURLFLAGS -m 1 -o /dev/null "$SCHEME://127.0.0.1:$PORT/health" 2>/dev/null; then
      READY=1
      break
    fi
    sleep 0.1
  done
  [ "$READY" = 1 ] || { echo "/static ${SZ}B: server never became ready" >&2; continue; }

  run_one "/static ${SZ}B file" "$SCHEME://127.0.0.1:$PORT/static" 50
done

fi   # BENCH_ONLY=all (the endpoint table above); BENCH_ONLY=pg skips it

# ---- /pg: a REAL Postgres query, contract-gated, transformed, cached --------
#
# THE INTEGRATED PATH over HTTP: the route runs a real query, gates the rows
# against a contract, transforms them in place, gates the transformed rows
# again, encodes to JSON - and answers from the cache when warm.
#
# THE 2x2 THE OPERATOR ASKED FOR: TLS on/off x cache on/off, on the SAME route.
#   TLS is the server's own flag (--tls-self-signed, as for every other row),
#   so this whole block simply runs twice - once plain, once under BENCH_TLS=1.
#
# TWO CACHE FLAGS, AND THEY ARE NOT THE SAME THING (this bit me once):
#   --no-fill-gate  only turns the stampede gate OFF. A HIT IS STILL A HIT.
#   --no-cache      the route never reads the store: EVERY request runs the
#                   whole producer. That is the true without-cache arm.
#
# NEEDS A POSTGRES. It reuses the private cluster `make pg-bench` starts (the
# pgbench data dir under build/, port PG_BENCH_PORT); if that is not running the
# arms are SKIPPED WITH A REASON rather than silently reading as zeros.
PG_BIN=${PG_BIN:-/usr/pgsql-19/bin}
PG_PORT=${BENCH_PG_PORT:-54400}
PG_ROWS=${BENCH_PG_ROWS:-5000}
PG_TTL=${BENCH_PG_TTL_MS:-200}
PG_PASS=${BENCH_PG_PASS:-pencil}
# THE CONNECTION POOL'S BOUND. A borrow with none free is REFUSED (the pool
# does not queue), so on the --no-cache --no-fill-gate arm - where EVERY caller
# borrows - it has to cover the client concurrency (c=50) or the row measures
# 503s. Override it with BENCH_PG_POOL when the arm is not the both-flags one.
#
# ONE POOL PER WORKER, so this is a TOTAL divided by the worker count: 4 workers
# x 64 = 256 connections against the private cluster's max_connections=200 made
# every /pg answer 502 "database: no pooled connection" - the pool could not
# open its clients, not a pool refusal. Keeping the TOTAL fixed avoids it.
PG_POOL_TOTAL=${BENCH_PG_POOL:-64}
PG_POOL=$((PG_POOL_TOTAL / WORKERS))
[ "$PG_POOL" -lt 1 ] && PG_POOL=1
pg_up() {
  "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PG_PORT" >/dev/null 2>&1
}
echo
if pg_up; then
  echo "--- /pg: a real query + contract gates + transform + JSON, rows=$PG_ROWS TTL=${PG_TTL}ms ---"
  start_pg_server() {
    for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
    sleep 0.5
    setsid nohup "$SERVER" --port "$PORT" \
      --pg-host 127.0.0.1 --pg-port "$PG_PORT" --pg-user postgres \
      --pg-pass "$PG_PASS" --pg-db postgres --pg-rows "$PG_ROWS" \
      --pg-ttl "$PG_TTL" --pg-pool-size "$PG_POOL" $1 $TLSFLAG $WORKERSFLAG \
      >/tmp/wirthy-bench-pg.log 2>&1 </dev/null &
    # SPID MUST BE THE NEW SERVER. Without this the /pg rows sampled the pid
    # the /static block left behind - already killed by the loop above - and
    # the awk over its missing /proc/status exited 2 under `set -e`, so the
    # script died right after the /pg header and printed NO row at all.
    SPID=$(server_root_pid)
    [ -n "$SPID" ] || { echo "pg server restart failed" >&2; return 1; }
    READY=0
    for _ in $(seq 1 60); do
      if curl $CURLFLAGS -m 1 -o /dev/null "$SCHEME://127.0.0.1:$PORT/health" 2>/dev/null; then
        READY=1
        break
      fi
      sleep 0.1
    done
    [ "$READY" = 1 ]
  }
  # ONE ARM: label + the extra server flag. Prints the throughput row, then the
  # DETAIL THE OPERATOR ASKED FOR: the payload size and the hit/miss/producer
  # counters, so the number is readable. READ THE COUNTERS TOGETHER: a cache-on
  # run is mostly HITS; `--no-cache` alone still COALESCES through the fill gate
  # (many waiters, few producers); only `--no-cache --no-fill-gate` is one
  # producer per caller.
  run_pg_arm() {
    LABEL=$1
    EXTRA=$2
    if ! start_pg_server "$EXTRA"; then
      echo "$LABEL: server never became ready" >&2
      return
    fi
    # THE PAYLOAD SIZE, from one real response (this is what the client parses
    # per request: the JSON the contract gates let through).
    PSIZE=$(curl $CURLFLAGS -m 10 -o /dev/null -w '%{size_download}' \
      "$SCHEME://127.0.0.1:$PORT/pg?k=probe" 2>/dev/null || echo 0)
    B0=$(stat_of producer_runs);  B0=${B0:-0}
    H0=$(stat_of fill_hits);      H0=${H0:-0}
    M0=$(stat_of fill_misses);    M0=${M0:-0}
    P0=$(stat_of pg_pool_refusals); P0=${P0:-0}
    run_one "$LABEL" "$SCHEME://127.0.0.1:$PORT/pg?k=bench" 50
    B1=$(stat_of producer_runs);  B1=${B1:-0}
    H1=$(stat_of fill_hits);      H1=${H1:-0}
    M1=$(stat_of fill_misses);    M1=${M1:-0}
    P1=$(stat_of pg_pool_refusals); P1=${P1:-0}
    echo "    -> payload ${PSIZE} B per response"
    echo "    -> producer_runs $B0 -> $B1   fill_hits $H0 -> $H1   fill_misses $M0 -> $M1"
    # THE CONNECTION POOL'S NUMBER. A borrow that finds no free connection is
    # REFUSED (MaxWaiters = 0) and the request answers 503 - so on an arm where
    # every caller runs a producer (--no-cache --no-fill-gate) the pool bound,
    # not the query, is what the row measures. Printed so that is visible.
    echo "    -> pg_pool_refusals $P0 -> $P1  (a refused borrow is a 503, not a producer)"
  }
  # THREE ARMS, and the middle one is NOT what its first label claimed.
  # `--no-cache` only skips the cache READ - the FILL GATE is still on, so
  # callers still coalesce onto one producer (measured: fill_misses 2,100 ->
  # producer_runs 41, waiters_joined 2,058). That is a legitimate arm (a warm
  # cache can never happen here), but "every request runs the producer" is only
  # true of the THIRD arm, `--no-cache --no-fill-gate`, where every caller runs
  # its own producer. Both are measured so the difference is visible.
  if [ -n "$TLSFLAG" ]; then
    run_pg_arm "/pg TLS  CACHE ON"  ""
    run_pg_arm "/pg TLS  NO CACHE (gate)" "--no-cache"
    run_pg_arm "/pg TLS  NO CACHE+NO GATE" "--no-cache --no-fill-gate"
  else
    run_pg_arm "/pg plain CACHE ON"  ""
    run_pg_arm "/pg plain NO CACHE (gate)" "--no-cache"
    run_pg_arm "/pg plain NO CACHE+NO GATE" "--no-cache --no-fill-gate"
  fi
else
  echo "--- /pg: SKIPPED - no Postgres on 127.0.0.1:$PG_PORT" \
       "(run 'make pg-bench' once to start the private cluster); nothing measured ---"
fi

echo
echo "Read it like this:"
echo "  - REQ/s is the reactor. /health vs /probe shows what parsing costs."
echo "  - BYTES/s is the file path. Compare /big and /static at the SAME size:"
echo "    /big generates into the write buffer, /static reads a file through a"
echo "    bounded buffer (TFileBody) - neither is sendfile any more, so the two"
echo "    rows differ by the read+copy, not by zero-copy."
echo "  - Three memory columns, because one is not enough:"
echo "      PEAK_KB     sampled every 50 ms during the run (may step over a spike)"
echo "      HWM_KB      kernel high-water mark, cannot miss a transient"
echo "      SETTLED_KB  0.5 s AFTER the client stops - what was RETAINED"
echo "    PEAK vs SETTLED is the question that matters for a data path: a route"
echo "    that climbs while working and drops back is fine; one that climbs and"
echo "    STAYS is a leak. Watch it as size grows: /big should climb with the body"
echo "    size, /static should not move at all."
