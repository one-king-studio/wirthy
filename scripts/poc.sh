#!/bin/sh
# poc.sh — measure the reactor: N concurrent connections on ONE thread.
#
# Usage: scripts/poc.sh [port] [requests]
#
# Uses `ab` when present (the authoritative client: it is independent of our own
# code, which matters — see docs/research/poc-10k-connections.md where our own
# load generator lied about the server). Falls back to the in-tree loadgen only
# to report that ab was missing.
#
# Prints: threads, established sockets, peak RSS, requests, failures.
set -eu

PORT=${1:-18080}
REQUESTS=${2:-100000}
# MEASURE WHAT SHIPS. The debug binary is -O- -Crtio: no optimisation plus
# range/overflow/stack checks, so every figure from it understates the server.
# bench.sh had the same bug; fixed there, fixed here.
BIN=${POC_BIN:-build/release/bin}
SERVER=$BIN/wirthy-server

[ -x "$SERVER" ] || { echo "no $SERVER — run 'make release' first" >&2; exit 1; }
command -v ab >/dev/null 2>&1 || {
  echo "ab (Apache Bench) not found; it is the reference client." >&2
  echo "Install apache2-utils / httpd-tools, or use: $BIN/loadgen $PORT <conns> <reqs>" >&2
  exit 1
}

cleanup() {
  [ -n "${SPID:-}" ] && kill "$SPID" 2>/dev/null || true
  [ -n "${SAMPLER:-}" ] && kill "$SAMPLER" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# Start the server detached so it survives this shell's process group.
setsid nohup "$SERVER" --port "$PORT" >/tmp/wirthy-poc.log 2>&1 </dev/null &
sleep 1.5
SPID=$(pgrep -x wirthy-server | tail -1)
[ -n "$SPID" ] || { echo "server did not start; see /tmp/wirthy-poc.log" >&2; exit 1; }

if ! curl -s -m 5 "http://127.0.0.1:$PORT/health" >/dev/null; then
  echo "server is not answering on $PORT" >&2
  exit 1
fi

echo "wirthy reactor — one thread, many connections"
echo "server pid $SPID, port $PORT"
echo
printf '%-8s %-8s %-12s %-10s %-10s %-8s %s\n' \
  CONNS THREADS ESTABLISHED PEAK_RSS_KB COMPLETED FAILED REQ_PER_SEC

for C in 1000 5000 10000; do
  N=$REQUESTS
  # A short run per level keeps the whole sweep inside a minute.
  [ "$C" -ge 10000 ] && N=$((REQUESTS))

  : >/tmp/wirthy-samples.txt
  # Sample threads / RSS / established sockets continuously for the whole run.
  (
    while :; do
      T=$(grep -oP 'Threads:\s*\K\d+' "/proc/$SPID/status" 2>/dev/null || echo 0)
      R=$(grep VmRSS "/proc/$SPID/status" 2>/dev/null | awk '{print $2}')
      E=$(ss -tn "( sport = :$PORT )" 2>/dev/null | tail -n +2 | wc -l)
      [ -n "$R" ] && echo "$T $R $E" >>/tmp/wirthy-samples.txt
      sleep 0.05
    done
  ) &
  SAMPLER=$!

  ab -k -q -n "$N" -c "$C" "http://127.0.0.1:$PORT/probe" >/tmp/wirthy-ab.log 2>&1 || true
  kill "$SAMPLER" 2>/dev/null || true
  SAMPLER=

  MAXRSS=$(awk '{if($2>m)m=$2} END{print m+0}' /tmp/wirthy-samples.txt)
  MAXE=$(awk '{if($3>m)m=$3} END{print m+0}' /tmp/wirthy-samples.txt)
  TH=$(awk '{if($1>m)m=$1} END{print m+0}' /tmp/wirthy-samples.txt)
  OK=$(awk '/Complete requests/{print $3}' /tmp/wirthy-ab.log)
  FAIL=$(awk '/Failed requests/{print $3}' /tmp/wirthy-ab.log)
  RPS=$(awk '/Requests per second/{printf "%.0f", $4}' /tmp/wirthy-ab.log)

  printf '%-8s %-8s %-12s %-10s %-10s %-8s %s\n' \
    "$C" "$TH" "$MAXE" "$MAXRSS" "${OK:-0}" "${FAIL:-?}" "${RPS:-?}"
done

echo
echo "Peak RSS is the number that matters: it is what pooling bought."
echo "See docs/research/poc-10k-connections.md for the before/after."
