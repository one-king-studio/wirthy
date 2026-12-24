# MySQL's two protocols, and whether protobuf belongs beside JSON/TOML

**Question.** MySQL 9.7 speaks two wire protocols — the classic one on 3306
and the X Protocol on 33060. Should we implement both, and is the X Protocol's
protobuf a serialization format we should support alongside RESP3, JSON and
TOML?

**Short answer.** The operator has decided **the X Protocol is the main
protocol for MySQL**. That makes two things hard prerequisites rather than
later steps: an **outbound TLS upgrade** (the X Protocol has no plaintext auth
path under MySQL 9.7 — proven below) and a **schema-bound protobuf wire codec**
(protobuf is *not* a self-describing serialization format beside RESP3/JSON/TOML
— its meaning is in a schema that does not travel, so a `TSerializable` codec
would decode to a map of field numbers and would not make the protocol work).
Also: **MySQL 9.7 removed `mysql_native_password`** (ERROR 1524), so the
classic-protocol fallback is not the easy escape it was.

## What is on this machine, probed

MySQL 9.7.4, listening on **3306** (classic, protocol 10) and **33060** (X
Protocol, `mysqlx_enable_hello_notice=ON`).

### The X Protocol is protobuf — confirmed on the wire

```
00000000  05 00 00 00 | 0b | 08 05 1a 00
          ^ length      ^ type   ^------^ protobuf payload
          little-endian  = NOTICE (11)
```

A 4-byte **little-endian** length, a 1-byte message type, then protobuf. (The
classic protocol is a 3-byte little-endian length + 1-byte sequence id —
different framing, different everything.)

`CapabilitiesGet` (type 1, empty payload → list all) returns seven
capabilities, each a name and an `Any`: `tls`, `authentication.mechanisms`
(the server offered **`SHA256_MEMORY`**), `doc.formats` (`text`),
`client.interactive`, `compression` (`deflate_stream`, `lz4_message`,
`zstd_stream`), `node_type` (`mysql`), `client.pwd_expire_ok`.

So an X Protocol client must: parse protobuf, negotiate capabilities, do a
session handshake (`SESS_AUTHENTICATE_START` → `CONTINUE` → `OK`), then speak
a session-scoped request/response — `SESS_NEW`, `SESS_QUERY` with a `Stmt`
whose `Any` payload is another protobuf message, `SESS_ROWS`, ... Each of
those has a schema.

### `mysql_native_password` is GONE in 9.7

```
mysql> CREATE USER 'x'@'%' IDENTIFIED WITH mysql_native_password BY 'p'
ERROR 1524 (HY000): Plugin 'mysql_native_password' is not loaded
```

`information_schema.PLUGINS` lists exactly two AUTHENTICATION plugins:
`sha256_password` and `caching_sha2_password`. The SPEC's decision 4 names
`mysql_native_password` as a v2 path — **that half no longer exists on a
current server** and the SPEC needs correcting.

### The auth blocker: `caching_sha2_password` without TLS

The classic handshake (v10, 73 bytes, capability flags `0xdfffffff`) ends in an
`AuthSwitchRequest` to `caching_sha2_password` when a client connects without a
plugin name. The scramble is:

```
XOR( SHA256(pw), SHA256( SHA256(SHA256(pw)) || nonce ) )
```

**When the server has the password cached**, it answers `AuthMoreData 0x03` —
fast auth, no TLS, done. **When it does not** (a fresh server, a rotated
password, a different user), it answers `AuthMoreData 0x04` — *perform full
authentication* — and the client must then either:

- send the plaintext password **over TLS**, or
- ask for the server's **RSA public key** and send the password encrypted with
  it (`--get-server-public-key`).

Neither is implemented in our tree. This is the difference from Postgres:
SCRAM never sends the password, so it works over plaintext; MySQL's default
auth does not have that property.

**What the probe did and did not establish.** The handshake parse and the
`AuthSwitchRequest` to `caching_sha2_password` were observed on the wire. The
fast-path-versus-full-auth split is the protocol's documented behaviour, **not
verified by the probe** — my throwaway client did not complete the handshake
(its capability word and the plugin-name flag were misread, so the server never
accepted the response). Treat the 0x03/0x04 split as documentation until a
client completes it.

**`SHA256_MEMORY` — SOLVED, and it does NOT sidestep the TLS blocker.** See the
section below: the formula is a hex-encoded SHA256 scramble, but it only works
once the server's password cache is warm, and filling that cache needs TLS.

