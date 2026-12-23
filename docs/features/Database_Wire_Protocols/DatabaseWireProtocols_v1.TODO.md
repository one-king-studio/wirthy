# Implementation Plan: Database Wire Protocols v1

**Related Specification:** `DatabaseWireProtocols_v1.SPEC.md`
**Related Feature:** [FEATURE.md](FEATURE.md)

## Overview

Postgres first (the regular framing), then MySQL. Each phase gates on
`make check`; every message is a byte-level test.

## Implementation Tasks

### Phase 0 — the artifact chain

- [x] `FEATURE.md`, `SPEC.md`, this file
- [x] Add the row to `docs/features/FEATURES.md`
- [x] Re-order the ROADMAP: the wire protocols before `Validation`

### Phase 1 — the Postgres message layer (bytes only)

- [ ] **Test**: a message parser reads `type + int32 length + payload`
- [ ] **Implement**: `Wirthy.PgProtocol` — `README` the framing, a resumable
      parser (`need more` consumes nothing)
- [ ] **Test**: a partial message is retained and resumed
- [ ] **Test**: `StartupMessage` and `SSLRequest` encoded byte-for-byte

### Phase 2 — authentication

- [ ] **Test**: cleartext and MD5 auth against recorded vectors
- [ ] **Test**: SCRAM-SHA-256 (RFC 5802/7677) against recorded vectors
- [ ] **Implement**: the auth exchange; the client's SCRAM proof

### Phase 3 — queries and results

- [ ] **Test**: a simple query (`Q`) → `RowDescription` + `DataRow` rows + `ReadyForQuery`
- [ ] **Test**: an extended query with `$1` bound parameters, never interpolated
- [ ] **Test**: an `ErrorResponse` preserves the engine's message and `SQLSTATE`
- [ ] **Implement**: rows as `TSerializable` maps; the result record

### Phase 4 — the pool and the await model

- [ ] **Test**: borrow/return; the bound refuses; a borrow parks
- [ ] **Implement**: `TDbPool` (bounded, reactor-thread)
- [ ] **Test**: a query parks the caller and resumes on `ReadyForQuery`
- [ ] **Implement**: the park-await wiring (`paPark` + `ResolveParked`)

### Phase 5 — the live test

- [ ] A test against the real Postgres 19 (`/usr/pgsql-19/bin/initdb` for a
      private trust-auth cluster), **skipped with a reason** when absent

### Phase 6 — MySQL (v2, after Postgres lands)

- [ ] The handshake, `caching_sha2_password`, `COM_QUERY`, prepared statements
- [ ] The same phases above, byte-first

## Dependencies & Ordering

### Must Complete Before Starting

- Phase 1 before 2 (auth needs the framing).

### Critical path

1. Framing → 2. auth → 3. queries → 4. pool/await → 5. live.

## Files to Create/Modify

### New Files

```
src/database/Wirthy.PgProtocol.pas
src/database/Wirthy.PgProtocol.Test.pas
src/database/Wirthy.DbPool.pas
src/database/Wirthy.DbPool.Test.pas
```

### Modified Files

```
tests/WirthyTests.pas   (the colocated test units)
```

## Success Criteria

- [ ] A `SELECT` with a bound parameter works against a real Postgres
- [ ] The protocol is byte-testable with no socket
- [ ] `make check` green (tests, leak, isolation, architecture)
