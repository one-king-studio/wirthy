#!/bin/sh
# sweep_workers.sh - does the queue drain proportionally to the number of signers?
#
# THE QUESTION. If handshake latency is a queue fed by signing capacity, then
# doubling the signers (workers) should halve both the wall time to drain 10k
# connections AND the average wait. If it does not, the queue is not where we
# think it is.
#
# WALL TIME is reported explicitly here, not just percentiles: wall time is the
# cleanest signal of aggregate service rate (conns / wall = rate).
set -eu

PORT_BASE=${1:-19700}
CONNS=${2:-10000}
BIN=build/release/bin/wirthy-server

[ -x "$BIN" ] || { echo "run make release first" >&2; exit 1; }
mkdir -p build/bench

printf '%-8s %-10s %-12s %-8s %-10s %-10s %-10s\n' \
  WORKERS WALL_s ESTABLISHED FAILED P50_ms P99_ms CLIENT_CPU%

for W in 4 6 8 12; do
  P=$((PORT_BASE + W))
  pgrep -x wirthy-server | xargs -r kill 2>/dev/null || true
  sleep 1
  setsid nohup "$BIN" --port "$P" --workers "$W" --tls-self-signed \
    >"build/bench/ww$W.log" 2>&1 </dev/null &
  sleep 4

  T0=$(date +%s.%N)
  # Four clients so the client side is not the limiter; each reports its own CPU.
  I=1
  while [ "$I" -le 4 ]; do
    ( timeout 180 python3 scripts/tlsload.py "$P" $((CONNS / 4)) --hold 1 \
        >"build/bench/ww${W}_$I.out" 2>&1 ) &
    I=$((I + 1))
  done
  # Wait for the clients to finish rather than sleeping blind.
  while pgrep -f "tlsload.py $P " >/dev/null 2>&1; do sleep 0.2; done
  T1=$(date +%s.%N)

  EST=$(cat build/bench/ww${W}_*.out | awk '/^conns_established/{s+=$2} END{print s+0}')
  FAIL=$(cat build/bench/ww${W}_*.out | awk '/^failures/{s+=$2} END{print s+0}')
  P50=$(cat build/bench/ww${W}_*.out | awk '/^hs_latency_p50_ms/{if($2>m)m=$2} END{printf "%.0f", m+0}')
  P99=$(cat build/bench/ww${W}_*.out | awk '/^hs_latency_p99_ms/{if($2>m)m=$2} END{printf "%.0f", m+0}')
  CCU=$(cat build/bench/ww${W}_*.out | awk '/^client_cpu_pct/{s+=$2} END{printf "%.0f", s+0}')
  WALL=$(python3 -c "print(f'{$T1-$T0:.1f}')")

  printf '%-8s %-10s %-12s %-8s %-10s %-10s %-10s\n' \
    "$W" "$WALL" "$EST" "$FAIL" "$P50" "$P99" "$CCU"

  pgrep -x wirthy-server | xargs -r kill 2>/dev/null || true
  sleep 1
done

echo
echo "If wall time halves as workers double, the queue IS signing capacity."
echo "If it plateaus, the machine (cores) is the limit, not the arrangement."
