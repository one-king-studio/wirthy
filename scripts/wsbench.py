#!/usr/bin/env python3
"""wsbench.py - WebSocket echo throughput: messages/second and latency.

WHY THIS EXISTS. The throughput table measured HTTP on a server with the protocol
seam enabled, which is NOT WebSocket throughput - `ab` cannot speak WebSocket and
reporting one as the other is the conflation this project has paid for repeatedly.
This measures frames: open N connections, send M messages on each, read M echoes,
and report rate plus per-message latency.

WHY PYTHON AND NOT A PASCAL CLIENT. The framing is shared with the server if a
Pascal client is used, so a bug in it cancels out. Python's socket + a hand-built
frame is independent of our code - the same argument the TLS load client makes -
and there is no per-message crypto to make the GIL the bottleneck (an echo does no
TLS and no signature).

WHAT IS MEASURED, precisely:
  - ECHO RATE: messages sent AND echoed, per second, across all connections.
  - LATENCY: per message, from send to matching echo, as percentiles.
A message is counted only when its echo comes back, so a server that silently
drops frames shows a low rate rather than a fast one.

USAGE:
  python3 scripts/wsbench.py <port> --conns 50 --msgs 200 [--payload 32]
"""

import argparse
import asyncio
import os
import ssl
import struct
import sys
import time


def handshake_request(host, port, path):
    key = __import__("base64").b64encode(os.urandom(16)).decode()
    return (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host}:{port}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n\r\n"
    )


def masked_frame(payload):
    """A client MUST mask every frame (RFC 6455 5.1); an unmasked one is refused."""
    mask = os.urandom(4)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    n = len(payload)
    if n < 126:
        header = bytes([0x81, 0x80 | n])
    else:
        header = bytes([0x81, 0x80 | 126]) + struct.pack("!H", n)
    return header + mask + masked


async def read_exact(reader, n):
    return await reader.readexactly(n)


async def one_connection(host, port, path, msgs, payload, lats, errors, ctx=None):
    try:
        # A TLS port expects a ClientHello first; sending a cleartext handshake to
        # one gets the connection reset, which is the server being CORRECT. The
        # first version of this script had no TLS support and reported that reset
        # as a benchmark failure - the client's bug, not the server's.
        reader, writer = await asyncio.open_connection(host, port, ssl=ctx)
        writer.write(handshake_request(host, port, path).encode())
        await writer.drain()

        # Read the response head, then anything already buffered past it.
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = await reader.read(4096)
            if not chunk:
                errors.append("closed during handshake")
                return
            buf += chunk
        head, _, rest = buf.partition(b"\r\n\r\n")
        if b" 101 " not in head.split(b"\r\n")[0] + b" ":
            errors.append("not 101: " + head.split(b"\r\n")[0].decode(errors="replace"))
            return

        buffered = rest

        for _ in range(msgs):
            t0 = time.perf_counter()
            writer.write(masked_frame(payload))
            await writer.drain()

            # Server frames are unmasked. Read one whole frame, using anything
            # already buffered first - a leftover byte from the previous read
            # would otherwise desynchronise every subsequent frame.
            while len(buffered) < 2:
                buffered += await read_exact(reader, 2 - len(buffered))
            b0, b1 = buffered[0], buffered[1]
            ln = b1 & 0x7F
            off = 2
            if ln == 126:
                while len(buffered) < 4:
                    buffered += await read_exact(reader, 4 - len(buffered))
                ln = struct.unpack("!H", buffered[2:4])[0]
                off = 4
            elif ln == 127:
                while len(buffered) < 10:
                    buffered += await read_exact(reader, 10 - len(buffered))
                ln = struct.unpack("!Q", buffered[2:10])[0]
                off = 10
            while len(buffered) < off + ln:
                buffered += await read_exact(reader, off + ln - len(buffered))
            frame = buffered[: off + ln]
            buffered = buffered[off + ln :]

            lats.append(time.perf_counter() - t0)
            opcode = b0 & 0x0F
            if opcode == 0x8:
                errors.append("server closed mid-benchmark")
                return
            if frame[off:] != payload:
                errors.append("echo mismatch")
                return

        writer.close()
        try:
            await writer.wait_closed()
        except (OSError, ConnectionError):
            pass
    except Exception as exc:  # noqa: BLE001 - report, never hide
        errors.append(f"{type(exc).__name__}: {exc}")


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("port", type=int)
    ap.add_argument("--conns", type=int, default=50)
    ap.add_argument("--msgs", type=int, default=200)
    ap.add_argument("--payload", type=int, default=32)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--path", default="/ws")
    ap.add_argument("--tls", action="store_true",
                    help="speak wss:// (the server must have TLS enabled)")
    args = ap.parse_args()

    ctx = None
    if args.tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        # The self-signed certificate is ephemeral, so it cannot be pinned in
        # advance; this measures frame throughput, not verification.
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE

    payload = b"x" * args.payload
    lats, errors = [], []

    t0 = time.perf_counter()
    await asyncio.gather(*[
        one_connection(args.host, args.port, args.path, args.msgs, payload, lats, errors, ctx)
        for _ in range(args.conns)
    ])
    elapsed = time.perf_counter() - t0

    total = args.conns * args.msgs
    print(f"conns            {args.conns}")
    print(f"msgs_per_conn    {args.msgs}")
    print(f"payload_bytes    {args.payload}")
    print(f"echoed           {len(lats)}/{total}")
    print(f"wall_seconds     {elapsed:.2f}")
    print(f"msgs_per_sec     {len(lats) / elapsed:.0f}")
    print(f"failures         {len(errors)}")
    if lats:
        q = sorted(lats)
        def pct(f):
            return q[min(len(q) - 1, int(f * len(q)))] * 1000
        print(f"latency_p50_ms   {pct(0.50):.3f}")
        print(f"latency_p95_ms   {pct(0.95):.3f}")
        print(f"latency_p99_ms   {pct(0.99):.3f}")
        print(f"latency_max_ms   {max(q) * 1000:.3f}")
    for e in errors[:3]:
        print(f"  error: {e}")
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
