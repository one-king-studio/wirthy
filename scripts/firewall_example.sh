#!/bin/sh
# firewall_example.sh — THE EXAMPLE, run against the real server.
#
# Phase 5's last bullet: "a route guarded by a drop rule, a gate rule and a
# rate-limit rule, with a rule added at runtime". It is a script rather than a
# Pascal program on purpose — everything it demonstrates is a property of the
# ASSEMBLED server plus the store, and the only thing that can prove a gate is
# on the request path is a real request. (The unit-level behaviour is covered
# by 33 tests in TFirewallEngineTest and the wiring by boot_smoke.sh.)
#
# Usage: scripts/firewall_example.sh [port]
#
# It leaves the binary and the store it used printed at the end, so an operator
# can point a browser or wrk at it and carry on.
set -eu

PORT=${1:-18090}
BIN=${SMOKE_BIN:-build/release/bin}
SERVER=$BIN/wirthy-server
[ -x "$SERVER" ] || { echo "firewall-example: run 'make release' first" >&2; exit 1; }

ROOT=build/fw-example
LOG=$ROOT/server.log
BASE="http://127.0.0.1:$PORT"

# rule <id> <priority> <action> <extra lines...>
rule() {
  ID=$1; PRI=$2; ACT=$3
  shift 3
  {
    printf 'id=%s\npriority=%s\nmode=enforce\nexpires=0\naction=%s\n' "$ID" "$PRI" "$ACT"
    printf 'status=0\nbody=\nlocation=\ndelay-ms=0\nlimit=0\nwindow-ms=0\nretry-after=0\n'
    printf 'header-name=\nheader-value=\n'
    # The rest of the rule (status/body/limit/window/conditions) from the caller.
    for L in "$@"; do printf '%s\n' "$L"; done
  } > "$ROOT/firewall/rules/$ID.rule"
}

# version <n>: bump the store's version key, which is what makes a running
# worker look (decision 11). An out-of-process writer does exactly this.
version() {
  printf '%s' "$1" > "$ROOT/firewall/version"
}

wait_ready() {
  i=0
  while [ $i -lt 100 ]; do
    grep -q "listening on port" "$LOG" 2>/dev/null && return 0
    i=$((i + 1))
    sleep 0.05 2>/dev/null || sleep 1
  done
  echo "firewall-example: the server never listened" >&2
  cat "$LOG" >&2
  return 1
}

# The status of one GET, as three digits. NOT `curl ... || echo 000`: on a
# transport failure (a dropped connection — which is what a drop rule DOES)
# curl still writes %{http_code} as 000 AND then exits non-zero, so the `echo`
# appended a second 000 and the comparison saw "000000".
code() {
  C=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$BASE$1" 2>/dev/null) || true
  echo "${C:-000}"
}

# ---- the store: one gate rule to start with --------------------------------
# The store is the authority (decision 14): rules are files, so a deployment
# edits them with an editor or writes them from an agent — no API needed.
rm -rf "$ROOT"
mkdir -p "$ROOT/firewall/rules"

# A GATE on /ctx: it answers 403 and the handler never runs.
rule gate-ctx 1 gate 'status=403' 'body='\''ctx is gated'\''' \
  'group=all' 'cond=path-prefix|is|/ctx'

# A RATE LIMIT on /probe: three requests per minute, then 429 + Retry-After.
rule rl-probe 2 rate-limit 'body='\''slow down'\''' \
  'limit=3' 'window-ms=60000' \
  'group=all' 'cond=path-prefix|is|/probe'

version 1

"$SERVER" --port "$PORT" --once-ms 60000 --firewall "$ROOT" > "$LOG" 2>&1 &
PID=$!
trap 'kill "$PID" 2>/dev/null || true' EXIT INT TERM
wait_ready

echo "firewall example on $BASE  (rules: $ROOT/firewall/rules)"
echo

# ---- 1. THE GATE: a status, and the handler does not run ------------------
GATE=$(code /ctx)
printf '  gate        /ctx  -> %s (expected 403)\n' "$GATE"
[ "$GATE" = "403" ] || { echo "FAIL: the gate did not fire" >&2; cat "$LOG" >&2; exit 1; }

# THE PATH NO RULE MATCHES STILL ANSWERS: a firewall that gates everything is
# a broken firewall, not a working one.
OPEN=$(code /health)
printf '  open        /health -> %s (expected 200)\n' "$OPEN"
[ "$OPEN" = "200" ] || { echo "FAIL: an unmatched path was blocked" >&2; exit 1; }
echo

# ---- 2. THE RATE LIMIT: 3 per minute, then 429 + Retry-After --------------
echo "  rate limit  /probe, 3 per minute:"
I=1
while [ "$I" -le 4 ]; do
  C=$(code /probe)
  printf '    hit %d -> %s\n' "$I" "$C"
  if [ "$I" -le 3 ] && [ "$C" != "200" ]; then
    echo "FAIL: hit $I should have been allowed" >&2; exit 1
  fi
  if [ "$I" -eq 4 ] && [ "$C" != "429" ]; then
    echo "FAIL: hit 4 should have been 429" >&2; exit 1
  fi
  I=$((I + 1))
done
RA=$(curl -s -m 5 -D - -o /dev/null "$BASE/probe" 2>/dev/null | tr -d '\r' \
  | awk -F': ' 'tolower($1)=="retry-after"{print $2}')
printf '    Retry-After: %s\n' "${RA:-missing}"
[ -n "$RA" ] || { echo "FAIL: no Retry-After on the 429" >&2; exit 1; }
echo

# ---- 3. THE DROP: Result := False, nothing written -------------------------
# Added AT RUNTIME — the rule did not exist when the server booted. Writing the
# file and bumping the version key is the whole protocol for an out-of-process
# writer; the running worker picks it up within PollMs (one second).
rule drop-stats 3 drop 'group=all' 'cond=path-prefix|is|/stats'
version 2
echo "  added at runtime: drop-stats (/stats) — waiting out PollMs..."
sleep 2

# A DROP WRITES NOTHING: curl reports a transport failure (52, empty reply),
# which is the point — indistinguishable from a network fault.
DROP_RC=0
curl -s -m 5 -o /dev/null "$BASE/stats" >/dev/null 2>&1 || DROP_RC=$?
DROP_CODE=$(code /stats)
printf '  drop        /stats -> curl rc=%s, http=%s (expected a transport failure, no bytes)\n' \
  "$DROP_RC" "$DROP_CODE"
[ "$DROP_RC" != "0" ] || { echo "FAIL: the drop answered instead of closing" >&2; exit 1; }
[ "$DROP_CODE" = "000" ] || { echo "FAIL: the drop wrote bytes ($DROP_CODE)" >&2; exit 1; }

# AND THE PATHS ALREADY OPEN STAY OPEN: the runtime add did not disturb them.
STILL=$(code /health)
printf '  still open  /health -> %s (expected 200)\n' "$STILL"
[ "$STILL" = "200" ] || { echo "FAIL: adding a rule broke an unrelated path" >&2; exit 1; }

echo
echo "firewall-example ok — gate 403, rate limit 429 + Retry-After, drop with"
echo "no bytes, and a rule added at runtime obeyed within one poll interval."
echo
echo "The store it used is $ROOT/firewall/rules — edit a file and bump"
echo "$ROOT/firewall/version to see a running server obey."
