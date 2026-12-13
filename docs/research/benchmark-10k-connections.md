# 10,000 connections per worker

The last benchmark in the set, and the one that speaks to the architecture's
central claim: a single-threaded reactor handling many concurrent connections.

## Single worker, connections with traffic flowing

`scripts/poc.sh` (which targets `/probe` — see the note at the end), release
build, `ab -k`:

| Connections | Server threads | Established | Peak RSS | Requests | Failures | req/s |
| --- | --- | --- | --- | --- | --- | --- |
| 1,000 | **1** | 1,000 | 7,640 KB | 40,000 | 0 | 78,378 |
| 5,000 | **1** | 5,000 | 17,172 KB | 40,000 | 0 | 53,469 |
| **10,000** | **1** | **10,000** | **28,700 KB** | 40,000 | **0** | 24,391 |

**One thread, ten thousand connections, zero failures.** `Threads: 1` in
`/proc/<pid>/status` sampled while all 10,000 sockets were established — this is
not thread-per-connection and it is not blocking.

> **The comparable historical figure was 96 MB for 10,000 connections** (see
> `poc-10k-connections.md`). It is now **28.7 MB** — the pooled-buffer work the
> earlier document called "the next step" landed and this is what it bought.

## Multiple workers, 10,000 connections each

`--workers N` with N × 10,000 connections held open, `wrk -t4` driving traffic:

| Workers | Connections | Total established | Peak RSS (sum) | req/s |
| --- | --- | --- | --- | --- |
| 2 | 18,000 | 18,000 | 50.8 MB | **114,939** |
| 3 | 27,000 | 27,000 | 74.7 MB | 88,592 |

Both rows: 0 failures, 0 non-2xx.

**Connections distribute near-perfectly**, which is the thing `SO_REUSEPORT` is
supposed to do and now measurably does. With 3 workers holding ~20,000 sockets:

| Process | Open fds |
| --- | --- |
| supervisor | 6 |
| worker 1 | 6,559 |
| worker 2 | 6,734 |
| worker 3 | 6,740 |

The supervisor holds no connection state at all; each worker takes an even third.
Throughput does **not** scale past 2 workers here (114,939 → 88,592), which is the
same client-sharing-physical-cores limit documented in
`benchmark-worker-scaling.md` — `wrk` on 4 threads plus 3 CPU-bound workers on 6
physical cores is oversubscribed.

## The real finding: idle connections are nearly free

Every measurement above has traffic flowing, so every connection has acquired its
read and write buffers. The interesting question is what a connection costs when
it is simply *sitting there* — which is the shape of a long-poll, a WebSocket
idle, or a keep-alive client that walked away.

`scripts/holdconns.py N` opens N sockets and holds them silent:

| Workers | Connections | RSS before | RSS while held | Delta |
| --- | --- | --- | --- | --- |
| 1 | 10,000 | 5,384 KB | 5,400 KB | **+16 KB** |
| 2 | 20,000 | 9,568 KB | 9,600 KB | **+32 KB** |

**Twenty thousand idle connections cost 32 KB of resident memory.**

That is not a measurement artefact — `ss` confirmed all 20,000 established, and
the server held 20,009 open fds while this was taken. It is the lazy-acquisition
design working exactly as intended: a connection's record is allocated up front
(136 bytes per slot, already inside the baseline), and **no buffer is acquired
until the first byte arrives**.

### Where the memory actually is

RSS is not the whole cost, and reporting only RSS would be dishonest. The kernel
holds socket buffers the process never sees:

```
/proc/net/sockstat at 20,000 held connections:
  TCP: inuse 20015  alloc 40018  mem 659 pages
```

659 pages ≈ **2.6 MB in kernel socket buffers** — about 130 bytes per connection
for an established-but-silent socket. So the honest total for 20,000 idle
connections is ~2.6 MB of kernel memory plus ~32 KB of process memory, not zero.

### And the cost once traffic flows

Subtracting the idle baseline from the busy measurements:

| Measurement | Marginal per connection |
| --- | --- |
| 10,000 conns, 1 worker | **2.33 KB** |
| 18,000 conns, 2 workers | **2.36 KB** |

Consistent across worker counts, which is what you want: the per-connection cost
belongs to the connection, not to the worker. ~2.3 KB is a 1 KiB read buffer plus
its write buffer plus record overhead — the pool's small class, acquired on first
byte.

**So: ~0 KB idle, ~2.6 KB in the kernel, ~2.3 KB in process once serving.** Three
numbers, all true, and quoting any one of them alone would mislead.

## A correction to the historical baseline

`scripts/poc.sh` has always requested `/probe`, and **no `/probe` route existed
until this session** — it returned 404 for every request. The historical row in
`poc-10k-connections.md` (96 MB, 64,103 req/s) was therefore measured against the
404 handler: the *connection* numbers are sound, but the throughput figure was
never measuring the echo route it claims to.

The route now exists (it echoes the request target, so the row prices request
parsing rather than the constant path), and `ab` reported `Failed requests: 0`
throughout because it counts transport failures rather than status codes.

## Reproducing

```sh
make release
sh scripts/poc.sh 18400 40000          # throughput at 1k / 5k / 10k connections

# idle connections, which is the question wrk cannot answer:
./build/release/bin/wirthy-server --port 18470 --workers 2 &
python3 scripts/holdconns.py 18470 20000 --hold 12 &
sleep 8
for P in $(pgrep -x wirthy-server); do
  awk '/VmRSS/{print $2}' /proc/$P/status
done | awk '{s+=$1} END{print s" KB"}'
```

`holdconns.py` exists because `wrk` cannot hold sockets open and silent — it only
sends requests. Meanwhile sampling `VmRSS` after the holder exits measures an idle
server and tells you nothing, which is why the two steps are separate.
