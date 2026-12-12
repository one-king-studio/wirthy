#!/usr/bin/env python3
"""tlsload.py - hold N concurrent TLS connections against the server and report.

WHY THIS EXISTS. `ab` cannot speak TLS, and scripts/poc.sh depends on it. So the
claim "TLS at 10k connections" has never actually been measured - it was projected
from 1k. This measures it with a client that shares NO code with the server:
python's asyncio + OpenSSL. An in-tree client would be measuring our own bugs
alongside our own server, and this project has already been burned by exactly that
(see docs/research/poc-10k-connections.md, where our loadgen lied).

WHAT IT REPORTS, and why each one matters:
  - peak established: what the SWEEP in poc.sh measures, so the numbers compare.
  - peak server RSS: the per-connection cost, which is the whole architectural bet.
  - failures and where they happened: a run that "succeeded" while half the
    handshakes failed is worse than one that failed loudly.

USAGE:
  python3 tlsload.py <port> <conns> [--requests N] [--ramp S] [--hold S]

The connections are held OPEN and IDLE after the handshake by default, because the
claim under test is about concurrency, not throughput. --requests adds a one-shot
GET per connection on top.
"""

import argparse
import asyncio
import os
import resource
import ssl
import sys
import time


def read_proc(pid, field):
    """One field from /proc/<pid>/status, or 0."""
    try:
        with open(f"/proc/{pid}/status") as f:
            for line in f:
                if line.startswith(field + ":"):
                    return int(line.split()[1])
    except OSError:
        pass
    return 0


def server_pid(name="wirthy-server"):
    """The release server's pid, matched EXACTLY.

    `pgrep -f wirthy-server` matches this script's own command line when the path
    appears in it, which is the trap already recorded on the board. -x matches the
    process NAME only.
    """
    out = os.popen(f"pgrep -x {name}").read().split()
    if not out:
        raise SystemExit(f"no {name} process found; start one first")
    return int(out[-1])


class Sampler:
    """Polls the server's threads and RSS while the run happens.

    Sampling, not a final reading: RSS is returned to the allocator and may be
    lower after the connections close, and the peak is what describes the cost.
    """

    def __init__(self, pid, interval=0.05):
        self.pid = pid
        self.interval = interval
        self.peak_rss = 0
        self.peak_threads = 0
        self._task = None
        self._stop = False

    async def _run(self):
        while not self._stop:
            self.peak_rss = max(self.peak_rss, read_proc(self.pid, "VmRSS"))
            self.peak_threads = max(self.peak_threads,
                                    read_proc(self.pid, "Threads"))
            await asyncio.sleep(self.interval)

    def start(self):
        self._task = asyncio.create_task(self._run())

    async def stop(self):
        self._stop = True
        if self._task:
            await self._task


async def open_one(host, port, ctx, made, holding, errors, barrier, lats):
    """One connection: handshake, report PER-CONNECTION latency, hold, release.

    The latency recorded is THIS connection's own handshake duration - from calling
    open_connection to the handshake completing - not the run's wall clock. Those
    are different questions and the run-level number cannot answer this one: a
    10,000-connection burst finishing at t=10.4s says nothing about whether each
    handshake took 10s or 1ms.
    """
    t_begin = time.monotonic()
    try:
        reader, writer = await asyncio.open_connection(
            host, port, ssl=ctx, server_hostname=None)
        lats.append(time.monotonic() - t_begin)
        made.append(1)
        await barrier.wait()
        # Sit idle. This is the state the concurrency claim is about.
        await holding.wait()
        writer.close()
        try:
            await writer.wait_closed()
        except (ssl.SSLError, OSError):
            # A close-notify race on teardown is not a failure of the claim.
            pass
    except Exception as exc:                      # noqa: BLE001 - report, never hide
        errors.append(f"{type(exc).__name__}: {exc}")


