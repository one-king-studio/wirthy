#!/bin/sh
# bench_all.sh — THE benchmark. Every measurement the project quotes, one run.
#
# The problem this fixes: the numbers live in six scripts plus three make
# targets, each with its own port, its own duration and its own prerequisites,
# and none of them says what the others are. So "what does the server do" was
# answered by whichever script someone remembered - and rows were added to one
# place while the record said they were in another (the TLS-vs-plain table had no
# driver at all).
#
# Normalised here:
#   - ONE entry point: `make bench` runs this.
#   - ONE phase per question, in a fixed order, so two runs are comparable.
#   - EVERY phase reports its own result and the run ends with a summary of what
#     ran and what was skipped (with the reason).
#   - PER-PHASE DURATION comes from one variable, so a fast pass exists.
#
# Usage: scripts/bench_all.sh [scale]
#   scale  multiplies the per-phase duration. 1 = the default (about 3 minutes),
#          0.2 = a quick smoke pass.
#
# Order is deliberate: cheapest and most stable first, so a failure early does
# not waste a long run, and the phases that start their own servers are separated
# by a hard kill so a leaked process cannot pollute the next measurement.

set -u

SCALE=${1:-1}
PORT=${BENCH_PORT:-18080}
case "$SCALE" in
  ''|*[!0-9.]*) echo "bench-all: scale must be a number" >&2; exit 2 ;;
esac

BIN=${BENCH_BIN:-build/release/bin}
SERVER=$BIN/wirthy-server
[ -x "$SERVER" ] || { echo "bench-all: $SERVER is missing - run 'make release' first" >&2; exit 1; }

# scale a duration in whole seconds, never below 1
scaled() {
  awk -v d="$1" -v s="$SCALE" 'BEGIN { n = int(d * s + 0.5); if (n < 1) n = 1; printf "%d", n }'
}

DUR=$(scaled 5)        # per-measurement duration for the throughput phases
HOLD=$(scaled 2)       # how long to hold connections open in the concurrency phases

kill_strays() {
  for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
  sleep 0.6
}
trap kill_strays EXIT INT TERM

# Per-phase outcome, reported at the end. This is the part that makes the run
# HONEST: a phase that was skipped because a tool is missing must not look like
# a phase that passed.
RESULTS=$(mktemp)
cleanup_results() { rm -f "$RESULTS"; }

phase() {
  NAME=$1
  shift
  printf '\n=== %s\n' "$NAME"
  kill_strays
  if "$@"; then
    echo "PASS  $NAME" >> "$RESULTS"
  else
    echo "FAIL  $NAME" >> "$RESULTS"
  fi
}

skip() {
  NAME=$1
  REASON=$2
  printf '\n=== %s\n' "$NAME"
  echo "SKIPPED: $REASON"
  echo "SKIP  $NAME ($REASON)" >> "$RESULTS"
}

echo "wirthy benchmark - complete set"
echo "  binary   $SERVER"
echo "  scale    $SCALE  (per-measurement duration ${DUR}s)"
echo "  client   $(command -v wrk >/dev/null 2>&1 && echo wrk || echo ab)"
echo "  NOTE     run nothing else: a sweep once read 378k where the same config"
echo "           read 246k an hour later, because a leftover server was running."

# --- 1. throughput, file serving, and the /json codec row -------------------
# bench.sh owns the request-rate table, the buffered-vs-sendfile comparison and
# the three memory columns. It starts and stops its own servers.
phase "throughput and file serving (bench.sh)" \
  sh scripts/bench.sh "$PORT" "$DUR"

# --- 1b. the SAME table at 2 and 4 workers ----------------------------------
# Phase 1 measured everything at one worker. Scaling was only ever priced as a
# single /health number, so the per-endpoint cost of a cluster was unknown - and
# the three rows most likely to differ are the ones with per-process state: the
# /json codec (a per-request arena), /big (per-connection buffers) and the memory
# columns, which sum the worker tree because the supervisor holds no connection
# state.
workers_table() {
  W=$1
  BENCH_WORKERS=$W sh scripts/bench.sh "$PORT" "$DUR"
}
for W in 2 4; do
  phase "throughput and file serving at ${W} workers (bench.sh)" workers_table "$W"
