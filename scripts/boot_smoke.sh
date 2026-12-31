#!/bin/sh
# boot_smoke.sh — does the ASSEMBLED server actually work?
#
# Why this exists. Every other test in this repo builds its own container, its
# own reactor and its own cluster, so it proves the UNITS work. Nothing proved
# the APPLICATION was wired up. Both wiring bugs found in the logging and event
# bus work lived exactly there and both passed a green `make check`:
#
#   - the logging service was never registered, so thirteen diagnostics became
#     silence while every test still passed;
#   - the worker's bus fd was never watched, so events were dropped while the
#     process looked healthy.
#
# So this boots the real release binary the way an operator does, sends a real
# request, and fails if that does not work. It is deliberately end-to-end: no
# test doubles, no injected container, no fakes.
#
# Usage: scripts/boot_smoke.sh [workers]
set -eu

WORKERS=${1:-1}
PORT=${SMOKE_PORT:-18081}
BIN=${SMOKE_BIN:-build/release/bin}
SERVER=$BIN/wirthy-server

if [ ! -x "$SERVER" ]; then
  echo "boot-smoke: $SERVER is missing - run 'make release' first" >&2
  exit 1
fi

LOG=$(mktemp)
OUT=$(mktemp)
# Set later by the TLS block; empty until then, and rm -f on an empty string
# would be an error, so the guard is `${TLSLOG:-}`.
TLSLOG=
TLSOUT=
cleanup() {
  [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null || true
  wait "$PID" 2>/dev/null || true
  rm -f "$LOG" "$OUT"
  [ -n "${TLSLOG:-}" ] && rm -f "$TLSLOG"
  [ -n "${TLSOUT:-}" ] && rm -f "$TLSOUT"
}
trap cleanup EXIT

# --once-ms bounds the run so the server stops on its own; the kill in cleanup is
# the backstop for a server that fails to start and never gets there. 2s is
# comfortably longer than the two requests below need, and comfortably SHORTER
# than the 6s wait bound further down - the first version used 8000 here and
# bounded at 6s, so the script gave up before the server had stopped.
"$SERVER" --port "$PORT" --workers "$WORKERS" --once-ms 2000 >"$OUT" 2>"$LOG" &
PID=$!

# Wait for the listening line rather than sleeping a fixed amount: a fixed sleep
# is either too short (a flaky failure on a slow machine) or wasted time.
i=0
while [ $i -lt 100 ]; do
  if grep -q "listening on port" "$OUT" 2>/dev/null; then
    break
  fi
  # A server that exited without listening has already failed.
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "boot-smoke: server exited without listening" >&2
    cat "$OUT" "$LOG" >&2
    exit 1
  fi
  i=$((i + 1))
  sleep 0.05 2>/dev/null || sleep 1
done

if ! grep -q "listening on port" "$OUT" 2>/dev/null; then
  echo "boot-smoke: server never reported listening" >&2
  cat "$OUT" "$LOG" >&2
  exit 1
fi

# THE REAL ASSERTION: a request is served. /health is the constant route, so a
# 200 proves the whole path - accept, parse, route, respond - is wired.
CODE=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/health" \
  --max-time 5 || echo 000)

if [ "$CODE" != "200" ]; then
  echo "boot-smoke: /health returned $CODE, expected 200" >&2
  cat "$OUT" "$LOG" >&2
  exit 1
fi

# A SECOND ONE. One request could pass through a path that happens to work;
# two in a row exercises connection reuse and the free list.
CODE2=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/health" \
  --max-time 5 || echo 000)
if [ "$CODE2" != "200" ]; then
  echo "boot-smoke: the second /health returned $CODE2" >&2
  exit 1
fi

# THE SERIALIZATION ROUTES, end to end, through the real binary. /health proves
# the reactor; these prove the value model and both format layers are WIRED -
# which is the failure mode this script exists for (the logging service was
# registered in tests and never in the app).
#
# /json is POST: it decodes the body into TSerializable and re-encodes a reply.
# Asserting on the BODY, not just the status, is what catches an encoder that
# silently writes a different shape.
JSON_OUT=$(curl -s -m 5 -X POST -H 'Content-Type: application/json' \
  -d '{"hello":"world","n":42}' "http://127.0.0.1:$PORT/json" || echo '')
case "$JSON_OUT" in
  *'"ok":true'*'"bytes":24'*) ;;
  *)
    echo "boot-smoke: /json returned '$JSON_OUT', expected the ok/bytes reply" >&2
    cat "$OUT" "$LOG" >&2
    exit 1
    ;;
