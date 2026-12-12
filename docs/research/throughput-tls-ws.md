# Throughput: plain, TLS, and with the WebSocket protocol seam

Release build, `ab -k -n 60000 -c 50` on `/health`, three runs each, same machine,
nothing else running. TLS and WebSocket are **runtime flags**, so this compares
one binary rather than three builds.

| Config | Runs (rps) | Mean | vs plain |
| --- | --- | --- | --- |
| **Plain** (built-in byte path) | 100,079 / 102,673 / 101,183 | **101,312** | — |
| **`--ws`** (protocol seam on) | 103,380 / 107,467 / 102,870 | **104,572** | **+3%** |
| **`--tls-self-signed`** | 56,782 / 57,513 / 56,371 | **56,889** | **−44%** |

## The finding that matters: the protocol seam is FREE

`--ws` engages `ProtocolFactory`, which puts **every** connection on a
per-connection `THttpProtocol` with its own arena instead of the reactor's
built-in byte path. I flagged this as an unmeasured cost and expected a
regression. Measured, it is **within noise of plain** — the runs overlap
(102,870 vs 101,183 at the low end; 107,467 vs 102,673 at the high end).

So the earlier caution — "a WebSocket endpoint costs the whole server the
protocol path" — was right about the *mechanism* and wrong about the *magnitude*.
The per-connection arena allocation does not show up at 50 concurrent connections
on a pipelined keep-alive benchmark. It may still show at 10k idle connections
(arena memory, not throughput), which is NOT measured here.

## TLS costs 44%, and that is the honest price

56,889 vs 101,312 rps. Every request is decrypted and re-encrypted, so a
per-request cost is expected; 44% for AES-GCM through mbedTLS is a plausible
figure, not a red flag.

Note this is the **steady-state** cost with a warm keep-alive connection. The
handshake cost is separate and much larger per connection — see
`benchmark-2026-12.md`, where RSA-2048 is 3.02 ms of CPU per connection.

## What is NOT measured, and why

**WebSocket message throughput (frames/s echo).** The table above measures HTTP
on a server with the seam enabled — it says nothing about how fast frames are
echoed. Measuring that needs a native WebSocket load client; `scripts/tlsload.py`
does handshakes, not frames, and `ab` cannot speak WebSocket. Writing one is a
small job but it is not this table, and reporting the seam's *HTTP* cost as if it
were *WebSocket* throughput would be the kind of conflation this project has been
paying for all session.

**10k concurrent connections with the seam on.** Arena-per-connection means the
28.6 MB at 10k plaintext will grow. Not measured.