done

# --- 2. TLS vs plain --------------------------------------------------------
# This table had NO driver: the documented figure (56,889 vs 101,312 rps) was
# produced by hand with ab, which cannot speak TLS. wrk can, so it is a row now:
# same route, same client, one flag apart.
tls_vs_plain() {
  TMPORT=18199
  kill_strays
  setsid nohup "$SERVER" --port "$PORT" --once-ms 45000 \
    >build/bench/tls-plain.log 2>&1 </dev/null &
  i=0; while [ $i -lt 100 ]; do
    curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null && break
    i=$((i + 1)); sleep 0.05 2>/dev/null || sleep 1
  done
  PLAIN=$(wrk -t2 -c50 -d"${DUR}s" "http://127.0.0.1:$PORT/health" 2>/dev/null \
    | awk '/Requests\/sec:/{printf "%.0f", $2}')
  kill_strays

  setsid nohup "$SERVER" --port "$TMPORT" --tls-self-signed --once-ms 45000 \
    >build/bench/tls-tls.log 2>&1 </dev/null &
  i=0; while [ $i -lt 100 ]; do
    # -k is not optional: the certificate is ephemeral and self-signed.
    curl -sk -m 1 -o /dev/null "https://127.0.0.1:$TMPORT/health" 2>/dev/null && break
    i=$((i + 1)); sleep 0.1 2>/dev/null || sleep 1
  done
  TLS=$(wrk -t2 -c50 -d"${DUR}s" "https://127.0.0.1:$TMPORT/health" 2>/dev/null \
    | awk '/Requests\/sec:/{printf "%.0f", $2}')
  kill_strays

  printf '%-22s %10s req/s\n' "plain" "${PLAIN:-0}"
  printf '%-22s %10s req/s\n' "tls-self-signed" "${TLS:-0}"
  [ "${PLAIN:-0}" -gt 0 ] && [ "${TLS:-0}" -gt 0 ] || return 1
  awk -v p="$PLAIN" -v t="$TLS" 'BEGIN {
    printf "%-22s %9.1f%%\n", "tls cost", (t - p) * 100.0 / p
  }'
  return 0
}
if command -v wrk >/dev/null 2>&1; then
  phase "TLS vs plain throughput" tls_vs_plain
else
  skip "TLS vs plain throughput" "wrk is required (ab cannot speak TLS)"
fi

# --- 3. connections per thread: the 10k claim -------------------------------
# poc.sh measures ONE thread holding 10,000 open connections with traffic - the
# architecture's central claim. It needs ab, which is the independent client.
if command -v ab >/dev/null 2>&1; then
  # Scale the request COUNT too, and never below 10,000 - poc.sh's own comment
  # warns that a small count measures connection setup rather than the server.
  POC_REQS=$(awk -v s="$SCALE" 'BEGIN { n = int(100000 * s + 0.5); if (n < 10000) n = 10000; printf "%d", n }')
  phase "10k connections on one thread (poc.sh)" \
    sh scripts/poc.sh "$PORT" "$POC_REQS"
else
  skip "10k connections on one thread" "ab (apache2-utils) is required"
fi

