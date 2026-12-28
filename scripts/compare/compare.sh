#!/bin/sh
# compare.sh — the cross-runtime comparable: ours vs Go+Redis vs Node+Redis.
#
# WHY THIS EXISTS. Every other bench in this tree compares wirthy against
# itself (a before/after, a worker scaling, one route against another). That
# answers "did we regress?" and not "is this fast?". This runs the same two
# routes, on the same machine, through the same client, against a Go net/http
# server and a Node http server, each backed by a real Redis.
#
# WHAT IS BEING PRICED, AND THE ONE DELIBERATE ASYMMETRY: ours serves
# /cache?n=1024 from an IN-PROCESS TCacheStore; Go and Node each do one Redis
# GET of the same 1 KiB value over a pooled persistent connection. That is the
# deployment difference being priced (an in-process store needs no hop), not an
# accident — so read the absolute rates with it in mind, and read the
# /health -> /cache delta as the cache access alone.
#
# THE NUMBERS (2026-12-19, recorded in docs/research/benchmarks.md § "The cache
# against Redis, Go+Redis and Node+Redis"): single-threaded, ours is faster at
# both routes — 1.4x at /health, 2.4x at /cache — and uses ~18 MB against
# Go+Redis 40 MB and Node+Redis 114 MB.
#
# USAGE: make compare-bench
#        COMPARE_DUR=5 make compare-bench
#        COMPARE_SKIP="go node" make compare-bench    (skip a stack by name)
#
# PORTS ARE FIXED: redis 6399, wirthy $COMPARE_WIRTHY_PORT (18080), go 18601
# and node 18602 (the last two are in the two servers' own source — one file
# each, the port is at the top). A stack whose runtime is missing is SKIPPED
# WITH A REASON, never reported as a zero.
set -eu

DUR=${COMPARE_DUR:-3}
WIRTHY_PORT=${COMPARE_WIRTHY_PORT:-18080}
GO_PORT=18601
NODE_PORT=18602
REDIS_PORT=${COMPARE_REDIS_PORT:-6399}
SKIP=${COMPARE_SKIP:-}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
SERVER=$ROOT/build/release/bin/wirthy-server
OUT=$ROOT/build/compare
mkdir -p "$OUT"

skipped() {  # name -> 0 when COMPARE_SKIP names it
  case " $SKIP " in *" $1 "*) return 0 ;; esac
  return 1
}

command -v wrk >/dev/null 2>&1 || {
  echo "compare: no wrk — install it (a curl or ab run would not be comparable)" >&2
  exit 1
}
[ -x "$SERVER" ] || {
  echo "compare: $SERVER is missing — run 'make release' first" >&2
  exit 1
}

