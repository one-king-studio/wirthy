# Service scopes: which lifetime, and why

Four lifetimes. Pick by asking one question: **how long must the state live?**

| If the state... | Use |
| --- | --- |
| is configured once and never changes | `slConstant` |
| must be shared by everything for the whole process | `slSingleton` |
| belongs to one request (or one offloaded job) | `slScoped` |
| must be a fresh object each time | `slFactory` |

The follow-up question that catches most mistakes: **does it hold anything that
belongs to a shorter lifetime?** If yes, it cannot be a singleton. The container
raises `EServiceScopeViolation` if you try — see "The leak this prevents" below.

## `slConstant` — an instance you already have

```pascal
{ Built before registration. Ownership passes to the container: do not free it. }
Cfg := TAppConfig.Create;
Cfg.LoadFromEnv;
Container.RegisterConstant('config', Cfg);
```

Use for: parsed config, a compiled route table, build metadata. Things whose
construction already happened and whose lifetime is the process.

Do **not** use it for something you construct lazily — that is a singleton, and
the container will build it at boot in a defined order.

## `slSingleton` — one instance, built at boot, shared forever

```pascal
Container.RegisterSingleton('db.pool',
  function(const ACtx: IServiceContext): TService
  begin
    Result := TDbPool.Create(TAppConfig(ACtx.Resolve('config')));
  end);
```

Built eagerly at `Boot`, so the first request never pays for it and `Resolve`
needs no lock. Use for: connection pools, caches, template engines, anything
expensive and stateless-per-request.

**A singleton must not capture a scoped service.** That is the leak.

## `slScoped` — one instance per scope

A scope is a lifetime region. `src/http` opens one per request; `src/server`
opens one per offloaded job. The container itself does not know what a request is.

```pascal
Container.RegisterScoped('request.tx',
  function(const ACtx: IServiceContext): TService
  begin
    { One transaction per request, committed or rolled back when the scope dies. }
    Result := TTransaction.Create(TDbPool(ACtx.Resolve('db.pool')));
  end);
```

Use for: the current user, a transaction, a per-request cache/logger, anything
holding request state. Disposed automatically when the request completes.

**Offloaded work gets its own scope, parented to global — not the request's.** A
scoped service resolved inside a worker is a *different instance* from the one
the handler sees. That is deliberate: nothing request-scoped crosses a thread.

## `slConnection` — one instance per connection, shared by its requests

```pascal
Container.RegisterConnection('conn.codec',
  function(const ACtx: IServiceContext): TService
  begin
    { A negotiated compression dictionary, a counter, a protocol parameter. }
    Result := TCodec.Create;
  end);
```

Built on first resolve in a **connection** scope, disposed when the connection
ends. A request scope delegates this resolve to its parent, so every request on
that connection shares the one instance.

### USE ONLY FOR NON-IDENTITY STATE

This is the one lifetime that can leak between *users*, so the rule is absolute:

**Safe:** compression dictionaries, connection-established protocol parameters,
per-connection counters and metrics.

**Never:** the current user, a cart, a tenant, a permission set.

Why: **a reverse proxy can carry several clients over one upstream keep-alive
connection.** Connection-scoped identity would then be shared between different
users — the most serious failure this container can have. Identity is also
established per *request* from a cookie or token; at connection time you have
verified nothing.

Test it by asking: *if a proxy multiplexed another user onto this connection,
would they see this?* If yes, it belongs in `slScoped`.

## `slFactory` — new instance every time, caller owns it

```pascal
Container.RegisterFactory('report.builder',
  function(const ACtx: IServiceContext): TService
  begin
    Result := TReportBuilder.Create;
  end);

{ The caller owns and frees the result. }
B := TReportBuilder(Container.Resolve('report.builder'));
try
  B.Build;
finally
  B.Free;
end;
```

Use for: short-lived builders, parsers, iterators — anything whose state is
genuinely local. The container does **not** track these, so `Shutdown` will not
free them. This is the one place where "the container owns everything" does not
apply, and it is why factories are the sharpest tool here.

## The leak this prevents

The classic container leak is a long-lived object capturing a short-lived one:

```pascal
{ WRONG - raises EServiceScopeViolation at resolve time. }
Container.RegisterSingleton('mailer',
  function(const ACtx: IServiceContext): TService
  begin
    { 'request.user' is scoped: the first request's user would be captured in a
      singleton and retained for the life of the process, holding everything
      that user object references. }
    Result := TMailer.Create(TUser(ACtx.Resolve('request.user')));
  end);
```

The framework catches this at resolve time rather than at the memory graph. The
fix is to resolve the short-lived thing where it is used:

```pascal
{ RIGHT - the mailer is a singleton; it takes the user per call. }
Container.RegisterSingleton('mailer',
  function(const ACtx: IServiceContext): TService
  begin
    Result := TMailer.Create;
  end);

{ ...in the handler: }
TMailer(ACtx.Resolve('mailer')).Send(ACtx.Resolve('request.user'), Msg);
```

## Rules to remember

1. **The container owns what it holds.** Registering a constant transfers
   ownership — do not free it yourself.
2. **Factories are the exception.** You own the result.
3. **Never let a longer-lived scope depend on a shorter-lived one.** The container
   enforces it; the fix is always "resolve it where you use it".
4. **`Shutdown` is the cleanup hook**, not the destructor. Put resource release
   there so it runs in the right order, before dependencies are freed.
5. **Do not call `Free` on a service.** The container disposes it. (Pascal cannot
   stop you; the leak check will.)
6. **Request-scoping guarantees DISPOSAL, not NON-RETENTION.** The container
   frees what it holds; it cannot stop your code copying a pointer out. A
   singleton that stores a scoped service passed as an argument still retains it
   forever, and no guard sees it — that leak is invisible by construction. The
   guard only catches the case where a *builder* resolves a scoped service.