So **"MySQL v1 without TLS" has a real problem**, and it is a design decision
before it is a coding task. Three ways out, in order of how little they cost
the tree:

1. **Require TLS for MySQL** — but the outbound TLS upgrade is deferred to
   v1.1 (SPEC *blockers*), so this makes MySQL v2 wait on it.
2. **Implement the RSA public-key exchange** — needs RSA-OAEP + PKCS#1 v1.5
   padding. mbedTLS has it, but mbedTLS is in a gitignored `deps/` that a
   consumer may not have; a first-party RSA would be a significant new unit.
3. **`sha256_password`** — same RSA requirement, no better.

**RESOLVED, both ways — the tree now does 1 AND 2.** The outbound TLS upgrade
landed (SPEC's v1.1 follow-on), and the RSA exchange landed beside it:
`TlsRsaOaepEncryptSha1` in `Wirthy.NetTls` (mbedTLS already linked, and it owns
the DRBG whose lock OAEP's random seed needs) plus `MyRsaPasswordObfuscate` in
`Wirthy.MyAuth`. The wire shape was verified against the live 9.7.4 — see the
Phase 6 landing notes in `DatabaseWireProtocols_v1.TODO.md`, including the
two things that cost a round: the key reply is `01` + PEM (there is no `0x02`
marker byte in it), and the padding is OAEP/**SHA-1**, not PKCS#1 v1.5.

**The residual weakness, stated plainly:** the RSA path takes the server's
public key from the same unauthenticated plaintext socket, so it defends
against passive eavesdropping and not against a man in the middle who
substitutes a key. That is why TLS exists and why the tree offers both.

## Protobuf as a serialization format: the mismatch

The three codecs we ship — RESP3, JSON, TOML — are **self-describing**: the
bytes carry both the values and what the values *are*. `{"a":1}` is complete.

Protobuf is the opposite. The bytes are "field 1, variable-length; field 3,
fixed 32-bit" — the *meaning* is in a `.proto` schema that is compiled into the
sender and the receiver and does not appear on the wire. `08 05` means
`compression = 5` only because a schema says field 1 of that message is an
enum.

That has two concrete consequences for "protobuf beside JSON/TOML":

- **Decode needs a schema.** A generic codec over `TSerializable` could produce
  `map<field-number, value>` — but nothing would tell it that field 1 is a
  *compression level* rather than a string length. So a generic protobuf codec
  is a map of numbers, which is not what the X Protocol needs.
- **Encode needs a schema too.** The same problem in reverse: which field
  number do I put `vkMap`'s key `"compression"` in?

We have no `.proto` parser and no codegen (a compiler-shaped thing this tree
does not have), so the honest options are:

- **A small schema-bound protobuf wire codec** in `src/support` —
  `ProtobufEncodeVarint` / read a tagged field / read a length-delimited field,
  with the X Protocol's ~15 message field maps written by hand beside it. That
  is a normal amount of code, and it is what an X Protocol driver would
  actually consume.
- **A generic `TSerializable` codec** — possible to write, but it would be a
  number→value map and would not make the X Protocol work; it would be a
  serialization format nobody can use without a schema.

## Recommendation — after the SHA256_MEMORY finding

**THE OPERATOR HAS DECIDED: the X Protocol is the main protocol for MySQL.**
The probe findings change what that costs, so they are recorded here.

1. **The outbound TLS upgrade is now a HARD PREREQUISITE, not a v1.1 item.**
   The X Protocol has no plaintext auth path under MySQL 9.7:
   - **PLAIN** is refused in cleartext: `Invalid authentication method PLAIN`.
   - **SHA256_MEMORY** works over plaintext *only after the server's password
     cache is warm* — and only PLAIN over TLS (or a not-installed component)
     can warm it. A client cannot bootstrap the cache itself.
   - **MYSQL41** verifies `mysql_native_password` accounts, and under 9.7 the
     only account plugins are `caching_sha2_password` and `sha256_password`
     (`mysql_native_password` is gone — ERROR 1524).
   So the first step of the X Protocol work is the outbound TLS upgrade: the
   `tls` capability → wrap the socket → then PLAIN. That is the `blockers`
   entry the roadmap called "an outbound TLS upgrade does not exist" (deferred
   to v1.1); for the X Protocol it is v0.

2. **What the X Protocol needs, in order** (all confirmed on the wire here):
   the framing (4-byte **little-endian** length + 1-byte type + protobuf
   payload), a schema-bound protobuf wire codec (varint/tag/length-delimited,
   no generic `TSerializable` codec), `CapabilitiesGet`/`Set` (capabilities:
   `tls`, `authentication.mechanisms`, `doc.formats`, `client.interactive`,
   `compression`, `node_type`, `client.pwd_expire_ok`), `AuthenticateStart`/
   `Continue` with the TLS+PLAIN path and `SHA256_MEMORY` (the hex-encoded
   formula above), then `SessNew`, `Sql.StmtExecute` (`Any`-typed SQL payload),
   and the result-set messages.

3. **Do NOT add a generic protobuf serialization format.** Protobuf is not a
   self-describing codec like RESP3/JSON/TOML; its meaning is in a schema that
   does not travel. A `TSerializable` protobuf codec would decode to a map of
   field numbers and would not make the X Protocol work. A **schema-bound**
   protobuf wire codec beside the driver is the reusable part.

4. **The `.proto` schemas are not in-tree.** MySQL's are on GitHub
   (`mysqlx-connector-python/src/mysqlxpb/mysqlx/protocol/*.proto` and
   `mysql/mysql-server`), and the connector's Python implementation
   (`lib/mysqlx/authentication.py`) is the reference for the auth formulas —
   fetched during this probe, not vendored.
   in the SPEC, just with a concrete note on what it costs.


## SHA256_MEMORY: the formula, proven end-to-end

**The formula** (from MySQL Connector/Python's `mysqlx/authentication.py`, the
`Sha256MemoryAuthPlugin`, and confirmed against the server):

```
hash1 = SHA256(password)
hash2 = SHA256(hash1)
xored = hash1 XOR SHA256(hash2 + nonce)      # nonce = the 20-byte challenge
response = "\0" + username + "\0" + HEX(xored)   # 64 hex chars, lower case
```

The **hex encoding** is what a first attempt misses: sending the raw 32 bytes is
refused with the same "Access denied" as a wrong password. The server checks the
length is exactly `SHA256_DIGEST_LENGTH * 2` (64) and `hex2octet`s it
(`plugin/x/src/cache_based_verification.cc`).

**But the formula alone is not enough.** `Cache_based_verification` looks the
user up in the X plugin's own in-memory password cache
(`m_sha256_password_cache->get_entry(user, host)`), and if the entry is not
there it fails — no matter how correct the scramble is. So:

1. The cache starts **empty** on every server start.
2. It is filled **only** by a path that has the plaintext password:
   - **PLAIN over TLS** (the mechanism refuses a plaintext connection:
     `Invalid authentication method PLAIN`), or
   - the `mysqlx_cache_cleaner` component, if installed (not here).
3. `FLUSH PRIVILEGES` clears it.

MySQL's own test suite states this exactly
(`mysql-test/suite/x/include/test_connection_auth_mechanism_memory.inc`):

> when: *The cache is empty, the memory request is going to fail*; *plain auth
> is going to fill the cache*; *The cache is filled, the memory auth request is
> going to be successful*; *FLUSH PRIVILEGES is going to clear the cache, the
> memory auth request is going to fail*

**Proven on this machine**, step by step:

```
1. TLS TLSv1.3  CapabilitiesSet('tls') -> OK, wrap in TLS, AuthenticateStart('PLAIN')
   -> [Notice, AuthenticateOk]              the cache is now warm for this user
2. plaintext    AuthenticateStart('SHA256_MEMORY') -> 20-byte challenge
   -> AuthenticateContinue("\0probe\0" + hex(xor))  -> AUTHENTICATED
```

So `SHA256_MEMORY` **does** work over plaintext — *once the cache is warm*, and
warming it is exactly the thing that needs TLS. A client cannot bootstrap the
cache itself.

**The consequence for the choice of protocol is unchanged: the TLS blocker
stands for both protocols.** The X Protocol needs it to do any auth at all (PLAIN
is refused in cleartext; SHA256_MEMORY can only work after a TLS-fed cache).
The classic protocol needs it for `caching_sha2_password` full auth. TLS is not
avoidable by picking the X Protocol.

## What this is not

Not a decision — the SPEC's decision 1 ("Postgres first, then MySQL") stands,
and this note argues only about *which* MySQL protocol is the v2 bargain and
what the protobuf idea costs. No code was written for this note; the probes
above were throwaway Python against the local server.