PIDS=
REDIS_PID=
cleanup() {
  for P in $PIDS; do kill "$P" 2>/dev/null || true; done
  [ -n "$REDIS_PID" ] && kill "$REDIS_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# --- Redis, on the port the two handlers expect ------------------------------
if redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
  echo "compare: reusing the Redis already on 127.0.0.1:$REDIS_PORT"
else
  command -v redis-server >/dev/null 2>&1 || {
    echo "compare: no redis-server — the Go/Node arms do one Redis GET each" >&2
    exit 1
  }
  redis-server --port "$REDIS_PORT" --save '' --appendonly no \
    --bind 127.0.0.1 --daemonize no >"$OUT/redis.log" 2>&1 &
  REDIS_PID=$!
  for _ in $(seq 1 100); do
    redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1 && break
    sleep 0.05
  done
  redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1 || {
    echo "compare: redis-server never answered on $REDIS_PORT" >&2
    exit 1
  }
fi
# The 1 KiB value both handlers GET, seeded once (a GET of a missing key would
# price the miss path, not the cache read).
redis-cli -p "$REDIS_PORT" set body:1024 \
  "$(printf 'v%.0s' $(seq 1 1024))" >/dev/null

# --- RSS sampled DURING the run, not after -----------------------------------
rss_tree() {
  T=0
  for P in "$1" $(pgrep -P "$1" 2>/dev/null); do
    # A sampler racing a dying process must never abort the run.
    R=$(awk '/^VmRSS:/{print $2}' "/proc/$P/status" 2>/dev/null || true)
    [ -n "$R" ] && T=$((T + R))
  done
  echo "$T"
}

wait_up() {  # url -> 0 when it answers
  for _ in $(seq 1 100); do
    curl -s -m 1 -o /dev/null "$1" 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

# One measurement: LABEL URL PID. Prints the row.
#
# EVERY VARIABLE HERE IS PREFIXED. sh has no `local` outside a function body
# scoped to nothing portable, and these used to be plain LABEL/URL/PID/RPS -
# which CLOBBERED THE CALLER'S LABEL, so the Go rows printed as
# "Go Go GOMAXPROCS=1 (1 thr) /health /cache".
run_arm() {
  ARM_LABEL=$1
  ARM_URL=$2
  ARM_PID=$3
  : >"$OUT/samples.txt"
  (
    while :; do
      rss_tree "$ARM_PID" >>"$OUT/samples.txt"
      sleep 0.05
    done
  ) &
  ARM_SAMPLER=$!
  timeout -s KILL $((DUR + 30)) wrk -t2 -c50 -d"${DUR}s" --latency "$ARM_URL" \
    >"$OUT/client.log" 2>&1 || true
  kill "$ARM_SAMPLER" 2>/dev/null || true
  ARM_RPS=$(awk '/Requests\/sec:/{printf "%.0f", $2}' "$OUT/client.log")
  ARM_BPS=$(awk '/Transfer\/sec:/{
      v=$2; u=v; gsub(/[0-9.]/,"",u);
      n=v; gsub(/[A-Za-z]/,"",n);
      if (u=="GB") n=n*1073741824; else if (u=="MB") n=n*1048576;
      else if (u=="KB") n=n*1024;
      printf "%.0f", n }' "$OUT/client.log")
  ARM_PEAK=$(awk '{if($1>m)m=$1} END{print m+0}' "$OUT/samples.txt")
  sleep 0.5
  ARM_SETTLED=$(rss_tree "$ARM_PID")
  printf '%-28s %10s %12s %10s %12s\n' "$ARM_LABEL" "${ARM_RPS:-0}" \
    "${ARM_BPS:-0}" "${ARM_PEAK:-0}" "$ARM_SETTLED"
}

# --- ours --------------------------------------------------------------------
start_wirthy() {  # workers
  "$SERVER" --port "$WIRTHY_PORT" --workers "$1" \
    >"$OUT/wirthy.log" 2>&1 </dev/null &
  WPID=$!
  PIDS="$PIDS $WPID"
  wait_up "http://127.0.0.1:$WIRTHY_PORT/health" || {
    echo "compare: wirthy-server never answered" >&2
    return 1
  }
  # WARM THE STORE: the first hit for a size populates the key, and that miss
  # would otherwise be paid inside the measured run.
  curl -s -m 5 -o /dev/null "http://127.0.0.1:$WIRTHY_PORT/cache?n=1024" || true
}

printf '%-28s %10s %12s %10s %12s\n' STACK REQ/s BYTES/s PEAK_KB SETTLED_KB

start_wirthy 1
run_arm "ours, 1 worker /health"     "http://127.0.0.1:$WIRTHY_PORT/health" "$WPID"
run_arm "ours, 1 worker /cache"      "http://127.0.0.1:$WIRTHY_PORT/cache?n=1024" "$WPID"
kill "$WPID" 2>/dev/null || true
sleep 0.5

start_wirthy 4
run_arm "ours, 4 workers /health"    "http://127.0.0.1:$WIRTHY_PORT/health" "$WPID"
run_arm "ours, 4 workers /cache"     "http://127.0.0.1:$WIRTHY_PORT/cache?n=1024" "$WPID"
kill "$WPID" 2>/dev/null || true
sleep 0.5

# --- Go ----------------------------------------------------------------------
# TWO ARMS, and the second is the point: Go defaults to one OS thread per CPU
# (12 here) while ours is one thread per worker. Reading only the default would
# compare 12 threads against 1.
run_go() {  # label gomaxprocs("" = default)
  LABEL=$1
  GMP=$2
  if [ -n "$GMP" ]; then
    GOMAXPROCS="$GMP" "$OUT/go-redis-compare" "127.0.0.1:$REDIS_PORT" \
      >"$OUT/go.log" 2>&1 &
  else
    "$OUT/go-redis-compare" "127.0.0.1:$REDIS_PORT" >"$OUT/go.log" 2>&1 &
  fi
  GPID=$!
  PIDS="$PIDS $GPID"
  wait_up "http://127.0.0.1:$GO_PORT/health" || {
    echo "compare: the Go server never answered" >&2
    return 1
  }
  run_arm "Go $LABEL /health" "http://127.0.0.1:$GO_PORT/health" "$GPID"
  run_arm "Go $LABEL /cache"  "http://127.0.0.1:$GO_PORT/cache" "$GPID"
  kill "$GPID" 2>/dev/null || true
  sleep 0.3
}

if skipped go; then
  echo "compare: GO SKIPPED (COMPARE_SKIP)"
elif command -v go >/dev/null 2>&1; then
  ( cd "$HERE/go-redis" && go build -o "$OUT/go-redis-compare" . ) || {
    echo "compare: the Go comparable did not build" >&2
    exit 1
  }
  run_go "GOMAXPROCS=1 (1 thr)" 1
  run_go "default (nproc threads)" ""
else
  echo "compare: GO SKIPPED — no 'go' on PATH"
fi

# --- Node --------------------------------------------------------------------
if skipped node; then
  echo "compare: NODE SKIPPED (COMPARE_SKIP)"
elif command -v node >/dev/null 2>&1; then
  node "$HERE/node-redis/server.js" >"$OUT/node.log" 2>&1 &
  NPID=$!
  PIDS="$PIDS $NPID"
  wait_up "http://127.0.0.1:$NODE_PORT/health" || {
    echo "compare: the Node server never answered" >&2
    exit 1
  }
  run_arm "Node (1 thread) /health" "http://127.0.0.1:$NODE_PORT/health" "$NPID"
  run_arm "Node (1 thread) /cache"  "http://127.0.0.1:$NODE_PORT/cache" "$NPID"
  kill "$NPID" 2>/dev/null || true
else
  echo "compare: NODE SKIPPED — no 'node' on PATH"
fi

echo
echo "Read it like this:"
echo "  - /health is the HTTP stack alone; /cache adds one cache read."
echo "  - Ours reads an IN-PROCESS store; Go/Node cross loopback to Redis."
echo "    That delta is the deployment difference, not a like-for-like speedup."
echo "  - Go defaults to one OS thread per CPU; ours is one thread per worker."
echo "    Compare Go 'GOMAXPROCS=1' against ours 1 worker, and Go default"
echo "    against ours 4 workers (the closest thread counts on this machine)."
echo "  - PEAK_KB is sampled every 50 ms; SETTLED_KB is 0.5 s after the client"
echo "    stops — what was retained. Go/Node include their Redis process's RSS"
echo "    only if it is in the named tree; the doc's table adds it by hand."
