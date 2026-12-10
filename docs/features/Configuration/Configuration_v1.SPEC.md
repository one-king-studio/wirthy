# Component Specification: Configuration Store

**Related Feature:** [FEATURE.md](FEATURE.md)

## Purpose

Resolve a declared setting from up to four layers, once, at boot. Read it back
through typed accessors that cannot silently return a wrong-typed default.

The store is a **generic value resolver**. It does not know about the reactor,
HTTP, or the entrypoint. That is the one-way rule (`src/config` is index 4): the
concrete key names live in `apps/server` and, later, in `Server_Kernel`.

## Requirements

### Functional

- [ ] A setting is **declared** with a name, a type and a default.
- [ ] Resolution order is fixed: **default < file < environment < override**.
- [ ] `AsString`, `AsInteger`, `AsBoolean` read a resolved value.
- [ ] Reading an **undeclared** key raises: it is a programming error, not a
      runtime condition.
- [ ] Reading a declared key whose text does not parse raises, naming the key,
      the offending text and the layer it came from.
- [ ] A required setting that resolves to nothing raises at `Boot`.
- [ ] The file format is flat `key = value`, `#` comments, blank lines tolerant,
      malformed line rejected with its line number.
- [ ] Environment names are derived deterministically: `server.port` →
      `WIRTHY_SERVER_PORT` (upper-case, dots and dashes to underscores).

### Non-Functional

- Performance: resolution at boot only; `< 1 ms` for ~20 keys.
- Reads after resolution allocate nothing.
- Reliability: no leak under `make test-leak`; a failed `Boot` leaves nothing
  half-built.
- Portability: Linux and macOS, no new dependency.

## Contracts & Interfaces

### Public API

```pascal
type
  { How a setting's text becomes a value. Declared, not inferred, so a typo in a
    key is a compile-visible declaration site rather than a silent miss. }
  TConfigKind = (ckString, ckInteger, ckBoolean);

  { Where a resolved value came from. Reported in errors, and the whole point of
    a layered store: "it is set somewhere" is not a useful diagnostic. }
  TConfigLayer = (clDefault, clFile, clEnvironment, clOverride);

  TConfigDefinition = record
    Name: string;          { 'server.port' }
    Kind: TConfigKind;
    Default: string;       { text; '' with Required means "not set" }
    Required: Boolean;
    Description: string;   { for a future config:show }
  end;

  { Environment access, injected so a test never mutates the real environment. }
  TConfigEnvSource = function(const AName: string): string of object;

  TConfigStore = class
  public
    constructor Create;
    { Declare a setting. Declaring the same name twice raises: two owners of one
      key is the drift this exists to prevent. }
    procedure Declare(const ADef: TConfigDefinition);
    { Load a file. Missing file is not an error (the layer is simply empty);
      a malformed line raises with its number. }
    procedure LoadFile(const APath: string);
    procedure SetEnvironmentSource(const ASource: TConfigEnvSource);
    { The explicit layer: what an operator typed on this invocation. }
    procedure SetOverride(const AName, AValue: string);
    { Resolve every declared key, or raise listing what is missing or unparsable.
      Called once. Reading before Boot raises. }
    procedure Boot;

    function AsString(const AName: string): string;
    function AsInteger(const AName: string): Integer;
    function AsBoolean(const AName: string): Boolean;
    { Which layer supplied AName. For diagnostics and for the precedence test. }
    function LayerOf(const AName: string): TConfigLayer;
    function IsDeclared(const AName: string): Boolean;
  end;
```

### Data Contracts

```pascal
type
  { A resolved value with its provenance. Kept together because a value without
    its layer cannot explain itself. }
  TConfigValue = record
    Text: string;
    Layer: TConfigLayer;
  end;
```

### Event Contracts

None. Configuration is read once at boot; there is no change notification, by
design (see *Out of Scope* in the FEATURE).

## Architecture

### Prior Art & Reuse

- **`TStringList`** already reads a key=value file, strips nothing usefully, and
  gives line numbers via its index. `TStringList.Values[Name]` exists and is
  tempting — it is documented here as **not** used, because it hides which line
  matched and cannot distinguish "absent" from "present and empty". The file
  layer is a small explicit loop over `TStringList` instead.
- **`SysUtils.GetEnvironmentVariable`** covers the environment layer; no binding
  to write.
- **`TServiceContainer`** exists and is *not* used: configuration is resolved
  before any container exists, and making a setting a service would put a
  resolution behind an interface for no gain.
- **`TReactorSettings`** is the consumer, not a duplicate. It is the wiring
  record that crosses a fork; the store is where its field values come from.
  The boundary: the store returns typed values, the entrypoint assigns them.

**The gap to build** is therefore small: a declaration table, a precedence
walk, and typed conversion.

### Component Boundaries

- **Owns:** the declaration table, resolved values, provenance.
- **Depends on:** `SysUtils`, `Classes` only.
- **Side effects:** reads one file and the process environment. Mutates nothing.