# --- 4. TLS at 10k connections ---------------------------------------------
# The claim that needed a client sharing no code with the server: python's
# asyncio + OpenSSL. Held idle and ramped, because an unramped burst is bounded
# by handshake CPU rather than by capacity (see tls-instant-vs-ramped.md).
#
# THE RAMP IS 30 s, NOT 10, AND THAT IS THE DOCUMENTED ARITHMETIC. One worker
# completes ~338 TLS handshakes/s, so 10,000 of them take ~30 s of wall time.
# Ramping over 10 s asks for 1,000/s - three times the service rate - so the
# tail waits ~30 s and the 10 s HandshakeTimeoutMs kills it. Measured:
#
#   ramp 10 s, 1 worker  -> 8,831-9,847 established, 153-1,169 deadline kills
#   ramp 30 s, 1 worker  -> 10,000 established, 0 failures, p99 690 ms
#   ramp 10 s, 4 workers -> 10,000 established, 0 failures, p99 286 ms
#
# A 30 s ramp keeps the "one thread" claim intact. The alternative remedy from
# tls-instant-vs-ramped.md - four workers - is what the worker-scaling phase
# measures; this phase stays single-threaded on purpose.
if command -v python3 >/dev/null 2>&1; then
  tls_10k() {
    kill_strays
    setsid nohup "$SERVER" --port "$PORT" --tls-self-signed --once-ms 90000 \
      >build/bench/tls10k.log 2>&1 </dev/null &
    i=0; while [ $i -lt 100 ]; do
      curl -sk -m 1 -o /dev/null "https://127.0.0.1:$PORT/health" 2>/dev/null && break
      i=$((i + 1)); sleep 0.1 2>/dev/null || sleep 1
    done
    python3 scripts/tlsload.py "$PORT" 10000 --ramp 30 --hold "$HOLD" --proc wirthy-server
  }
  phase "TLS at 10k connections (tlsload.py)" tls_10k
else
  skip "TLS at 10k connections" "python3 is required"
fi

# --- 5. worker scaling ------------------------------------------------------
# Does throughput scale with processes? Needs wrk: ab saturates first.
if command -v wrk >/dev/null 2>&1; then
  phase "worker scaling (scale_workers.sh)" \
    sh scripts/scale_workers.sh 18200 "$DUR" 8
else
  skip "worker scaling" "wrk is required (ab saturates first)"
fi

# --- 6. what logging costs the request path ---------------------------------
phase "logging cost to the request path (logcost.sh)" \
  sh scripts/logcost.sh 18430 "$DUR"

