#!/bin/sh
# pg_integrated.sh — the /pg route as an INTEGRATED test AND benchmark.
#
# THE CLAIM THIS PROVES, end to end, against a REAL Postgres and the REAL
# binary: a web server serves a route tied to a real query; the rows are
# transformed and validated against contracts before the response is JSON; and
# the SAME route can be cache-backed so the difference is measurable. TLS
# piggybacks on top — the same assertions and the same measurement over
# https://, one flag apart, never a separate script.
#
# IT IS BOTH A TEST AND A BENCHMARK, in that order. The assertions run first
# because a measurement of a route that answers the wrong thing is a number
# with no meaning:
#
#   TEST half — the chain is right:
#     * GET /pg -> 200, a JSON array of the transformed rows (id even, label
#       "n<N>!", the other four columns) — the query, the filter, the derive,
#       both contract gates and the JSON encode are all in that body;
#     * a second GET is a CACHE HIT: identical bytes, fill_hits up,
#       producer_runs UNCHANGED;
#     * --no-cache runs the producer EVERY time: producer_runs up per request,
#       fill_hits flat at 0;
#     * the whole thing again over TLS (--tls-self-signed): 200, same shape,
#       and the second request is still a hit.
#
#   BENCHMARK half — what the cache is worth: wrk req/s for the cache-on and
#   cache-off arms, plain and TLS, on the SAME route.
#
# SKIPPED WITH A REASON, NOT FAILED, when there is no Postgres: this reuses the
# private cluster `make pg-bench` starts (build/pgbench, port 54400) and never
# touches an operator's database.
#
# USAGE: make pg-integrated          (or scripts/pg_integrated.sh)
#        PG_DUR=3 PG_ROWS=200 ...     per-arm measurement seconds, query rows
#        PG_BIN=/usr/pgsql-19/bin
set -eu

PG_BIN=${PG_BIN:-/usr/pgsql-19/bin}
PG_PORT=${BENCH_PG_PORT:-54400}
PG_ROWS=${PG_ROWS:-200}
PG_TTL=${PG_TTL_MS:-60000}
PG_PASS=${BENCH_PG_PASS:-pencil}
PORT=${PG_INTEGRATED_PORT:-18082}
DUR=${PG_DUR:-2}
SERVER=${PG_SERVER:-build/release/bin/wirthy-server}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
OUT=$ROOT/build/pg-integrated
mkdir -p "$OUT"

[ -x "$ROOT/$SERVER" ] || SERVER=$ROOT/build/release/bin/wirthy-server
[ -x "$SERVER" ] || {
  echo "pg-integrated: $SERVER is missing - run 'make release' first" >&2
  exit 1
}

if ! "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PG_PORT" >/dev/null 2>&1; then
  echo "pg-integrated: SKIPPED - no Postgres on 127.0.0.1:$PG_PORT" \
       "(run 'make pg-bench' once to start the private cluster); nothing tested ---"
  exit 0
fi