### Data Flow

1. **Declare** every setting the application uses (once, before `Boot`).
2. **LoadFile** parses `key = value` into a file-layer map; a malformed line
   raises immediately with its number.
3. **Boot** walks each declaration: override, else environment, else file, else
   default. A required key with no value raises, and the message lists **all**
   missing keys, not just the first — one restart per missing key is a bad
   operator experience.
4. **Read** through typed accessors, which look up an already-resolved record.

### Integration Patterns

Synchronous, single-threaded, boot-only. The store is not safe for concurrent
declaration after `Boot` and does not pretend to be; `Declare` after `Boot`
raises, the same rule the container applies after its own `Boot` (read-only
definitions are what make the read path lock-free).

Ownership: the store owns its strings; it is a `class` freed by its creator.

## Validation Rules

### Input

- A setting name must be non-empty and must not contain whitespace.
- `ckBoolean` accepts `true/false`, `1/0`, `yes/no`, case-insensitive. Anything
  else is an error naming the accepted forms.
- `ckInteger` accepts an optional leading `-` and digits; `TryStrToInt` decides.
- The file rejects: a line with no `=`, an empty key, or an empty key after
  trimming. The message carries the 1-based line number.

### Output Guarantees

- `AsInteger`/`AsBoolean` never invent a default: after `Boot` the stored text
  already parsed, so they convert and cannot fail. Conversion errors therefore
  surface at `Boot`, which is the only place an operator can act on them.
- `LayerOf` is always defined for a declared key.

## Error Handling

### Error Types

- **Validation:** malformed file line, bad declaration (duplicate/blank name).
- **Missing required:** reported at `Boot`, listing every missing key.
- **Programming error:** reading an undeclared key, or reading before `Boot`.

### Error Contracts

```pascal
type
  EConfigError = class(Exception);        { declaration, file, type, required }
  EConfigNotReady = class(EConfigError);  { read before Boot }
```

The entrypoint converts `EConfigError` at boot into one line and exit 2, exactly
as it now does for a half-TLS configuration.

## Testing Requirements

> Each item becomes a named fpcunit method in `tests/TestConfigStore.pas`.

### Unit Tests

- [ ] `ResolvesDefaultWhenNothingElseSetsIt`
- [ ] `FileLayerBeatsTheDefault`
- [ ] `EnvironmentBeatsTheFile`
- [ ] `OverrideBeatsEverything` — the same key set at all four layers, asserting
      both the value and `LayerOf` (precedence AND provenance, in one test).
- [ ] `EnvironmentNameIsDerivedFromTheKey` — `server.port` reads
      `WIRTHY_SERVER_PORT`.
- [ ] `UndeclaredKeyRaises`
- [ ] `ReadingBeforeBootRaises`
- [ ] `MissingRequiredKeyIsReportedAtBoot` — and the message names the key.
- [ ] `AllMissingRequiredKeysAreReportedTogether`
- [ ] `BadIntegerIsReportedWithItsLayer` — names key, text and layer.
- [ ] `BooleanAcceptsTheDocumentedForms` / `BooleanRejectsAnythingElse`
- [ ] `MalformedFileLineIsRejectedWithItsLineNumber`
- [ ] `CommentAndBlankLinesAreIgnored`
- [ ] `DuplicateDeclarationRaises`
- [ ] `DeclaringAfterBootRaises`

### Integration Tests

- [ ] The reactor's settings are built from the store: a store with
      `tls.cert`/`tls.key` set produces a `TReactorSettings` with TLS on, and
      one with only `tls.cert` produces the **refusal** — the existing
      half-config guard, now reachable from configuration rather than flags.

## Performance Targets

- `Boot` with ~20 declared keys: < 1 ms.
- `AsInteger`/`AsString` after boot: no allocation for a string already stored.

## Security Considerations

- The file is read as text; no includes, no interpolation, no shell expansion.
  A config file cannot execute anything.
- **Secrets:** a certificate *key* may be supplied via configuration. The store
  must never print a value in an error message — only the key name and layer.
  That rule is why errors name the layer instead of echoing the text for
  required-key failures, and why a future `config:show` must redact by a
  declared `Secret` flag.
- No environment variable is trusted to be well-formed; every one goes through
  the same parse as a file value.

## Success Criteria

### Functional

- [ ] All four layers resolve in the documented order.
- [ ] All validation rules enforced.
- [ ] All error scenarios handled.
- [ ] `make check` green.

### Quality

- [ ] No leaks.
- [ ] The precedence test asserts provenance as well as value.
- [ ] Adding a setting touches one declaration site.

## Future Considerations

- `--config PATH` and a default path search.
- A `Secret: Boolean` flag on the definition, for redaction.
- `config:show` printing key, layer and a redacted value.
- Section prefixes as a naming convention (`server.port`) rather than a syntax.
