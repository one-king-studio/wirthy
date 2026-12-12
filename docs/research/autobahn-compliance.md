# Autobahn compliance results — RFC 6455

Suite: `crossbario/autobahn-testsuite` (wstest 25.10.1), run under podman with
`--network host` against `examples/ws_echo.pas`. Config committed at
`scripts/autobahn/` — see "Reproducing" below.

## Results for the cases a server can support

| Cases | What they cover | OK | FAILED |
| --- | --- | --- | --- |
| 1.x | Framing, text/binary, ping/pong | **16 / 16** | 0 |
| 2.x | Ping/pong with payloads, chops | **10 / 11** → **11 / 11** | 0 |
| 3.x | Reserved bits | **7 / 7** | 0 |
| 4.x | Reserved opcodes | **10 / 10** | 0 |
| 5.x–7.x | Fragmentation, UTF-8, close codes | **195 OK**, 3 informational, 4 non-strict | **0** |
| 9.x–10.x | Large payloads (up to 16 MiB), fragmentation | **55 / 55** | 0 |

**Zero FAILED across every case a server without compression can pass.** The 3
INFORMATIONAL and 4 NON-STRICT entries are Autobahn's categories for "the spec
does not define this" and "this behaviour is preferred but not required"; they are
not failures.

Cases 12.x and 13.x are `permessage-deflate` (RFC 7692), which this
implementation deliberately does not offer — 216 cases reported UNIMPLEMENTED on
the full run. That is correct for a server with no compression extension: the
suite checks whether the extension was negotiated and reports UNIMPLEMENTED when
it was not.

## Bugs the suite found that 68 unit tests did not

Each of these passed the entire hand-written suite and failed Autobahn.

| Bug | Symptom | Cause |
| --- | --- | --- |
| **Duplicate echo** | 115 failures, `1.1.1` onward | `TakeOutput` left the bytes in `FOut`, so the next `QueueFrame` **appended** a new frame to the un-taken one and the peer received the message twice |
| **Only the first pong** | `2.11`: 1 pong for 10 pings | the pending flag introduced to fix the above was never cleared, so later `TakeOutput` calls returned empty |
| **NUL truncation** | `6.7.1`: payload `0x00` echoed as empty | the echo used `AnsiString(PAnsiChar(AData))`, a C-string cast that stops at the first NUL — the exact trap this project had recorded twice already |
| **Fragment cap too low** | `9.3.x`, `9.4.x` timed out | `WsDefaultMaxParts = 1024`, but a 4 MiB message in 64-byte fragments is 65,536 fragments. The defence was rejecting legal traffic |

The first two are the interesting pair: **fixing one exposed the other**, and the
hand-written tests covered neither because they used short messages and a single
exchange.

## What this changes in the claim

Before this run the honest claim was "the RFC requirements I identified are
implemented and tested" — 17 hand-written cases against the RFC text. It is now
**measured against the reference suite**, with a stated scope: everything except
compression passes.

## Reproducing

```sh
make release
./build/ws_echo --port 9001 &
podman run --rm --network host \
  -v $PWD/scripts/autobahn:/config:Z \
  -v $PWD/build/autobahn:/reports:Z \
  docker.io/crossbario/autobahn-testsuite:latest \
  wstest -m fuzzingclient -s /config/fuzzingclient.json
```

The full suite takes over 13 minutes here (payments: 12.x/13.x compression cases
are slow and irrelevant), so the config lists cases explicitly. Raise the timeout
for a complete run.
