# FPC Gotchas

Free Pascal and RTL traps that cost real debugging time. Each entry has the same
shape: the symptom, the cause, the rule. Entries marked **verified** were
reproduced in this repo; entries marked **inherited** come from the reference
project and are not yet re-proven here.

## The compiler picks the wrong config

- **Symptom:** `Fatal: Can't find unit system used by <program>`, on a machine
  where FPC plainly works.
- **Cause:** FPC reads `~/.fpc.cfg` and `/etc/fpc.cfg` before anything else. A
  user-level config naming one unit tree shadows a *different* installation: the
  compiler starts, then is pointed at the old tree's units.
- **Rule:** pass `-n @<root>/lib/fpc/etc/fpc.cfg` for the compiler actually in
  use. `-n` ignores the default configs; `@file` loads the matching one. The
  Makefile derives it from `$(FPC)` — override with `FPC_CFG=` only if the
  layout is unusual. **Verified** (the first build in this repo failed exactly
  this way).

## Makefile tabs

- **Symptom:** `*** missing separator. Stop.`, often after an editor or a patch
  rewrote indentation.
- **Cause:** a recipe line must begin with a TAB, and "invisible" whitespace is
  the least reliable thing in a file.
- **Rule:** this project sets `.RECIPEPREFIX = >` and every recipe line starts
  with `>`. GNU Make >= 3.82. There is no TAB in the Makefile, so an editor
  cannot silently break the build. **Verified.**

## Unicode

- **`cthreads` must be the first unit** in any Unix program that uses threads or
  synchronization — before `SysUtils`, before anything. Without it, threading is
  not slow, it is *broken*.
- **`cwstring` immediately after it** in any program that handles non-ASCII
  text. Otherwise the RTL installs an ASCII-only widestring manager and implicit
  `AnsiString`↔`UnicodeString` conversions replace each non-ASCII code unit with
  `?`.
- **`cwstring` present is not enough: the implicit `UnicodeString`→`string`
  conversion is still lossy.** The *decode* direction (`UnicodeString(s)`,
  `UTF8Decode`) is fine, but `string(U)` writes `?`. Encode explicitly with
  `UTF8Encode(U)` at every encode boundary and assign the `RawByteString` result
  to a `string`. **Inherited.**

## Warnings are errors

Tests and libraries build with `-Sew`, so every warning fails the build. The
ones that actually bite:

- **Uninitialised managed function result.** `function F: TStringArray;` that
  assigns only on some paths warns. Initialise at the top: `Result := nil;` and
  `SetLength(Result, 0);`. **Verified.**
- **Converting pointers to signed integers.** `PtrInt(P) - PtrInt(Q)` warns
  ("may result in wrong comparison results and range errors"). Use the unsigned
  type: `PtrUInt`. This matters most in allocators and buffer arithmetic.
  **Verified** (the buffer probe failed on it).
- **`for ... in` over a function result.** The loop variable is read-only; you
  cannot reassign it inside the body. Iterate an array by index if you need a
  trimmed copy. **Verified.**
- **Unhandled `case` branch.** No bare `else` to silence an enum: handle every
  branch explicitly. **Inherited.**

## Containers

- **`TDictionary`'s `D[key] := value` setter raises `EListError` when the key is
  absent.** The default property looks like an upsert and is not one. Use
  `AddOrSetValue`. **Inherited.**

## Units and compilation

- **Every unit self-declares `{$mode delphi}{$H+}`.** The build therefore does
  **not** pass `-Mdelphi`; it is redundant.
- **FPC reuses a precompiled unit only when flags match and the source is still
  on the search path.** The ppu records the *relative* source path, so `-FU`
  (output) and `-Fu` (search) must agree, and the defines must match. A mismatch
  silently invalidates every ppu.
- **A vendored library may use a different `{$mode}`.** Let it set its own; do
  not force a global mode on vendored code. **Inherited.**

## Threads and memory

- **Always `WaitFor`/`Free` threads and the objects they own.** `make test-leak`
  runs the suite under heaptrc and exits **203** if anything is still allocated.
- **An arena/growable buffer that relocates invalidates every pointer into it.**
  Either record offsets and re-derive from the base, or bound the buffer and fail
  closed. This project's request arena is deliberately fixed-size for exactly
  this reason (see `docs/features/Arena_Allocator/`).

