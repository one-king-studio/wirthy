#!/bin/sh
# scale_workers.sh - does aggregate handshake rate scale with the number of signers?
#
# THE QUESTION THE OPERATOR ASKED, made measurable: if handshake admission is a
# queue fed by signing capacity, then N workers should admit ~N x (1/CPU_per_handshake)
# connections per second, and the wall time to drain a fixed backlog should fall
# as workers rise.
#
# CLIENT CONCURRENCY MUST NOT BE THE LIMIT. Little's Law: to sustain R conns/s at
# latency L, you need R x L connections in flight. At L ~ 13 ms and a target of
# 3000/s that is ~40 in flight, so this uses THREADS = 8 x WORKERS and checks the
# arithmetic explicitly. A client-limited run reports a rate that DROPS as workers
# rise, which is the signature of a broken measurement, not a slow server.
set -eu

CONNS=${1:-10000}
BASE=${2:-20000}
BIN=build/release/bin/wirthy-server
LOAD=build/bench/tlsload_pas

[ -x "$BIN" ] || { echo "run make release first" >&2; exit 1; }
[ -x "$LOAD" ] || { echo "build $LOAD first (see scripts/tlsload_pas.pas)" >&2; exit 1; }
mkdir -p build/bench

printf '%-8s %-9s %-11s %-9s %-9s %-9s %-9s %-9s\n' \
  WORKERS THREADS WALL_s RATE_per_s OK FAILED P50_ms P99_ms

for W in 4 8 12; do
  TH=$((W * 8))
  P=$((BASE + W))
  pgrep -x wirthy-server | xargs -r kill 2>/dev/null || true
  sleep 1
  setsid nohup "$BIN" --port "$P" --workers "$W" --tls-self-signed \
    >"build/bench/sc$W.log" 2>&1 </dev/null &
  sleep 4

  T0=$(date +%s.%N)
  OUT=$(timeout 400 "$LOAD" "$P" "$CONNS" "$TH" 2>&1)
  T1=$(date +%s.%N)

  WALL=$(awk -v a="$T0" -v b="$T1" 'BEGIN{printf "%.1f", b-a}')
  RATE=$(awk -v a="$T0" -v b="$T1" -v n="$CONNS" 'BEGIN{printf "%.0f", n/(b-a)}')
  # EXACT key match: /handshakes / also matches handshakes_per_s, which silently
  # corrupted an earlier table.
  OK=$(echo "$OUT"    | awk '$1=="handshakes"{print $2}')
  # "handshakes  9966 ok, 34 failed" -> the count is field 4, not 5.
  FAIL=$(echo "$OUT"  | awk '$1=="handshakes"{print $4}')
  P50=$(echo "$OUT"   | awk '$1=="latency_p50_ms"{print $2}')
  P99=$(echo "$OUT"   | awk '$1=="latency_p99_ms"{print $2}')

  printf '%-8s %-9s %-11s %-9s %-9s %-9s %-9s %-9s\n' \
    "$W" "$TH" "$WALL" "$RATE" "$OK" "$FAIL" "$P50" "$P99"

  pgrep -x wirthy-server | xargs -r kill 2>/dev/null || true
  sleep 1
done

echo
echo "If RATE rises with WORKERS, more signers drain the queue faster."
echo "If RATE is flat, the server is not the constraint and the client is."