esac

# A MALFORMED BODY IS A 400, not a 500 and not a crash.
JSON_BAD=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST -d '{bad' \
  "http://127.0.0.1:$PORT/json" || echo 000)
if [ "$JSON_BAD" != "400" ]; then
  echo "boot-smoke: malformed JSON returned $JSON_BAD, expected 400" >&2
  cat "$OUT" "$LOG" >&2
  exit 1
fi

# THE CACHE STORE IS SHARED BY EVERY ROUTE AND THE HIT PATH VALIDATES NOTHING.
# The contract gates run when the producer BUILDS the value (TPgJob.Produce),
# not when a reader serves it - so a cache HIT is answered straight from the
# store, and a key another route wrote would be served as this route's body.
# Warmed /cache?n=1024 and asked /pg?k=body:1024 returned 200 with 1024 'x'
# bytes labelled application/json. Each route now namespaces its own keys, so
# the same request must NOT be a hit (it goes to the miss path: 503 here,
# because this server has no --pg host).
curl -s -m 5 -o /dev/null "http://127.0.0.1:$PORT/cache?n=1024" || true
PG_SHARED=$(curl -s -m 5 -o /dev/null -w '%{http_code}' \
  "http://127.0.0.1:$PORT/pg?k=body:1024" || echo 000)
if [ "$PG_SHARED" = "200" ]; then
  echo "boot-smoke: /pg served a key /cache wrote (a shared-store leak — the" \
       "routes' keys are not namespaced)" >&2
  cat "$OUT" "$LOG" >&2
  exit 1
fi

# /config.toml is the SECOND format over the same value model (TTomlValue). It
# reads the settings this process actually resolved, so the port in the body is
# the port we launched on - a real assertion, not a fixed string.
TOML_OUT=$(curl -s -m 5 "http://127.0.0.1:$PORT/config.toml" || echo '')
case "$TOML_OUT" in
  *"port = $PORT"*) ;;
  *)
    echo "boot-smoke: /config.toml did not report port = $PORT" >&2
    printf '%s\n' "$TOML_OUT" >&2
    cat "$OUT" "$LOG" >&2
    exit 1
    ;;
esac

# The server must also still be alive after serving: a crash on the way out is
# the failure mode that looks like success if only the response is checked.
if ! kill -0 "$PID" 2>/dev/null; then
  echo "boot-smoke: server died after serving" >&2
  cat "$OUT" "$LOG" >&2
  exit 1
fi

# Let it stop on its own (--once-ms) and report. BOUNDED: this runs inside
# `make check`, and a wait that can hang is a gate that can hang - which is
# exactly what happened the first time this script ran with --workers 2.
i=0
while kill -0 "$PID" 2>/dev/null; do
  if [ $i -ge 120 ]; then
    echo "boot-smoke: server did not exit within 6s of --once-ms" >&2
    cat "$OUT" "$LOG" >&2
    exit 1
  fi
  i=$((i + 1))
  sleep 0.05 2>/dev/null || sleep 1
done
wait "$PID" || { echo "boot-smoke: server exited non-zero" >&2; cat "$LOG" >&2; exit 1; }
PID=

# STDERR MUST BE CLEAN OF CRASH SIGNATURES. A stack trace or an unhandled
# exception on the way out is exactly the regression this catches (the logging
# boot path used to raise an unhandled exception on a bad --log-level).
if grep -qiE "unhandled exception|stack trace|Runtime error" "$LOG" 2>/dev/null; then
  echo "boot-smoke: a crash signature appeared on stderr" >&2
  cat "$LOG" >&2
  exit 1
fi

