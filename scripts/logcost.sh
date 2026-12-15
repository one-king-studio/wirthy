#!/bin/sh
# logcost.sh — what does a per-request log line cost in throughput?
#
# `make log-bench` measures the logging UNITS: a rejected call is 1.5 ns and
# allocation-free, an accepted one is ~240 ns to enqueue, the drain is ~2.4 us
# per record off the reactor's stack. Those are the component costs.
#
# This measures the END-TO-END question: same server, same route, same client -
# one run at --log-level warn (the per-request line is rejected by the level
# gate) and one at --log-level info (it is emitted). The delta is what the
# fire-and-forget design is worth to the request path.
#
# Usage: scripts/logcost.sh [port] [duration_seconds]
set -eu

PORT=${1:-18430}
DUR=${2:-4}
BIN=${BENCH_BIN:-build/release/bin}
SERVER=$BIN/wirthy-server

if [ ! -x "$SERVER" ]; then
  echo "logcost: $SERVER is missing - run 'make release' first" >&2
  exit 1
fi

cleanup() {
  for P in $(pgrep -x wirthy-server 2>/dev/null); do kill "$P" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

start() {
  # $1 is the log level.
  cleanup
  sleep 0.5
  setsid nohup "$SERVER" --port "$PORT" --log-level "$1" \
    >/dev/null 2>/dev/null </dev/null &
  # POLL FOR READINESS, not a guessed sleep: a fixed sleep once measured a
  # server still starting and reported a 75x error.
  i=0
  while [ $i -lt 100 ]; do
    if curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then
      return 0
    fi
    i=$((i + 1))
    sleep 0.05 2>/dev/null || sleep 1
  done
  echo "logcost: server did not answer on $PORT" >&2
  exit 1
}

measure() {
  # $1 is the label. Three runs, interleaved, best reported - a single run on a
  # shared machine is dominated by whatever else was running.
  BEST=0
  for R in 1 2 3; do
    RPS=$(wrk -t2 -c50 -d"${DUR}s" "http://127.0.0.1:$PORT/health" 2>/dev/null \
      | awk '/Requests\/sec:/{printf "%.0f", $2}')
    RPS=${RPS:-0}
    [ "$RPS" -gt "$BEST" ] && BEST=$RPS
  done
  printf '%-28s %10s req/s\n' "$1" "$BEST"
  LAST=$BEST
}

echo "logging cost to the request path ($DUR s per run, 3 runs, best of)"
echo

start warn
measure "warn  (line rejected)"
QUIET=$LAST

start info
measure "info  (line emitted)"
LOUD=$LAST

start warn
measure "warn  (repeated)"
QUIET2=$LAST

cleanup

echo
if [ "$QUIET" -le 0 ] || [ "$LOUD" -le 0 ]; then
  echo "logcost: a measurement came back zero; the run is not usable" >&2
  exit 1
fi
# The REPEAT warn run bounds the noise: if the two warn runs differ by more than
# the info delta, the delta is not evidence.
awk -v q="$QUIET" -v l="$LOUD" -v q2="$QUIET2" 'BEGIN {
  printf "warn->info delta  %+.1f%%\n", (l - q) * 100.0 / q
  printf "warn repeat delta %+.1f%%  (the noise floor)\n", (q2 - q) * 100.0 / q
  if (((q2 - q) < 0 ? (q - q2) : (q2 - q)) > (q > l ? q - l : l - q))
    printf "the info delta is INSIDE the run-to-run noise - not evidence\n"
}'