# --- 6b. what the FIREWALL costs the request path ---------------------------
#
# THE GATE ON THE REAL REQUEST PATH, over HTTP, against the release server -
# not the microbench. `make firewall-bench` prices the compiled rule set in
# nanoseconds from inside one process; this prices what a deployment actually
# pays: the middleware link, the facts built from a real TRequest, the walk,
# and (for one arm) the action.
#
# FOUR ARMS, one flag apart, so the number is a DELTA and not an opinion:
#
#   plain        no chain at all - the direct dispatch path
#   none         --firewall with an EMPTY rule set: the link runs, matches
#                nothing, and the request continues. This is the FLOOR: it
#                isolates "the chain exists" from "a rule set exists".
#   scan         --firewall with TEN rules that all miss: the walk itself.
#   gate         --firewall with ONE rule that FIRES on /health: walk + action.
#
# The rule set is written by scripts/fw_rules.sh into build/fwbench/, so a
# fresh checkout runs. A rule the loader cannot read FAILS the load and the
# server logs why - the fixture is the firewall's own text form on purpose, so
# a wrong fixture is caught by the load rather than measured as "no rules".
fw_phase() {
  # The client must be wrk here: ab is single-threaded and saturates before the
  # server does, which is the same reason the TLS and scaling phases need it.
  command -v wrk >/dev/null 2>&1 || {
    echo "wrk is required (ab saturates first)"
    return 1
  }
  FWROOT=build/fwbench
  mkdir -p "$FWROOT"
  FWPORT=18290

  # ONE RUN IS NOT A MEASUREMENT. Three interleaved reps of the same binary
  # came out plain 91k / 81k / 94k — a ±13% spread, WIDER than the effect being
  # measured (the empty-chain arm was -1.3% in one run and -12% in another).
  # So each arm is taken FW_REPS times, INTERLEAVED (a whole rep of every arm
  # before the next rep, so a machine that slows down mid-run does not punish
  # one arm), and the MEDIAN is reported.
  FW_REPS=${FW_REPS:-3}

  # fw_one <label> [extra server flags...] -> one req/s reading on /health
  fw_one() {
    LABEL=$1
    shift
    kill_strays
    setsid nohup "$SERVER" --port "$FWPORT" --once-ms 60000 "$@" \
      >"$FWROOT/$LABEL.log" 2>&1 </dev/null &
    i=0; while [ $i -lt 100 ]; do
      curl -s -m 1 -o /dev/null "http://127.0.0.1:$FWPORT/health" 2>/dev/null && break
      i=$((i + 1)); sleep 0.05 2>/dev/null || sleep 1
    done
    RPS=$(wrk -t2 -c50 -d"${DUR}s" "http://127.0.0.1:$FWPORT/health" 2>/dev/null \
      | awk '/Requests\/sec:/{printf "%.0f", $2}')
    kill_strays
    echo "${RPS:-0}"
  }

  # median of a space-separated list, on stdout
  fw_median() {
    echo "$1" | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -n | awk '
      { v[NR] = $1 }
      END {
        if (NR == 0) { print 0; exit }
        if (NR % 2) { print v[(NR + 1) / 2]; exit }
        print int((v[NR / 2] + v[NR / 2 + 1]) / 2)
      }'
  }

  # The rules the three firewall arms load. Written fresh per rep, because the
  # arms share one directory and the last writer would otherwise decide.
  fw_rules() { sh scripts/fw_rules.sh "$FWROOT" "$1"; }

  # bare `plain` has no rules directory to read, so its setup is a no-op.
  fw_arm() {
    LABEL=$1
    RULES=$2
    shift 2
    [ -n "$RULES" ] && fw_rules "$RULES"
    ACC=""
    R=1
    while [ "$R" -le "$FW_REPS" ]; do
      ONE=$(fw_one "$LABEL" "$@")
      [ "${ONE:-0}" -gt 0 ] || return 1
      ACC="$ACC $ONE"
      R=$((R + 1))
    done
    MED=$(fw_median "$ACC")
    printf '%-10s median %8s req/s   (reps:%s)\n' "$LABEL" "$MED" "$ACC"
    eval "FW_${LABEL}=\$MED"
    return 0
  }

  fw_arm plain ""          || return 1
  fw_arm none  none  --firewall "$FWROOT" || return 1
  fw_arm scan  scan  --firewall "$FWROOT" || return 1
  fw_arm gate  gate  --firewall "$FWROOT" || return 1

  echo
  awk -v p="$FW_plain" -v n="$FW_none" -v s="$FW_scan" -v g="$FW_gate" 'BEGIN {
    if (p <= 0) exit 1
    printf "%-24s %9.1f%%   %8.0f req/s\n", "chain (empty set)", (n - p) * 100.0 / p, p - n
    printf "%-24s %9.1f%%   %8.0f req/s\n", "10-rule scan (miss)", (s - p) * 100.0 / p, p - s
    printf "%-24s %9.1f%%   %8.0f req/s\n", "1-rule gate (fires)", (g - p) * 100.0 / p, p - g
  }'
  return 0
}
phase "what the firewall costs the request path (--firewall)" fw_phase


# --- 7. what the queue costs -------------------------------------------------
# No server needed: queue-bench starts its own worker on an ephemeral port over
# a temp SQLite file, and prints its own table (the in-process store floor, the
# push/pop rates, and the BPOP wakeup). It is a binary rather than a script
# because the numbers come from inside the process.
QUEUEBENCH=$BIN/queue-bench
if [ -x "$QUEUEBENCH" ]; then
  phase "what the queue costs (queue-bench)" "$QUEUEBENCH" "$DUR" 127.0.0.1
else
  skip "what the queue costs" "$QUEUEBENCH is missing - run 'make queue-bench' first"
fi