## Sockets and readiness (verified on Linux/x86-64, FPC 3.3.1)

- **`epoll_create` / `epoll_ctl` / `epoll_wait` ARE bound** in the `linux` unit.
  `TEPoll_Event` is correctly 12 bytes (4 events + 8 data). Confirmed by calling
  `epoll_ctl` and getting `ctl=0`.
- **`EPOLLRDHUP` is NOT exported** by FPC's `linux` unit. Declare it yourself:
  it is a stable ABI value, `$2000`. Needed to detect half-close while
  edge-triggered.
- **`EPOLLET`, `EPOLLIN`, `EPOLLOUT`, `EPOLLERR` ARE exported** and usable.
- **`FpPoll` IS bound** in `BaseUnix`, and its signature is *not* what you would
  guess: it takes a **`var` array** of `TPollFd` plus a count and a timeout —
  `FpPoll(Fds, Count, TimeoutMs)` — not a pointer and a count. `POLLIN`/
  `POLLOUT` are exported. An earlier attempt passing `@Fds[0]` failed with
  "Incompatible type for arg no. 2: Got Pointer, expected LongWord".
- **`kqueue` / `kevent` are NOT bound anywhere** in the installed FPC unit tree.
  Darwin's fast path needs a hand-written binding or a C shim.
- **`select()` is not a fallback at our scale:** `FD_SETSIZE` caps it at 1024
  descriptors on most systems, below the per-thread connection target.

## fcl-web (verified)

- **`fphttpserver` is thread-per-request.** Measured on a live `TFPHTTPServer`
  with `Threaded := True`: idle **1** thread, 10 concurrent in-flight requests
  **11** threads, drained **1**. A held-open connection with no request adds no
  thread. It has no readiness-multiplexing path.
- **`httpdefs.TRequest` is a class over `TStrings`** — managed, refcounted,
  allocation per header. Not POD; not safe to hand to another thread.

Both facts are why this project writes its own HTTP message layer. See
`docs/features/Http_Foundation/FEATURE.md`.

## Related

- `architecture.md` — the one-way library rule.
- `testing.md` — the gates, and test-specific FPC findings.
- `spec-driven-development.md` — the workflow.

---

# Corrections and additions (verified this session)

## CORRECTION: `FpPoll` takes a pointer, not a `var` array

The entry above is **wrong**. It said "takes a `var` array of `TPollFd`". In fact:

```pascal
function FpPoll(fds: ppollfd; nfds: cuint; timeout: cint): cint;
```

It takes a **pointer** to an array of `TPollFd`, plus a count. Passing a dynamic
array fails with *"Got Array Of pollfd, expected ppollfd"*; passing the first
element (`FpPoll(Fds[0], ...)`) fails with *"Got pollfd"*.

**Why the original probe gave a false positive:** a *static* array decays to a
pointer when passed by value, so `FpPoll(Fds, 1, 0)` compiled and worked. A
*dynamic* array does not decay, which is where the real signature showed itself.
The lesson is general: **a static-array probe does not establish a parameter's
type.** Use a dynamic array when probing a C binding.

Working call: `FpPoll(PCardinal(@FFds[0]), Count, TimeoutMs)` or
`FpPoll(PPollFd(@FFds[0]), ...)` — pass the address of element zero.

## ADDITION: `TMethod` is already a type in `System`

- **Symptom:** `Error: Incompatible type for arg no. 1: Got "TMethod", expected "Pointer"`.
- **Cause:** `System.TMethod` is FPC's built-in method-pointer record (`Code`;
  `Data`). Declaring your own `TMethod` for an HTTP verb silently collides.
- **Rule:** never name a type `TMethod`. Ours is `THttpMethod`.

## ADDITION: `Method` as a record field engages the method property machinery

- **Symptom:** `Error: Method identifier expected` at a call site reading the field.
- **Cause:** FPC's extended-record support treats `Method` as privileged; a field
  with that name does not behave as a plain field.
- **Rule:** avoid `Method` as an identifier. Ours is `Verb`.

## ADDITION: the `Sockets` unit already exports `ioRead`/`ioWrite`

