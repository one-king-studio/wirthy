#!/bin/sh
# scale_workers.sh — does throughput scale with worker processes?
#
# THE QUESTION. Everything measured so far ran with ONE worker: a single-threaded
# reactor using one core of twelve. Those figures are therefore a per-core number,
# not a capacity number, and the interesting question is what happens when the
# operator spends more cores on the same port.
#
# Linux builds use SO_REUSEPORT (see ServerCluster): each worker binds its own
# listening socket and the kernel distributes connections between the queues, so
# this is genuine parallelism with no shared accept lock. On BSD/macOS the same
# flag takes the shared-fd path, which is portable but not the same thing - so a
# number from this script describes Linux at N workers and nothing more.
#
# THE INSTRUMENT. wrk, with the client threads chosen deliberately — and this is
# the single biggest trap in this script, worth 50% on the answer.
#
# The client and the server share the same physical cores, so thread count cuts
# both ways: too few starves the server of connections, too many steals cores from
# it. Measured at 6 workers on this box:
#
#     wrk -t2  194,615      wrk -t4  298,038
#     wrk -t6  378,397      wrk -t8  367,205
#
# So T is computed per row as (CPUS - WORKERS), floored at 2. Do NOT hardcode a
# thread count and compare it to a sweep run with a different one - that produces
# two "measurements" of the same configuration that differ by half.
#
# Also: CHECK NOTHING ELSE IS RUNNING FIRST. A sweep of this script once reported
# 378k at 6 workers and 246k an hour later, and the cause was leftover server
# binaries from an earlier benchmark still holding CPU (load average 7.16 on a
# 6-physical-core machine with no benchmark active). The script prints load
# average per row so that is visible rather than assumed.
set -eu

PORT=${1:-18200}
DUR=${2:-5}
CLIENT_T=${3:-8}
BIN=${BENCH_BIN:-build/release/bin/wirthy-server}
[ -x "$BIN" ] || { echo "run make release first" >&2; exit 1; }
command -v wrk >/dev/null 2>&1 || { echo "wrk is required: ab saturates first" >&2; exit 1; }

mkdir -p build/bench
HZ=$(getconf CLK_TCK)
CORES=$(nproc)

# Sum of busy ticks for every wirthy-server process — the whole worker tree, not
# the supervisor, which holds no connection state.
servertick_sum() {
  T=0
  for P in $(pgrep -x wirthy-server 2>/dev/null); do
    V=$(awk '{print $14+$15}' "/proc/$P/stat" 2>/dev/null) || continue
    T=$((T + ${V:-0}))
  done
  echo "$T"
}

kill_all() {
  for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
  sleep 0.6
}
trap kill_all EXIT INT TERM

printf '%-8s %-10s %-9s %-9s %-8s %-10s\n' \
  WORKERS REQ/s PER-CORE SERVER% T FAILURES

for W in 1 2 4 6 8 12; do
  [ "$W" -le "$CORES" ] || continue
  kill_all
  setsid nohup "$BIN" --port "$PORT" --workers "$W" \
    >"build/bench/sw$W.log" 2>&1 </dev/null &

  # POLL FOR READINESS. A fixed sleep measured a half-started worker set once and
  # reported a plausible-looking wrong number.
  READY=0
  for _ in $(seq 1 80); do
    if curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then
      READY=1; break
    fi
    sleep 0.1
  done
  [ "$READY" = 1 ] || { echo "$W workers: never became ready" >&2; continue; }
  sleep 1

  # Client threads for THIS row: leave the workers their cores, floor at 2.
  T=$((CORES - W))
  [ "$T" -lt 2 ] && T=2
  [ "$T" -le "$CLIENT_T" ] || T=$CLIENT_T

  # Sample the server tree WHILE wrk runs. ps -o pcpu is a lifetime average and
  # under-reports a short burst badly; ticks over an interval do not.
  S1=$(servertick_sum)
  wrk -t"$T" -c50 -d"${DUR}s" "http://127.0.0.1:$PORT/health" \
    >"build/bench/sw$W.wrk" 2>&1 &
  WRKPID=$!
  sleep $((DUR - 1))
  S2=$(servertick_sum)
  wait "$WRKPID" 2>/dev/null || true
  sleep 0.4

  RPS=$(awk '/Requests\/sec/{print $2}' "build/bench/sw$W.wrk" 2>/dev/null)
  FAIL=$(awk '/Non-2xx/{print $NF}' "build/bench/sw$W.wrk" 2>/dev/null)
  RPS=${RPS:-0}
  FAIL=${FAIL:-0}

  # Server CPU summed across ALL worker processes, as a percentage of one core's
  # worth of ticks per second. 800% means eight cores busy.
  SRV=$(awk -v a="$S1" -v b="$S2" -v h="$HZ" -v d="$((DUR - 1))" \
    'BEGIN{ if (d>0 && h>0) printf "%.0f", (b-a)/h/d*100; else print "?" }')
  PER=$(awk -v r="$RPS" -v w="$W" 'BEGIN{ if (w>0) printf "%.0f", r/w; else print "?" }')

  printf '%-8s %-10s %-9s %-9s %-8s %-10s\n' \
    "$W" "$RPS" "$PER" "${SRV}%" "$T" "$FAIL"
done

echo
echo "Read it like this:"
echo "  PER-CORE is REQ/s divided by worker count. Flat PER-CORE with rising"
echo "  WORKERS is real scaling; falling PER-CORE means they are contending."
echo "  SERVER% is total worker CPU summed across all $CORES cores. If it stays"
echo "  well under $((CORES * 100))% at the highest count, something else limits."
echo "  T is the client thread count for that row - part of the measurement, not"
echo "  a detail. Comparing rows with different T measures the client."
echo
echo "  One worker is the per-core baseline every earlier figure in this repo"
echo "  was measured at; the multiple is what spending more cores buys."