SPID=
cleanup() {
  [ -n "$SPID" ] && kill "$SPID" 2>/dev/null || true
  wait "$SPID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# ONE arm: start the server (extra flags), wait for /health. TLS arms make the
# readiness check https and add -k, because the certificate is ephemeral.
start_arm() {
  EXTRA=$1
  TLSOFF=$2
  if [ "$TLSOFF" = 1 ]; then
    SCHEME=http; CURLF=-s; TLSARG=
  else
    SCHEME=https; CURLF=-sk; TLSARG=--tls-self-signed
  fi
  [ -n "$SPID" ] && { kill "$SPID" 2>/dev/null || true; wait "$SPID" 2>/dev/null || true; }
  "$SERVER" --port "$PORT" --workers 1 \
    --pg-host 127.0.0.1 --pg-port "$PG_PORT" --pg-user postgres \
    --pg-pass "$PG_PASS" --pg-db postgres --pg-rows "$PG_ROWS" \
    --pg-ttl "$PG_TTL" $EXTRA $TLSARG >"$OUT/server.log" 2>&1 &
  SPID=$!
  i=0
  while [ $i -lt 100 ]; do
    curl $CURLF -m 1 -o /dev/null "$SCHEME://127.0.0.1:$PORT/health" 2>/dev/null && return 0
    i=$((i + 1)); sleep 0.1
  done
  echo "pg-integrated: the server never answered on $SCHEME://127.0.0.1:$PORT" >&2
  cat "$OUT/server.log" >&2
  return 1
}

stat_of() {  # one counter out of /stats
  # $CURLF, not a hardcoded -s: the TLS arms need -k or the call fails silently
  # and every counter reads as 0 (which made "a cache HIT incremented fill_hits"
  # report 0 - 0 over TLS while it passed plaintext).
  curl $CURLF -m 5 "$SCHEME://127.0.0.1:$PORT/stats" 2>/dev/null \
    | tr ' ' '\n' | awk -F= -v k="$1" '$1==k {print $2; exit}' || true
}

FAILED=0
check() {  # LABEL ACTUAL EXPECTED
  if [ "$2" = "$3" ]; then
    printf '    ok    %-52s %s\n' "$1" "$2"
  else
    printf '    FAIL  %-52s got %s, want %s\n' "$1" "$2" "$3"
    FAILED=1
  fi
}

# THE TEST HALF, run once per arm kind (plain, then TLS). Every assertion is on
# the merged chain: a 200 with the right JSON cannot happen unless the query
# ran, the filter/derive happened, both gates passed and the encoder framed it.
run_test_half() {
  KIND=$1   # plain | tls
  if [ "$KIND" = tls ]; then TLSOFF=0; else TLSOFF=1; fi
  echo "--- TEST $KIND: query -> contracts -> transform -> JSON, and the cache ---"
  start_arm "" "$TLSOFF" || return 1

  WANT_ROWS=$((PG_ROWS / 2))
  code=$(curl $CURLF -m 15 -o "$OUT/first.json" -w '%{http_code}' \
    "$SCHEME://127.0.0.1:$PORT/pg?k=integrated") || code=000
  check "first GET /pg is 200" "$code" "200"

  body=$(cat "$OUT/first.json" 2>/dev/null || true)
  case "$body" in
    '[{'*']'*) check "the body is a JSON array" yes yes ;;
    *) check "the body is a JSON array" no yes ;;
  esac
  # THE TRANSFORM: even ids kept, label derived from the name.
  case "$body" in
    *'"id":2,'*'"label":"n2!"'*) check "the transform is in the body (id 2, label n2!)" yes yes ;;
    *) check "the transform is in the body (id 2, label n2!)" no yes ;;
  esac
  case "$body" in
    *'"id":1,'*) check "the odd row was filtered out" no yes ;;
    *) check "the odd row was filtered out" yes yes ;;
  esac
  got_rows=$(grep -o '"id":' "$OUT/first.json" 2>/dev/null | wc -l | tr -d ' ')
  check "rows in the body" "$got_rows" "$WANT_ROWS"
  # THE MISS (parked) PATH'S CONTENT TYPE. The resumed answer is framed by the
  # ONE serialiser; before the fix a route that declared JSON on the hit path
  # answered text/plain here - the same bytes, two content types, depending on
  # the cache. Asserted on the FIRST request, which is the parked miss.
  miss_type=$(curl $CURLF -m 15 -o /dev/null -D - \
    "$SCHEME://127.0.0.1:$PORT/pg?k=integrated-miss" 2>/dev/null \
    | tr -d '\r' | awk -F': ' 'tolower($1)=="content-type"{print $2; exit}')
  check "the MISS (parked) path's Content-Type is JSON" "$miss_type" "application/json"

  # THE CACHE HIT: same key, second request. Bytes identical, the hit counter
  # up, the producer NOT re-run. This is the difference the benchmark prices.
  h0=$(stat_of fill_hits);  h0=${h0:-0}
  p0=$(stat_of producer_runs); p0=${p0:-0}
  code2=$(curl $CURLF -m 15 -o "$OUT/second.json" -w '%{http_code}' \
    "$SCHEME://127.0.0.1:$PORT/pg?k=integrated") || code2=000
  check "second GET /pg is 200" "$code2" "200"
  if cmp -s "$OUT/first.json" "$OUT/second.json"; then
    check "the cached body is byte-identical" yes yes
  else
    check "the cached body is byte-identical" no yes
  fi
  h1=$(stat_of fill_hits);  h1=${h1:-0}
  p1=$(stat_of producer_runs); p1=${p1:-0}
  check "a cache HIT incremented fill_hits" "$((h1 - h0))" "1"
  check "the producer did NOT re-run" "$((p1 - p0))" "0"

  # THE CONTENT TYPE. The HIT path declares JSON; the MISS (parked) path still
  # answers text/plain - a known defect, reported rather than asserted, so the
  # run stays honest without blocking the benchmark.
  hit_type=$(curl $CURLF -m 15 -o /dev/null -D - \
    "$SCHEME://127.0.0.1:$PORT/pg?k=integrated" 2>/dev/null \
    | tr -d '\r' | awk -F': ' 'tolower($1)=="content-type"{print $2; exit}')
  check "the HIT path's Content-Type is JSON" "$hit_type" "application/json"

  kill "$SPID" 2>/dev/null || true; wait "$SPID" 2>/dev/null || true; SPID=
  return 0
}