- **Symptom:** `Error: Duplicate identifier "ioRead"`.
- **Cause:** `Sockets` declares `TIOSocketFlag`-style members with those names.
- **Rule:** prefix your own readiness flags (`BW_IORead`, ...). Check the RTL
  unit you actually `uses` before naming an enum member.

## ADDITION: one identifier cannot belong to two set types

- **Symptom:** `Duplicate identifier "BW_IORead"` even after renaming.
- **Cause:** `TIoInterest = set of (A, B); TIoReady = set of (A, B, C, D);`
  declares `A` twice in the same scope.
- **Rule:** declare one enum, then two sets over it:
  ```pascal
  TIoFlag = (ioRead, ioWrite, ioError, ioHangup);
  TIoInterest = set of ioRead..ioWrite;
  TIoReady = set of TIoFlag;
  ```

## ADDITION: `{$POINTERMATH ON}` is required to index a pointer

- **Symptom:** `Error: Array type required`.
- **Cause:** `PHeader[I]`, `PByte + Offset` and `P^.Buf[I]` on a typed pointer are
  only legal with pointer arithmetic enabled.
- **Rule:** add `{$POINTERMATH ON}` per unit. It is not implied by
  `{$mode delphi}`.

## ADDITION: `fpGetTimeOfDay` is not exported by `BaseUnix`

- **Symptom:** `Error: Identifier not found "fpGetTimeOfDay"`.
- **Rule:** use `GetTickCount64` from `SysUtils` (monotonic, portable, no unit
  dance). Only reach for wall-clock time when a `Date`-style header needs it.

## ADDITION: a pointer dereference in a `recv`/`send` call is a type error

- **Symptom:** *"Got Byte, expected Pointer"* on `fpRecv(fd, (P + Off)^, Len, 0)`.
- **Cause:** `(P + Off)^` dereferences to the **element** (a `Byte`), not a pointer.
- **Rule:** pass `P + Off`, or `@P^[Off]`. Never append `^`.

## ADDITION: `FpGetRLimit`

- Takes `TRLimit` (**not** `RLimit`) and a single `PRLimit`:
  `FpGetRLimit(RLimitNoFile, @L)`. The `rlim_cur`/`rlim_max` fields hold the
  soft and hard limits.

## Measurement note: a static array hides a binding's real shape

Restating the `FpPoll` lesson because it cost the most time: when probing whether
and how an RTL unit binds a C function, **use a dynamic array and a real call**.
A static array decays, so the compiler accepts forms the real signature forbids.

## ADDITION: a write to a closed peer TERMINATES the process (SIGPIPE)

- **Symptom:** the server vanishes under load. **No exception, no log line, no
  core.** The client tool reports a transport error and the process is simply
  gone.
- **Cause:** `SIGPIPE`'s default action is to terminate the process. Any
  `fpSend`/`write` to a socket whose peer has gone away raises it. A
  request/response server is partly protected by luck - the peer usually stays
  until the response is read - but a **streaming** response is not: the client can
  disconnect between chunks, and the next write kills the server.
- **Rule:** ignore SIGPIPE at startup, in every Unix server binary, not only in a
  cluster supervisor:

  ```pascal
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));   { needs BaseUnix }
  ```

  That converts the signal into an `EPIPE` the send call can report, so a dead
  peer closes one connection instead of the whole server.
- **How it was found:** `ab` exited 104 against a server with an empty log. The
  empty log was the tell - a handled exception would have printed. Silently
  disappearing means a signal, and SIGPIPE is the one that write errors raise.
- **Related trap:** the signal must be ignored in the *single-process* path too.
  Ignoring it only in the supervisor's children meant the simplest, most common
  deployment was the unprotected one.

## ADDITION: ApacheBench cannot benchmark a chunked response

- **Symptom:** `ab -k -n 500 -c 10 URL` reports `Test aborted after 10 failures`
  and a low completion count, against a server that `curl` fetches correctly in
  the same second.
- **Cause:** `ab` does not decode `Transfer-Encoding: chunked`. It reads the
  framing bytes as a malformed body and counts failures.
- **Rule:** benchmark streaming endpoints with a client that speaks the encoding
  (`wrk`, `curl`, `h2load`). Do not conclude a streamed response is broken on
  `ab`'s word alone - confirm with a second client before touching the code.

## ADDITION: a negative-capacity sentinel plus `or` short-circuit raises on the *second* call