# --- 8. what the cache-fill gate buys ----------------------------------------
# No socket, no reactor, no HTTP: the gate, the store and a REAL producer priced
# in-process. THE HEADLINE IS A COUNT - producer runs per burst, 1.00 with the
# gate and N without - because a stampede gate does not make the producer
# faster, it makes it run FEWER TIMES. The producer is DeriveFromFile (a file
# read plus a byte scan), not a Sleep.
#
# TWO ARMS, because they price different work: a page-cached 1 MiB file is ~1 ms
# of CPU scan, and 64 MiB with O_DIRECT is a real disk read (~52 ms a run, where
# the ungated burst is 3.3 SECONDS). The files are created here so a fresh
# checkout runs either way - build/ is gitignored.
#
# THIS PHASE CAN FAIL, and on the claim rather than on the exit code: the gate
# arm must read 1.00 producer runs per burst and the ungated arm must read one
# per caller. A defect that made the gate stop coalescing would show as a
# number, not as a crash.
FILLBENCH=$BIN/cache-fill-bench
if [ -x "$FILLBENCH" ]; then
  cache_fill_phase() {
    mkdir -p build/bench
    [ -f build/bench/static-1048576.bin ] || \
      dd if=/dev/zero of=build/bench/static-1048576.bin bs=1024 count=1024 2>/dev/null
    [ -f build/bench/fill-64mb.bin ] || \
      dd if=/dev/zero of=build/bench/fill-64mb.bin bs=1M count=64 2>/dev/null
    ITERS=$(scaled 20)
    ITERS64=$(scaled 10)
    OUT=$(mktemp)
    echo '--- page-cached 1 MiB (CPU scan) ---'
    "$FILLBENCH" build/bench/static-1048576.bin 64 "$ITERS" >"$OUT" 2>&1 || {
      cat "$OUT"; rm -f "$OUT"; return 1; }
    cat "$OUT"
    ON=$(awk '/producer runs \/ burst/{print $5}' "$OUT")
    OFF=$(awk '/producer runs \/ burst/{print $6}' "$OUT")
    rm -f "$OUT"
    awk -v on="${ON:-0}" -v off="${OFF:-0}" \
      'BEGIN { exit !(on + 0 == 1 && off + 0 == 64) }' || {
      echo "cache-fill-bench: expected 1 producer run per burst with the gate and"
      echo "  64 without; got ${ON:-?} and ${OFF:-?}" >&2
      return 1
    }
    echo
    echo '--- 64 MiB with O_DIRECT (real disk) ---'
    "$FILLBENCH" build/bench/fill-64mb.bin 64 "$ITERS64" direct || return 1
    return 0
  }
  phase "what the cache-fill gate buys (cache-fill-bench)" cache_fill_phase
else
  skip "what the cache-fill gate buys" \
    "$FILLBENCH is missing - run 'make cache-fill-bench' first"
fi

# --- 9. what the data frame costs --------------------------------------------
# Two in-process benches, no socket and no reactor: `transform-bench` settles the
# LAYOUT (rowmap vs boxed columns vs typed columns), and `dataframe-bench` prices
# the SHIPPED type at scale (64 columns, one batch of rows) in rows/s and
# bytes/row. Both were ONLY ever run by hand, so a regression in the frame was
# invisible to this suite - the RowAt call-per-row that halved the scan rate sat
# here unnoticed for a day. That is why they are a phase now.
#
# NOT a pass/fail gate on a number: machine speed moves rows/s by tens of
# percent, so asserting a rate would fail a slow box rather than a regression.
# It fails on a MISSING or CRASHING bench, and the table is the record.
DATAFRAMEBENCH=$BIN/dataframe-bench
TRANSFORMBENCH=$BIN/transform-bench
if [ -x "$DATAFRAMEBENCH" ] && [ -x "$TRANSFORMBENCH" ]; then
  dataframe_phase() {
    REPT=$(scaled 3)
    echo '--- transform-bench: the three layouts, 200k rows x 5 cols ---'
    "$TRANSFORMBENCH" 200000 || return 1
    echo
    echo "--- dataframe-bench: the real TDataFrame, 200k x 64, best of $REPT ---"
    "$DATAFRAMEBENCH" 200000 64 "$REPT" || return 1
    return 0
  }
  phase "what the data frame costs (transform-bench, dataframe-bench)" dataframe_phase
