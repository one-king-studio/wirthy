#!/usr/bin/env python3
"""holdconns.py - hold N concurrent connections open and report server memory.

WHY THIS EXISTS. Every other benchmark here measures throughput, which needs
requests in flight and therefore acquires per-connection buffers. The question
this answers is different: what does 10,000 connections COST when they are just
sitting there?

That distinction matters because the HTTP reactor acquires read and write buffers
LAZILY - the first byte is what causes the first allocation. So an idle connection
should cost its record and nothing else, and that is either true or it is not.

WRK CANNOT DO THIS. wrk sends requests; there is no way to hold sockets open and
silent with it.

    python3 scripts/holdconns.py <port> <count> [--hold S]

Reports connected/attempted and exits. Memory is the caller's job: sample
/proc/<pid>/status VmRSS while this is holding, because a reading taken after it
exits measures an idle server and tells you nothing.
"""
import argparse
import socket
import sys
import time


def hold(port, count, seconds):
    socks = []
    ok = 0
    for _ in range(count):
        s = socket.socket()
        # A timeout so a refused connection fails fast instead of hanging 10,000
        # times in sequence.
        s.settimeout(5)
        try:
            s.connect(("127.0.0.1", port))
            ok += 1
        except OSError:
            s.close()
            continue
        socks.append(s)

    print(f"CONNECTED {ok}/{count}", flush=True)
    try:
        time.sleep(seconds)
    finally:
        for s in socks:
            s.close()
    return 0 if ok == count else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("port", type=int)
    ap.add_argument("count", type=int)
    ap.add_argument("--hold", type=float, default=10.0,
                    help="seconds to keep them open (default 10)")
    a = ap.parse_args()
    try:
        return hold(a.port, a.count, a.hold)
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