- **Symptom:** the first request on a keep-alive connection succeeds and every
  second request returns zero bytes. `ab` reports ~half of all requests failing
  **at concurrency 1**, which looks like a concurrency bug and is not one.
- **Cause:** a buffer record stored capacity as a signed `Integer`, using a
  negative value as a sentinel for "not pooled". The reuse check compared it to an
  unsigned byte count:

  ```pascal
  if (P^.WriteBuf = nil) or (Total > P^.WriteCap) then
  ```

  `or` **short-circuits**, so the first call never evaluated the comparison (the
  buffer was nil) and worked. The second call evaluated it, promoted the negative
  `Integer` to a huge `PtrUInt`, and raised `ERangeError` under `-Cr`.
  The exception was caught by an error boundary and surfaced as a closed
  connection, which hid the real cause.
- **Rule:** never compare a signed sentinel against an unsigned size. Normalise in
  one named helper (`WriteCapacity`) rather than at each call site - the sentinel
  is the trap, and the next caller will fall into it. And when a test that opens a
  fresh connection always passes, add one that **reuses** the connection: `or`
  short-circuiting on the first call is exactly what makes a reuse bug look like a
  passing test.

## ADDITION: a benchmark re-run is only a re-run if the binary was rebuilt

- **Symptom:** three rounds of "the fix did not work", with an unchanged failure
  rate after a genuinely correct fix.
- **Cause:** `make debug` does not exist in this project (the target is
  `make server`). Run with output suppressed, it failed instantly and left the old
  executable in place, so the benchmark measured stale code.
- **Rule:** confirm the build succeeded before drawing a conclusion from a
  measurement. Never suppress build output with `2>&1 | tail` and assume success -
  check the exit status or the presence of the fresh artifact.

## ADDITION: management operators work, and are a footgun for record arrays

FPC 3.3.1 supports the four **management operators** on advanced records
(`Initialize`, `Finalize`, `AddRef`, `Copy`). VERIFIED in this build: a record
implementing `Initialize`/`Finalize` gets real RAII — the finalizer runs
automatically when a local leaves scope, and for globals at program exit.

They were considered for the container (`TService` ownership) and for RAII
wrappers, and **rejected for any type stored in a record array or touched by
`FillChar`/`Move`**. Three verified failures, each of which is silent until it
is an access violation:

1. **`Copy` aliases and double-frees.** A record whose `Copy` copies the pointer
   and whose `Finalize` frees it — the obvious implementation — frees the same
   object twice when two locals are assigned. Result: `EAccessViolation` at
   `end.` (verified, with a plain `B := A`).

2. **`FillChar` leaks silently.** `FillChar(R, SizeOf(R), 0)` zeroes the pointer
   *without* running `Finalize`, so the owned object leaks with no error at all.
   This matters here because the reactor resets connection state with `FillChar`.

3. **`Move` aliases.** `Move(A, Dst, SizeOf(A))` copies the pointer without
   finalising the source, so both records own it and the finalizer runs twice
   (verified `EAccessViolation`).

**Rule:** a record that implements management operators is a MANAGED type. Do not
put one in a flat array, `FillChar` it, `Move` it, or store it in a buffer pool.
For the reactor's POD types (`TRequest`, `TConnection`, `TSlice`) it is out of
question — the whole zero-copy design rests on those having no hidden lifecycle.

**Where they are still worth it:** a narrow RAII wrapper type held only as a
local variable and never bulk-copied — e.g. a `TScopeGuard` that disposes a
service scope when a handler returns. That is a real win and cannot double-free
if it is never assigned.

Note the wiki revision referenced (`125793`, 2018) predates later changes to
`Copy`/`AddRef` semantics; these results are from THIS compiler, not from the
page.

## ADDITION: linking a C static archive from FPC needs `{$linklib}`, not `-k`

VERIFIED against mbedTLS 3.6.7 / FPC 3.3.1 / x86-64.

Four distinct failures, each of which looks like something else:

1. **`-k-lmbedtls` reports `undefined reference` even though `nm` finds the
   symbol in the archive.** FPC passes `-k` libraries BEFORE the object file, so a
   single-pass linker never pulls the member. Reordering and `-lm` do not help.
   **Fix: `{$linklib mbedtls}` in the importing unit**, which places the archive
   after the code that needs it.