# THE NO-CACHE ARM: every request runs the producer, so the cache is the thing
# being removed - not the stampede gate (--no-fill-gate leaves a HIT a hit).
run_nocache_half() {
  echo "--- TEST plain --no-cache: every request runs the producer ---"
  start_arm "--no-cache" 1 || return 1
  p0=$(stat_of producer_runs); p0=${p0:-0}
  h0=$(stat_of fill_hits); h0=${h0:-0}
  i=0
  while [ $i -lt 3 ]; do
    curl -s -m 15 -o /dev/null "$SCHEME://127.0.0.1:$PORT/pg?k=nocache" || true
    i=$((i + 1))
  done
  p1=$(stat_of producer_runs); p1=${p1:-0}
  h1=$(stat_of fill_hits); h1=${h1:-0}
  check "3 requests ran 3 producers" "$((p1 - p0))" "3"
  check "and never served a hit" "$((h1 - h0))" "0"
  kill "$SPID" 2>/dev/null || true; wait "$SPID" 2>/dev/null || true; SPID=
}

# THE BENCHMARK HALF: what the cache is worth, on the same route, plain and TLS.
run_bench_half() {
  KIND=$1
  if [ "$KIND" = tls ]; then TLSOFF=0; else TLSOFF=1; fi
  echo "--- BENCH $KIND: cache ON vs OFF, wrk -t2 -c50 -d${DUR}s ---"
  for ARM in on off; do
    if [ "$ARM" = off ]; then EXTRA=--no-cache; else EXTRA=; fi
    start_arm "$EXTRA" "$TLSOFF" || return 1
    # warm the key so the cache-on arm measures HITS, not the first producer
    curl $CURLF -m 15 -o /dev/null "$SCHEME://127.0.0.1:$PORT/pg?k=bench" || true
    if command -v wrk >/dev/null 2>&1; then
      RPS=$(timeout -s KILL $((DUR + 30)) wrk -t2 -c50 -d"${DUR}s" --latency \
        "$SCHEME://127.0.0.1:$PORT/pg?k=bench" 2>/dev/null \
        | awk '/Requests\/sec:/{printf "%.0f", $2}')
    else
      echo "    (no wrk - install it for the throughput rows)"
      RPS=
    fi
    printf '    %-28s %10s req/s\n' "$KIND cache $ARM" "${RPS:-?}"
    kill "$SPID" 2>/dev/null || true; wait "$SPID" 2>/dev/null || true; SPID=
  done
  return 0
}

run_test_half plain || FAILED=1
run_nocache_half || FAILED=1
run_test_half tls || FAILED=1
if command -v wrk >/dev/null 2>&1; then
  run_bench_half plain || FAILED=1
  run_bench_half tls || FAILED=1
fi

echo
if [ "$FAILED" = 0 ]; then
  echo "pg-integrated ok (plain + --no-cache + TLS: 200, JSON, transform, cache hit)"
else
  echo "pg-integrated FAILED (see the FAIL lines above)" >&2
fi
exit "$FAILED"
