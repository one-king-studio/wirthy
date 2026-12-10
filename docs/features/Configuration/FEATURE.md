# Configuration

## Overview

A layered, typed configuration surface: defaults, then a config file, then
environment variables, then an explicit override. One place for a setting to be
declared, resolved and read, so a setting cannot be silently absent from one
code path and present in another.

## Problem Statement

The server currently boots from command-line flags parsed in
`apps/server/WirthyServer.lpr`, and those flags are then carried by hand into
each reactor. That has already cost three bugs of the same shape:

- The **router** was not carried across the fork, so `--workers N` silently
  reverted to string dispatch.
- **TLS** was not carried either, so `--workers N --tls-cert … --tls-key …`
  started plaintext servers that announced themselves as listening.
- **Half a TLS configuration** was accepted as "no TLS", which is the same class:
  an absent setting does not fail, it changes behaviour.

`TReactorSettings` fixed the *wiring* (one record, one `ApplyTo`, both paths).
It did not fix the *source*: values still arrive as positional flag parsing, a
typo in a flag name is a silent no-op, and there is no way to configure anything
without editing the entrypoint.

Who feels it: an operator deploying the binary, and any future feature that needs
a setting (every remaining Tier 1 and Tier 2 feature does).

## Goals

- One declaration site per setting, with a documented type and default.
- A fixed, explainable precedence order: **default < file < environment < explicit**.
- A missing *required* setting fails at boot with one clear line, like the
  half-TLS case now does.
- No new runtime dependency: parse the environment and a plain key/value file
  with the RTL we already have.

## Non-Goals

See *Out of Scope*. In particular this is **not** a YAML/TOML/JSON parser, and
not an annotation-driven binding framework.

## User Stories

- As an **operator**, I want to set `server.port` in a config file for a
  deployment and override it with `WIRTHY_SERVER_PORT` in a container, so that
  the same binary serves both without a rebuild.
- As a **framework author**, I want to declare a setting once with its type and
  default, so that adding a feature setting does not mean editing argument
  parsing in the entrypoint.
- As a **maintainer**, I want an unknown or misspelled setting to be reported
  rather than ignored, so that a silent no-op cannot masquerade as configuration.

## Acceptance Criteria

### Functional Requirements

- [ ] A configuration store resolves a key from four layers in the order
      default → file → environment → explicit override, later winning.
- [ ] Values are read through typed accessors: `AsInteger`, `AsBoolean`,
      `AsString`, with a documented failure mode for a bad value.
- [ ] A declared setting carries a type and a default, so `AsInteger` on an
      undeclared key is a programming error that raises, not a silent `0`.
- [ ] Environment mapping is deterministic and documented:
      `server.port` ⇄ `WIRTHY_SERVER_PORT`.
- [ ] The key/value file format is line-oriented, supports `#` comments and
      blank lines, and rejects a malformed line with the line number.
- [ ] A required setting that is absent at boot raises, and the entrypoint turns
      that into one line and a non-zero exit — the same shape as the TLS refusal.
- [ ] The reactor's settings can be built from the configuration store, so TLS
      and the other reactor fields have one source rather than flag parsing.

### Non-Functional Requirements

- [ ] Resolving a setting happens at boot only; reading a resolved value at
      request time allocates nothing.
- [ ] No leak under `make test-leak`.
- [ ] Portable: Linux and macOS. No new `deps/` entry.
- [ ] `make check` stays green.

## Success Metrics

### Quantitative

- Boot-time resolution of ~20 settings: **< 1 ms** (one file read, one
  environment scan; there is no reason for more).
- Zero allocations per read of an already-resolved value.
- Test count: at least one named test per acceptance criterion above.

### Qualitative

- Adding a new setting is a one-line declaration plus a default — no change to
  argument parsing.
- A misconfigured deployment fails with a message that names the key and the
  layer it came from.

## Constraints

### Technical

- Free Pascal 3.3.1, `{$mode delphi}`, `-Sew` (warnings are errors).
- `src/config` is index 4 in the one-way order: it may use `src/support` and
  `src/container` only. It may **not** know that HTTP or the reactor exist —
  the same rule that made the container's scopes generic (`slScoped`, not
  `slRequestScoped`).
- Must not use `TDictionary`'s `D[key] := value` setter (raises `EListError` on
  an absent key); use `AddOrSetValue`.

### Business / Time

- Small by design. If this starts needing a grammar, the scope is wrong.

## Dependencies

### Internal

- `src/support` — string helpers if needed.
- Consumed by `apps/server` and, later, by any feature needing a setting.

### External

- None. `SysUtils.GetEnvironmentVariable` and `TStringList` are sufficient.

## Risks

- **Becoming a config library.** A layered store invites INI/TOML support, typed
  schema validation and hot reload. *Mitigation:* the format is deliberately
  line-oriented key=value, and the SPEC names unsupported constructs explicitly.
- **Precedence confusion.** Four layers is three chances to be surprised.
  *Mitigation:* one fixed order, documented in the SPEC and asserted by a test
  that sets the same key at all four layers.
- **Colliding with `TReactorSettings`.** Two "settings" concepts invites drift.
  *Mitigation:* `TReactorSettings` stays the *wiring* record (what crosses a
  fork); Configuration is the *source* of those values. Stated in both places.
- **Environment leakage between tests.** A test that sets an env var must clear
  it. *Mitigation:* the store takes an injectable environment source, so most
  tests never touch the real environment.

## Out of Scope

- INI sections, TOML, YAML, JSON. The file is flat `key = value`.
- Hot reload / file watching. Configuration is read once at boot.
- Encrypted or remote (etcd/Consul) configuration sources.
- A schema language or code generation.
- Binding configuration to arbitrary object fields by name (reflection-free
  typed accessors only).
- Command-line parsing itself. Flags stay in the entrypoint for now; the SPEC
  says which flag maps to which key, and that flags are the *explicit* layer.

## Future Considerations

- A `--config` flag and a documented default path (`/etc/wirthy.conf`,
  `./wirthy.conf`).
- Per-worker overrides once the cluster grows beyond a port and a strategy.
- A `config:show` diagnostic that prints every resolved key and the layer it
  came from — the natural companion to "a silent no-op cannot masquerade as
  configuration".

## Notes

**ICE score: Impact 7, Confidence 9, Ease 8.** It is the dependency for every
remaining Tier 1 feature (`Server_Kernel` needs boot settings), and it is small.
It is deliberately *after* the TLS fixes: those were correctness bugs reachable
today, whereas this is structure.