# ---- TLS, end to end, with a self-signed certificate -----------------------
#
# THE POINT: after Phase 4 TLS is a DECORATOR around the protocol, so this
# proves the wrapped path serves a request - and that the flag the operator
# types works against the real binary. The certificate is generated at boot
# (ephemeral), so curl needs -k: this checks the WIRING, not the trust chain.
#
# A DIFFERENT PORT: the plaintext server above bound $PORT, and this second
# process must not collide with it even if the first has not fully exited.
TLSPORT=$((PORT + 1))
TLSLOG=$(mktemp)
TLSOUT=$(mktemp)
"$SERVER" --port "$TLSPORT" --workers "$WORKERS" --tls-self-signed \
  --once-ms 2000 >"$TLSOUT" 2>"$TLSLOG" &
PID=$!

i=0
while [ $i -lt 100 ]; do
  if grep -q "listening on port" "$TLSOUT" 2>/dev/null; then
    break
  fi
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "boot-smoke: TLS server exited without listening" >&2
    cat "$TLSOUT" "$TLSLOG" >&2
    exit 1
  fi
  i=$((i + 1))
  sleep 0.05 2>/dev/null || sleep 1
done

# -k: the certificate is self-signed and ephemeral, so it cannot be pinned.
TLSCode=$(curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1:$TLSPORT/health" \
  --max-time 5 || echo 000)
if [ "$TLSCode" != "200" ]; then
  echo "boot-smoke: https /health returned $TLSCode, expected 200" >&2
  cat "$TLSOUT" "$TLSLOG" >&2
  exit 1
fi

i=0
while kill -0 "$PID" 2>/dev/null; do
  if [ $i -ge 120 ]; then
    echo "boot-smoke: TLS server did not exit within 6s of --once-ms" >&2
    cat "$TLSOUT" "$TLSLOG" >&2
    exit 1
  fi
  i=$((i + 1))
  sleep 0.05 2>/dev/null || sleep 1
done
wait "$PID" || { echo "boot-smoke: TLS server exited non-zero" >&2; cat "$TLSLOG" >&2; exit 1; }
PID=
if grep -qiE "unhandled exception|stack trace|Runtime error" "$TLSLOG" 2>/dev/null; then
  echo "boot-smoke: a crash signature appeared on the TLS server's stderr" >&2
  cat "$TLSLOG" >&2
  exit 1
fi
rm -f "$TLSLOG" "$TLSOUT"

# THE SETTINGS ARE DECLARED IN THE STORE, not flag-only. A setting the flags know
# and the store does not is one that silently differs by how the server was
# started (the bug shape the store exists to remove): it cannot come from a
# config file or WIRTHY_* environment, and a bad value is quietly defaulted
# instead of refused. `--pg-rows` used to do exactly that (`StrToIntDef(...,
# 5000)` — garbage became 5000). Now the store refuses it at boot with a
# one-line exit 2 that NAMES THE KEY — which is the visible proof it is declared.
PGERR=$(mktemp)
set +e
"$SERVER" --port "$((PORT + 2))" --pg-rows notanumber --once-ms 200 \
  >/dev/null 2>"$PGERR"
PGRC=$?
set -e
if [ "$PGRC" != "2" ]; then
  echo "boot-smoke: --pg-rows notanumber exited $PGRC, expected 2 (a declared" \
       "setting refuses a bad value at boot)" >&2
  cat "$PGERR" >&2
  rm -f "$PGERR"
  exit 1
fi
if ! grep -q 'pg.rows' "$PGERR" 2>/dev/null; then
  echo "boot-smoke: the refusal did not name pg.rows: $(cat "$PGERR")" >&2
  rm -f "$PGERR"
  exit 1
fi
rm -f "$PGERR"

# ---- THE FIREWALL, end to end, through the REAL binary ---------------------
#
# WHY THIS BELONGS HERE: the gate is a middleware link, and a middleware link is
# exactly the wiring this script exists to check. TReactorSettings carried no
# Middleware field until `a88de4d`, so the firewall could be built, tested and
# armed in a test and STILL never see a real request. Only the assembled binary
# can prove it is on the path.
#
# THE RULE IS WRITTEN BY scripts/fw_rules.sh — the SAME fixture the benchmark
# uses, in the firewall's own text form. A wrong fixture fails the LOAD and the
# server logs why, so this cannot pass by quietly loading nothing.
FWPORT=$((PORT + 3))
FWROOT=$(mktemp -d)
FWLOG=$(mktemp)
FWOUT=$(mktemp)
# A gate on /probe, leaving /health open — so one arm proves a rule FIRES and
# the other proves an unmatched path still passes.
mkdir -p "$FWROOT/firewall/rules"
cat > "$FWROOT/firewall/rules/gate-probe.rule" <<'RULE'
id=gate-probe
priority=1
mode=enforce
expires=0
action=gate
status=403
body=gated by rule
location=
delay-ms=0
limit=0
window-ms=0
retry-after=0
header-name=
header-value=
group=all
cond=path-prefix|is|/probe
RULE

"$SERVER" --port "$FWPORT" --once-ms 3000 --firewall "$FWROOT" \
  >"$FWOUT" 2>"$FWLOG" &
FWPID=$!

i=0
while [ $i -lt 100 ]; do
  if grep -q "listening on port" "$FWOUT" 2>/dev/null; then
    break
  fi
  if ! kill -0 "$FWPID" 2>/dev/null; then
    echo "boot-smoke: the firewall server exited without listening" >&2
    cat "$FWOUT" "$FWLOG" >&2
    rm -rf "$FWROOT" "$FWLOG" "$FWOUT"
    exit 1
  fi
  i=$((i + 1))
  sleep 0.05 2>/dev/null || sleep 1
done

# THE RULE FIRES: the gated path answers 403 with the rule's body.
FW_CODE=$(curl -s -m 5 -o "$FWOUT.body" -w '%{http_code}' \
  "http://127.0.0.1:$FWPORT/probe" || echo 000)
if [ "$FW_CODE" != "403" ]; then
  echo "boot-smoke: /probe returned $FW_CODE under --firewall, expected 403" >&2
  cat "$FWOUT" "$FWLOG" >&2
  rm -rf "$FWROOT" "$FWLOG" "$FWOUT" "$FWOUT.body"
  exit 1
fi
if ! grep -q 'gated by rule' "$FWOUT.body" 2>/dev/null; then
  echo "boot-smoke: the gate answer did not carry the rule's body:" \
       "$(cat "$FWOUT.body" 2>/dev/null)" >&2
  rm -rf "$FWROOT" "$FWLOG" "$FWOUT" "$FWOUT.body"
  exit 1
fi
rm -f "$FWOUT.body"

# AND THE PATH THE RULE DOES NOT MATCH STILL PASSES: a firewall that gates
# everything is a broken firewall, not a working one.
FW_OPEN=$(curl -s -m 5 -o /dev/null -w '%{http_code}' \
  "http://127.0.0.1:$FWPORT/health" || echo 000)
if [ "$FW_OPEN" != "200" ]; then
  echo "boot-smoke: /health returned $FW_OPEN under --firewall, expected 200" >&2
  cat "$FWOUT" "$FWLOG" >&2
  rm -rf "$FWROOT" "$FWLOG" "$FWOUT"
  exit 1
fi

i=0
while kill -0 "$FWPID" 2>/dev/null; do
  if [ $i -ge 120 ]; then
    echo "boot-smoke: the firewall server did not exit within 6s" >&2
    cat "$FWOUT" "$FWLOG" >&2
    rm -rf "$FWROOT" "$FWLOG" "$FWOUT"
    exit 1
  fi
  i=$((i + 1))
  sleep 0.05 2>/dev/null || sleep 1
done
wait "$FWPID" || { echo "boot-smoke: the firewall server exited non-zero" >&2; cat "$FWLOG" >&2; exit 1; }
if grep -qiE "unhandled exception|stack trace|Runtime error" "$FWLOG" 2>/dev/null; then
  echo "boot-smoke: a crash signature appeared on the firewall server's stderr" >&2
  cat "$FWLOG" >&2
  rm -rf "$FWROOT" "$FWLOG" "$FWOUT"
  exit 1
fi
rm -rf "$FWROOT" "$FWLOG" "$FWOUT"

echo "boot-smoke ok (workers=$WORKERS, /health 200 twice, /json and /config.toml wired, https 200, pg settings declared in the store, firewall gates and passes, clean exit)"
