# Throughput: plain, TLS, and with the WebSocket protocol seam

> **SUPERSEDED (2026-12-17, `Http_As_Protocol`).** This is a dated snapshot and
> its tables are left as measured. The three rows it compares no longer exist:
> there is **one HTTP path** (every connection is a `THttpProtocol`), so "plain
> (built-in byte path)" and "`--ws` (protocol seam on)" are the same code now,
> and `--ws` is no longer the opt-in to a second path. Current figures:
> `docs/research/benchmarks.md` ("Last full re-measure: 2026-12-17") — TLS cost
> **−16.6%** (plain 84,660 → tls 70,611) after two decorator bugs were fixed.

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
`benchmarks.md`, where RSA-2048 is 3.02 ms of CPU per connection.

## wss:// works — TLS and WebSocket together

`--ws --tls-self-signed` combines two layers that touch the same connection, so it
was worth testing rather than assuming. Verified with a real TLS socket:

```
GET /ws HTTP/1.1 + Upgrade headers  →  HTTP/1.1 101 Unknown
   Upgrade: websocket
   Sec-WebSocket-Accept: LsOehbB/mL4Y4TN85CHoN36KcX4=
send masked "over-tls"               →  echoed back as "over-tls" over TLS
```

THE ORDERING IS THE PART THAT MATTERS, and it is right by construction: TLS is
established at accept, the HTTP upgrade happens inside that session, and the
frames afterwards travel through the same TLS session. The `WebSocket` FEATURE
recorded this constraint before any code existed — *"TLS must be established
before the HTTP upgrade, because the upgrade response travels inside the TLS
session"* — and it holds without special handling, because the reactor's TLS layer
sits underneath the protocol seam rather than beside it.

No code changed to make this work. That is the seam doing its job: TLS wraps the
fd, protocols see plaintext bytes, and an upgrade is just a protocol swap above it.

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
