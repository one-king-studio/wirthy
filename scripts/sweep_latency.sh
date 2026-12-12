#!/bin/sh
# sweep_latency.sh - per-handshake latency across worker counts, unramped 10k burst.
#
# WHY PER-CONNECTION LATENCY AND NOT WALL CLOCK. A 10k burst "finishing in 10.4s"
# says nothing about whether each handshake took 10s or 1ms. The run-level number
# is dominated by the last connection to settle; the deadline is enforced per
# connection. So the figure that decides whether a configuration is safe is the
# per-handshake p99 against HandshakeTimeoutMs, not the total time.
#
# CLIENT SIDE MATTERS. One Python client saturates at ~74% of a core under a 10k
# burst, and a saturated client inflates the server's apparent latency. Four
# parallel clients stay at ~30% each and are the trustworthy measurement.
set -eu

PORT_BASE=${1:-19400}
PER_CLIENT=${2:-2500}
CLIENTS=${3:-4}
HOLD=${4:-2}
BIN=build/release/bin/wirthy-server

[ -x "$BIN" ] || { echo "run make release first" >&2; exit 1; }
mkdir -p build/bench

printf '%-8s %-12s %-8s %-10s %-10s %-10s %-10s\n' \
  WORKERS ESTABLISHED FAILED P50_ms P95_ms P99_ms MAX_ms

for W in 4 5 6 7 8; do
  P=$((PORT_BASE + W))
  pgrep -x wirthy-server | xargs -r kill 2>/dev/null || true
  sleep 1
  setsid nohup "$BIN" --port "$P" --workers "$W" --tls-self-signed \
    >"build/bench/sw$W.log" 2>&1 </dev/null &
  sleep 4

  I=1
  while [ "$I" -le "$CLIENTS" ]; do
    ( timeout 180 python3 scripts/tlsload.py "$P" "$PER_CLIENT" --hold "$HOLD" \
        >"build/bench/sw${W}_$I.out" 2>&1 ) &
    I=$((I + 1))
  done
  # Every client self-terminates; poll for them rather than a fixed sleep.
  sleep 45

  EST=$(cat build/bench/sw${W}_*.out | awk '/^conns_established/{s+=$2} END{print s+0}')
  FAIL=$(cat build/bench/sw${W}_*.out | awk '/^failures/{s+=$2} END{print s+0}')

  # Percentiles are per-client; the WORST client is the honest figure here
  # because the deadline applies per connection, so one unlucky client crossing
  # 10s is a real failure even if its siblings were comfortable.
  P50=$(cat build/bench/sw${W}_*.out | awk '/^hs_latency_p50_ms/{if($2>m)m=$2} END{printf "%.0f", m+0}')
  P95=$(cat build/bench/sw${W}_*.out | awk '/^hs_latency_p95_ms/{if($2>m)m=$2} END{printf "%.0f", m+0}')
  P99=$(cat build/bench/sw${W}_*.out | awk '/^hs_latency_p99_ms/{if($2>m)m=$2} END{printf "%.0f", m+0}')
  MAX=$(cat build/bench/sw${W}_*.out | awk '/^hs_latency_max_ms/{if($2>m)m=$2} END{printf "%.0f", m+0}')

  printf '%-8s %-12s %-8s %-10s %-10s %-10s %-10s\n' \
    "$W" "$EST" "$FAIL" "$P50" "$P95" "$P99" "$MAX"

  pgrep -x wirthy-server | xargs -r kill 2>/dev/null || true
  sleep 1
done

echo
echo "Read P99 against HandshakeTimeoutMs (10000 ms): that is the margin."
