# Binary size

Measured on this machine, release flags `-O2 -CX -XX -Xs` (smartlink, dead-code
elimination, stripped).

## The numbers

| Binary | Size | What it contains |
| --- | --- | --- |
| Baseline (`cthreads` + `SysUtils`) | **129 KB** | an empty Pascal program |
| + mbedTLS (`NetTls`) | **299 KB** | baseline + TLS linking |
| **Minimal reactor server** | **1.04 MB** | HTTP + reactor, one handler, no TLS |
| **`wirthy-server` (the demo)** | **1.62 MB** | full app: routing, DI, config, middleware, TLS, cluster, JSON+TOML |
| **`ws_echo` (the WS echo)** | **1.46 MB** | HTTP + reactor + TLS + **WebSocket** |
| `wirthy-server` **debug** | 6.8 MB | `-O- -Crtio -Sa -gl`, unstripped |

The demo figure was **1.49 MB** when this doc was first written; it is **1.62 MB**
now (1,699,048 bytes), after the serialization codecs, the log service, the event
bus and the JSON + TOML endpoints landed. Re-measured on the current tree.

## Where it goes

Release `wirthy-server`, by ELF section:

| Section | Size |
| --- | --- |
| `.text` | 1,182 KB |
| `.rodata` | 328 KB |
| `.eh_frame` | 80 KB |
| `.data` | 56 KB |
| `.bss` | 63 KB |

**mbedTLS is ~170 KB — about 11% of the binary.** That surprised me: the vendored
TLS stack is *not* what makes it large. The reactor, HTTP parser and the demo's
features are, at roughly 735 KB over the TLS baseline.

**WebSocket adds essentially nothing measurable.** `ws_echo` carries a full HTTP
server, TLS *and* RFC 6455 in 1.46 MB — marginally *smaller* than the demo server,
which has more application features. Framing does not cost binary size.

## Why it is small

`-CX -XX` (smartlinking) is doing the work: units and functions that are never
referenced are dropped. A program that only uses `SysUtils` pays 129 KB, so the
RTL floor is real but modest, and everything above it is code this project
actually reaches.

`-Xs` strips symbols. That accounts for the debug/release gap: 6.3 MB → 1.5 MB is
mostly symbol tables and range/overflow-check code, not different logic.

## Comparison to the project's premise

"One compiled binary, no runtime, no package manager, no installer" — at 1.5 MB
with TLS included, statically, depending only on libc (`ldd` shows `libc.so.6`
and nothing else), that holds.
