# Conformance: what we claim, and what we do not

**Read this before quoting any compliance statement.** The claim below is narrow
and mechanical on purpose: every row in the matrix names an RFC section and, if
tested, the test that proves it. `TestConformance` fails the gate if a row cites
a test that does not exist — so this document cannot drift from the code.

## The claim

> Wirthy implements the **MUST-level, server-applicable** requirements of
> RFC 9110 and RFC 9112 that are enumerated in `http11-matrix.md`, verified by
> the tests named there. Requirements outside that set are listed as out of
> scope and are **not** claimed.

That is the whole of it. There is deliberately no "RFC Compliant" badge, because
a badge cannot tell a reader what it covers.

## What we implement ourselves, and what we delegate

| Area | Who implements it | What our tests prove |
| --- | --- | --- |
| **HTTP/1.1** | **Us** — hand-written parser and serialiser | That our code obeys the RFC |
| **TLS 1.3** | **mbedTLS 3.6.7** — we call it | That our *use* of it is correct, NOT that TLS 1.3 is correct |
| HTTP/2 | Nobody | Nothing — not implemented |
| HTTP/3 | Nobody | Nothing — not implemented |

**We do not claim TLS 1.3 compliance and should not.** mbedTLS implements
RFC 8446 and carries its own test suite. Claiming it would be claiming credit
for someone else's crypto. `tls-matrix.md` records the *integration* requirements
instead: data path, verification, credentials, yield behaviour.

HTTP/2 and HTTP/3 appear here only so a reader knows their absence is a decision
rather than an oversight.

## Out of scope, stated plainly

These are real requirements we knowingly do not meet. They are listed so nobody
has to guess.

| Requirement | RFC | Why not |
| --- | --- | --- |
| Response caching semantics | 9111 | No cache layer; `Cache` is a contract only |
| Proxy behaviour (all of 9110 §7.6) | 9110 | We are an origin server |
| `Expect: 100-continue` | 9110 §10.1.1 | Not implemented; body is simply read |
| `Transfer-Encoding: chunked` **request** bodies | 9112 §7.1 | Answered 501; documented in the adversarial suite |
| `Upgrade` / protocol switch | 9110 §7.8 | Blocks WebSocket; `Http_Protocol` is planned |
| Chunked trailers | 9112 §7.1.2 | Not parsed |
| RFC 6265 cookies | 6265 | No cookie layer yet (`Session` is planned) |
| RFC 7239 `Forwarded` | 7239 | No proxy awareness |
| Client-side HTTP | — | `Tcp_Client` / `Http_Protocol` are planned |
| Full TLS conformance | 8446 | Delegated to mbedTLS; see above |

## How the matrix is kept true

`tests/TestConformance.pas` enumerates the live fpcunit registry and asserts:

1. every matrix row with a test name names a test that **is registered**;
2. every row without a test name is marked `untested` or `out-of-scope`, so an
   omission is visible rather than implied;
3. the counts in this file match the matrix — a hand-maintained number is a
   number that rots.

A renamed or deleted test therefore fails `make check`, not a review.

## Current totals

Generated from `http11-matrix.md` + `tls-matrix.md`:

```
HTTP/1.1 requirements asserted :  see TestConformance output
HTTP/1.1 rows marked untested  :  counted, not hidden
TLS integration requirements   :  counted
Out-of-scope items             :  listed above
```

The numbers are printed by the test rather than written here, because a number
in prose is a number nobody updates.

## Adding a requirement

1. Add a row to the matrix: id, RFC, section, level, our words, test name.
2. Write the test. Cite the RFC section in its comment.
3. Run `make check`. If the name is wrong or the test missing, it fails.