else
  skip "what the data frame costs" \
    "$DATAFRAMEBENCH / $TRANSFORMBENCH is missing - run 'make dataframe-bench' first"
fi

# --- 10. the /pg route: query -> contracts -> JSON, cache ON/OFF, TLS --------
#
# THE INTEGRATED PATH over HTTP, AND THE ONLY PHASE THAT MEASURES A ROUTE TIED
# TO A REAL DATABASE. It was NOT in `make bench` at all: bench.sh has had the
# /pg 2x2 since f56211a, but bench_all.sh never passed BENCH_TLS (so the TLS
# arms never ran) and never started the cluster (so the phase was skipped with
# "no Postgres"). The arms below are the 2x2 - TLS on/off x cache on/off - and
# the TLS ones caught the `paPark` hang (e64cecb), which is exactly the kind of
# defect only the full sweep finds.
#
# bench.sh owns the rows; this phase supplies the cluster and the two flag
# combinations (plain, then BENCH_TLS=1). It reuses the same private cluster
# `make pg-bench` starts, under build/pgbench on port 54400.
PG_BIN=${PG_BIN:-/usr/pgsql-19/bin}
PG_PORT=${PG_BENCH_PORT:-54400}
pg_phase() {
  mkdir -p build/pgbench
  [ -f build/pgbench/pw ] || printf 'pencil\n' > build/pgbench/pw
  [ -d build/pgbench/data ] || "$PG_BIN/initdb" -D "$(pwd)/build/pgbench/data" \
    -U postgres --auth=scram-sha-256 --pwfile=build/pgbench/pw --no-sync \
    > build/pgbench/initdb.log 2>&1
  "$PG_BIN/pg_ctl" -D "$(pwd)/build/pgbench/data" stop -m immediate \
    > build/pgbench/stale.log 2>&1 || true
  "$PG_BIN/pg_ctl" -D "$(pwd)/build/pgbench/data" -l "$(pwd)/build/pgbench/pg.log" \
    -o "-p $PG_PORT -k $(pwd)/build/pgbench -c listen_addresses=127.0.0.1 -c max_connections=200" \
    start > build/pgbench/ctl.log 2>&1
  i=0
  while [ $i -lt 60 ]; do
    "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PG_PORT" >/dev/null 2>&1 && break
    i=$((i + 1)); sleep 0.5
  done
  if ! "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PG_PORT" >/dev/null 2>&1; then
    echo "the private cluster never became ready (build/pgbench/pg.log)"
    return 1
  fi

  RC=0
  echo '--- /pg plain: the 2x2 (TLS off) ---'
  BENCH_ONLY=pg sh scripts/bench.sh "$PORT" "$DUR" || RC=1
  if command -v wrk >/dev/null 2>&1; then
    echo
    echo '--- /pg TLS: the same 2x2 over https (BENCH_TLS=1) ---'
    BENCH_ONLY=pg BENCH_TLS=1 sh scripts/bench.sh "$PORT" "$DUR" || RC=1
  else
    echo "the TLS arms need wrk (ab cannot speak TLS) - skipped"
  fi

  "$PG_BIN/pg_ctl" -D "$(pwd)/build/pgbench/data" stop -m immediate \
    > build/pgbench/stop.log 2>&1 || true
  return "$RC"
}

if [ -x "$PG_BIN/pg_ctl" ]; then
  phase "the /pg route over HTTP: query -> contracts -> JSON, cache ON/OFF, TLS (bench.sh)" pg_phase
else
  skip "the /pg route over HTTP" \
    "no Postgres at $PG_BIN (make pg-bench starts the private cluster, or set PG_BIN)"
fi

# --- summary ----------------------------------------------------------------
echo
echo "=== summary"
FAILED=0
while IFS= read -r line; do
  printf '  %s\n' "$line"
  # Capture the verdict BEFORE the file is removed - the first version cleaned
  # up first and then grepped a deleted file, so a failing phase exited 0.
  case "$line" in
    FAIL*) FAILED=1 ;;
  esac
done < "$RESULTS"
cleanup_results
exit "$FAILED"