async def request_one(host, port, ctx, errors, path="/health"):
    reader, writer = await asyncio.open_connection(
        host, port, ssl=ctx, server_hostname=None)
    try:
        writer.write(
            f"GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n"
            .encode())
        await writer.drain()
        head = await reader.read(64)
        if not head.startswith(b"HTTP/1."):
            errors.append(f"bad response: {head[:40]!r}")
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except (ssl.SSLError, OSError):
            pass


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("port", type=int)
    ap.add_argument("conns", type=int)
    ap.add_argument("--requests", type=int, default=0,
                    help="send this many GETs after connecting")
    ap.add_argument("--ramp", type=float, default=0.0,
                    help="seconds to spread connection attempts over")
    ap.add_argument("--hold", type=float, default=3.0,
                    help="seconds to hold the connections open")
    ap.add_argument("--proc", default="wirthy-server",
                    help="process NAME to sample RSS from (pgrep -x)")
    args = ap.parse_args()

    pid = server_pid(args.proc)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    # The generated certificate is ephemeral and self-signed, so it cannot be
    # pinned in advance. Verification is deliberately OFF here: this measures
    # concurrency, and a verifying client would fail on a certificate that only
    # exists in the server's memory.
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE

    made, errors, lats = [], [], []
    barrier = asyncio.Event()
    holding = asyncio.Event()
    sampler = Sampler(pid)
    sampler.start()

    t0 = time.monotonic()
    tasks = []
    for i in range(args.conns):
        tasks.append(asyncio.create_task(
            open_one("127.0.0.1", args.port, ctx, made, holding, errors, barrier, lats)))
        if args.ramp and i % max(1, args.conns // 50) == 0:
            await asyncio.sleep(args.ramp / 50)

    # Wait for every attempt to settle, bounded.
    deadline = args.hold + args.ramp + 30
    while len(made) + len(errors) < args.conns and time.monotonic() - t0 < deadline:
        await asyncio.sleep(0.02)
    handshake_s = time.monotonic() - t0

    peak_established = len(made)
    await asyncio.sleep(0.5)          # let RSS settle at full concurrency
    rss_at_peak = read_proc(pid, "VmRSS")
    threads = read_proc(pid, "Threads")

    req_ok = 0
    if args.requests:
        rt0 = time.monotonic()
        rres = []
        await asyncio.gather(*[
            request_one("127.0.0.1", args.port, ctx, rres)
            for _ in range(args.requests)])
        req_ok = args.requests - len(rres)
        errors.extend(rres)
        req_s = time.monotonic() - rt0
    else:
        req_s = 0.0

    holding.set()
    await asyncio.sleep(0.3)
    await sampler.stop()
    for t in tasks:
        t.cancel()
    await asyncio.gather(*tasks, return_exceptions=True)

    print(f"conns_requested  {args.conns}")
    print(f"conns_established {peak_established}")
    print(f"handshake_seconds {handshake_s:.2f}")
    print(f"server_threads   {threads}")
    print(f"peak_rss_kb      {max(sampler.peak_rss, rss_at_peak)}")
    print(f"rss_at_peak_kb   {rss_at_peak}")
    print(f"failures         {len(errors)}")
    if args.requests:
        print(f"requests_ok      {req_ok}/{args.requests}")
        if req_s > 0:
            print(f"req_per_sec      {req_ok / req_s:.0f}")
    if lats:
        q = sorted(lats)
        def pct(f):
            return q[min(len(q) - 1, int(f * len(q)))]
        print(f"hs_latency_p50_ms {pct(0.50) * 1000:.1f}")
        print(f"hs_latency_p95_ms {pct(0.95) * 1000:.1f}")
        print(f"hs_latency_p99_ms {pct(0.99) * 1000:.1f}")
        print(f"hs_latency_max_ms {max(q) * 1000:.1f}")
        print(f"hs_latency_mean_ms {sum(q) / len(q) * 1000:.1f}")
        print(f"hs_latency_min_ms {min(q) * 1000:.1f}")
    ru = resource.getrusage(resource.RUSAGE_SELF)
    client_cpu = ru.ru_utime + ru.ru_stime
    print(f"client_cpu_s     {client_cpu:.2f}")
    print(f"client_cpu_pct   {100 * client_cpu / max(handshake_s, 0.001):.0f}")
    for e in errors[:5]:
        print(f"  first_error: {e}")
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