2. **A program that only DECLARES an external links cleanly and contains zero
   symbols from the archive** — the linker drops an unused symbol. That looks like
   success. **Any link check must CALL the function**, not just reference it.

3. **`undefined reference to memcpy` / `memset` / `puts`.** A C archive calls
   libc, but FPC will not pull libc in when the archive is the only thing asking.
   **Fix: `{$linklib c}` after the archives.**

4. **`undefined reference to __udivti3`.** mbedTLS bignum uses 128-bit division,
   which is a GCC runtime helper, not libc. **Fix: `{$linklib gcc}` last.**

Final working order:

```pascal
{$linklib mbedtls}
{$linklib mbedx509}
{$linklib mbedcrypto}
{$linklib c}
{$linklib gcc}
```

**And a signature trap:** `void mbedtls_version_get_string(char *string)` writes
into a caller buffer and returns nothing. Declaring it as returning `PAnsiChar`
because the name suggests it does produces an **access violation at runtime** —
the "returned pointer" is whatever is in RAX. Read the header; do not infer the
shape from the name.

## ADDITION: `class var` swallows every field declared AFTER it

- **Symptom:** `Error: Illegal symbol for property access` on three `property`
  declarations, none of which was touched. The properties read ordinary instance
  fields.
- **Cause:** in `{$mode delphi}`, `class var` applies to **every field that
  follows it in the same visibility section**. Declaring one class variable at
  the top of a `private` section silently made `FDefs`, `FCount`, `FBooted` and
  `FGlobal` class variables too — and a property cannot have a class variable as
  its read specifier.
- **The compiler does not say this.** "Illegal symbol for property access" points
  at the property, which is downstream. The field that changed meaning is
  elsewhere.
- **Rule:** declare `class var` **last** in its section, after every instance
  field, and say so in a comment. Or give it its own `class var` section.

  ```pascal
  private
    FDefs: array of TServiceDefinition;   { instance }
    FCount: Integer;                      { instance }
    { Declared LAST: everything after `class var` in this section would become a
      class var too. }
    class var FCurrent: TServiceContainer;
  ```

## ADDITION: a `class function` body needs the real `class` keyword

- **Symptom:** `Fatal: Syntax error, "BEGIN" expected but "identifier
  TSERVICECONTAINER" found`.
- **Cause:** writing the body as `TServiceContainer.Current` when the declaration
  was `class function Current`. A comment placed where the keyword belongs
  (`{ class function } TServiceContainer.Current`) is still missing the keyword —
  the comment is stripped and the qualifier is unrecognised.
- **Rule:** the implementation must repeat `class`:

  ```pascal
  class function TServiceContainer.Current: TServiceContainer;
  begin
    ...
  end;
  ```

## ADDITION: a class declaration cannot follow a procedure in the same `type` block

- **Symptom:** `Warning: (treated as error) Unknown procedure directive had to be
  ignored: "TLOGSERVICE"`, pointing at a line with no directive on it.
- **Cause:** once a `function` or `procedure` has been declared, the `type`
  section is over. A `TFoo = class(...)` after it is parsed as a **directive on
  the preceding declaration**, and the identifier is reported as an unknown
  directive name. Indentation does not matter; scope does.
- **The error names the class, not the cause.** "Unknown procedure directive:
  TLOGSERVICE" looks like a typo in a directive, and there is no directive.
- **Rule:** open a new `type` block for every group of declarations that follows
  a routine:

  ```pascal
  function LogConfigFromStore(const AStore: TConfigStore): TLogConfig;

  type
    TLogService = class(TService)
      ...
    end;
  ```

## ADDITION: an anonymous closure will not bind to an `of object` type

- **Symptom:** `Incompatible type for arg no. 2: Got "anonymous
  function(const IServiceContext): TService;", expected "<procedure variable type
  of function(const IServiceContext): TService of object>"`.
- **Cause:** `of object` means a **method reference** with a hidden `Self`. An
  anonymous function that captures a local is a different calling convention and
  cannot be converted, even when the signatures look identical.
- **Rule:** when the target type is `of object` and the builder needs state,
  store the state in a field and pass a method:

  ```pascal
  type
    TMyTest = class(TTestCase)
    private
      FConfig: TLogConfig;
      function BuildService(const ACtx: IServiceContext): TService;
    end;

  function TMyTest.BuildService(const ACtx: IServiceContext): TService;
  begin
    Result := TLogService.Create(FConfig);
  end;
  ```

## ADDITION: `published` cannot be a record field name

- **Symptom:** `Error: Record types cannot have published sections`, pointing at
  a field declaration that has nothing to do with visibility.
- **Cause:** `published` is a Pascal **visibility directive**, so `Published: Int64;`
  inside a record is parsed as the start of a section, not as a field. The message
  is at least honest here, but it names the section rather than the field.
- **Rule:** do not name a field after any visibility directive — `published`,
  `private`, `protected`, `public`. `PublishedCount` reads well and compiles.

## ADDITION: `Dispatch` collides with `TObject.Dispatch`

- **Symptom:** `Warning: (treated as error) An inherited method is hidden by
  "Dispatch(const TBusEvent;out Int64);"`. Under `-Sew` the warning is fatal.
- **Cause:** `TObject` already has a `Dispatch` (the message-dispatch entry
  point used with `message` handlers). Declaring your own is legal but hides it,
  and the gate rejects warnings.
- **Rule:** pick a name that says what it does — `DeliverTo`, `Handle`, `Route`.
  The same applies to any method name that appears on `TObject`:
  `Free`, `Destroy`, `ClassName`, `ToString`, `Equals`, `GetHashCode`,
  `NewInstance`, `InheritsFrom`, `MethodAddress`, `FieldAddress`.

Both of these cost a compile cycle each on the event bus, and neither error
points at the real cause on the first read.

## ADDITION: `SetLength` does not zero the new region

- **Symptom:** a byte buffer built with `SetLength(S, N)` and filled with
  `Move` held junk between the filled spans — the Postgres startup message
  encoded as `userspostgrestdatabase3test` where `user\0postgres\0…` was
  expected, so the parameter terminators were whatever the heap happened to
  hold. Every NUL-dependent encoder is silently wrong this way, and a round-trip
  test that reads its own output back would NOT catch it.
- **Cause:** the heap allocator returns a reused block. `SetLength` on a fresh
  `AnsiString` reallocates and does not guarantee zeroed bytes (the
  `ReAllocMem`/`SetLength` contract is "contents undefined", unlike `GetMem`'s
  `FillChar` or a `class` instance's zeroed fields).
- **Rule:** WRITE every byte you rely on — including terminators and padding —
  with `Move`/`FillChar`/an assignment. Do not assume a newly sized string is
  blank. Assert it with a byte-for-byte expected literal (the `PgStartupMessage`
  test compares against `#0#0#0#37#0#3#0#0 + 'user'#0'postgres'#0…`), never with
  a re-parse of the encoder's own output — a symmetric bug round-trips clean.
- **Measured** (`FPC 3.3.1`): on a fresh heap `SetLength(32)` happens to be zero
  — 0 of 2000. Allocate and free 500 strings of that size, dirtying them first,
  then `SetLength(32)`: **500 of 500** came back non-zero. So a passing run on a
  quiet process proves nothing here; it is the busy test binary that corrupts the
  bytes. Reproduce it with a dirty heap before trusting a fix for this class.

## ADDITION: a socket from `TTcpConnect` is NON-BLOCKING — a blocking client must clear it

- **Symptom:** a blocking client using `TTcpConnect` reports "the server closed
  the connection" immediately after connecting. `fpSend`/`fpRecv` return -1 with
  `EAGAIN`, which the client reported as a dead peer.
- **Cause:** `TTcpConnect` calls `SetNonBlocking` (it must — a non-blocking
  connect needs it), and it leaves the flag set after `TakeSocket`. A caller that
  then treats the descriptor as blocking gets `EAGAIN` on the first read, before
  the server has said anything at all. `FpPoll` saying "readable" does not make
  the next `fpRecv` blocking-complete either.
- **Rule:** after `TakeSocket`, clear `O_NONBLOCK` (2048 on Linux x86-64, the
  same constant `SetNonBlocking` sets): `FpFcntl(fd, F_SETFL, FpFcntl(fd, F_GETFL,
  0) and (not 2048))`. A non-blocking consumer (the reactor) keeps it set and
  polls; a blocking one must clear it.
