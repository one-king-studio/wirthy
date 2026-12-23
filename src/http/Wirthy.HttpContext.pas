unit Wirthy.HttpContext;
{ The per-request context handed to a handler: the request's service scope and
  its matched route parameters.

  WHY EXPLICIT AND NOT AMBIENT. An ambient "current scope" was considered and
  rejected (board decision #20). Three reasons, all concrete in this codebase:

  - The offload path cannot see it. A worker thread receives only
    TWorkOutcome(Slot, Status, Body), so a request-scoped service resolved inside
    offloaded work would resolve against nothing.
  - A thread-local fix is a known leak here. src/async/AsyncContext.pas
    documents, verified, that FPC does not finalise a managed interface
    threadvar on thread exit.
  - Forget-to-clear is the bug class this reactor already paid for four times:
    per-connection state initialised at accept but not re-initialised on reuse.
    An ambient scope has that exact shape, and it fails SILENTLY - the next
    request resolves the previous request's services.

  This record makes the dependency visible in the type instead.

  WHY IT CARRIES PARAMS. TRouteAction takes only (request, response), so matched
  route parameters had nowhere to go and were discarded. They belong here
  because this is the per-request surface that already exists. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.ContainerRegistry, Wirthy.NetOutbound;

type
  { POD. Holds a scope the reactor creates and disposes; the record does NOT own
    it, and must not be stored beyond the request it was made for. }
  TRequestContext = record
    { The request's service scope, or nil when the app uses no DI. A nil scope is
      a supported configuration, not an error: handlers that do not resolve
      services must not be forced to carry one. }
    Scope: TServiceScope;
    { Matched route parameters. Count is 0 for an unrouted request. }
    Params: TRouteParams;
    { THE CONNECTION SLOT this request is being served on. A handler that
      answers LATER (TResponse.Await) needs it to name itself back to the
      reactor: ResolveParked takes a slot. -1 when a handler is driven outside
      a reactor (a unit test), which ResolveParked treats as a no-op. }
    Slot: Integer;
    function Resolve(const AId: string): TService;
    function ParamText(const AName: string): string;
    function HasParam(const AName: string): Boolean;
  end;

  { Called with a parsed request. Returns the body to send. Returning False
    closes the connection without responding.

    THESE THREE HANDLER SHAPES LIVE IN src/http, not in the reactor. They
    describe what an HTTP handler IS; the reactor only calls them. Extraction
    step 3 moved them here so the dispatcher can be a src/http unit - a
    src/http unit may not use a src/server one. }
  TRequestHandler = function(const ARequest: TRequest;
    out AStatus: Word; out ABody: string): Boolean of object;

  { The response-shaped handler. Preferred over TRequestHandler when assigned: it
    can set headers, choose a body mode, and STREAM - none of which an
    `out ABody: string` can express. TRequestHandler stays for the simple case and
    for error responses, so existing handlers keep working unchanged. }
  TResponseHandler = function(const ARequest: TRequest;
    var AResponse: TResponse): Boolean of object;

  { The handler shape that receives the context. Added ALONGSIDE
    TResponseHandler - the same additive way ResponseHandler was added alongside
    Handler - so no existing handler breaks. When assigned, it takes precedence. }
  TContextHandler = function(const ARequest: TRequest;
    var AResponse: TResponse; const ACtx: TRequestContext): Boolean of object;

  { THE HOOKS. These describe when a request leaves the inline HTTP path — to a
    worker pool, to an fd the reactor drives, or to a static file. They lived in
    src/server with the reactor that first implemented them; they are here
    because the dispatcher that consults them is a src/http unit (extraction
    step 3a's rule again: a src/http unit may not use a src/server one). }

  { Consulted BEFORE the inline handler. Returning True means this request must
    be offloaded: the caller hands APath to a work pool and the connection
    waits, so the loop can serve everything else while the pool blocks on
    whatever it needs to. The inline handler is then not called.

    Additive rather than a change to TRequestHandler, so an app that does no
    blocking work is unaffected. }
  TOffloadHook = function(const ARequest: TRequest; out APath: string;
    out ABusyMs: Integer): Boolean of object;

  { Consulted BEFORE the offload hook. Returning True hands the caller an
    OUTBOUND call to drive, and the connection waits until it completes.

    WHY THIS IS NOT TOffloadHook. That one copies work to a POOL THREAD, so N
    workers cap you at N concurrent slow operations - correct for a database
    query, wrong for a proxy where thousands of upstream calls should be in
    flight on one thread. This seam costs no thread at all: the reactor watches
    the outbound socket and calls Step, exactly as it does for an inbound
    connection.

    Additive: an app that makes no outbound calls assigns nothing and pays one
    Assigned test per request. }
  TOutboundHook = function(const ARequest: TRequest;
    out ACall: IOutboundCall): Boolean of object;

  { Consulted before the inline handler. Returning True means "serve this from
    disk": the caller opens APath, writes the headers with the file's size as
    Content-Length, and streams the body with sendfile - so the file never
    enters process memory. AStatus/AContentType are the header values to send.

    Distinct from TOffloadHook on purpose: offloading COPIES work to a thread,
    whereas this never reads the file at all. For static assets that is strictly
    better when the bytes are wanted verbatim. }
  TFileHook = function(const ARequest: TRequest; out APath: string;
    out AStatus: Word; out AContentType: string): Boolean of object;

  { A connection opened or closed. }
  TConnEvent = procedure(AOpen: Boolean) of object;

  { ONE connection closed, naming ITS SLOT.

    TConnEvent cannot do this job: it carries only "open or closed", and an app
    that tracks per-slot state - the cache fill gate's waiter registry, which
    must drop a closed connection's waiter or resume a recycled slot - needs to
    know WHICH slot went away. Additive: nil costs one Assigned test per close. }
  TConnSlotEvent = procedure(ASlot: Integer) of object;


{ An RAII guard that disposes a scope when it leaves scope.

  Management operators are an FPC feature that genuinely works (verified): the
  finalizer runs automatically at block exit. This is the ONE place they are safe
  here - the guard is held only as a local, never assigned, never FillChar'd,
  never Moved, and never put in an array. Those four things are exactly what
  break a managed record (see docs/guidelines/fpc-gotchas.md), and this type
  cannot be subjected to any of them.

  The payoff: no code path can forget to dispose it. with explicit try/finally,
  a new early return is one `Exit` away from leaking the scope. }
  TScopeGuard = record
  private
    FScope: TServiceScope;
  public
    class operator Initialize(var G: TScopeGuard);
    class operator Finalize(var G: TScopeGuard);
    procedure Arm(AScope: TServiceScope);
  end;

implementation

function TRequestContext.Resolve(const AId: string): TService;
begin
  if Scope = nil then
    raise EServiceNotRegistered.CreateFmt(
      'TRequestContext: no service scope is installed for this request, so ' +
      '"%s" cannot be resolved. Wire a TServiceContainer into the reactor.',
      [AId]);
  Result := Scope.Resolve(AId);
end;

function TRequestContext.HasParam(const AName: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to Params.Count - 1 do
    if SliceEq(Params.Items[I].Name, AName) then
      Exit(True);
end;

function TRequestContext.ParamText(const AName: string): string;
var
  I: Integer;
begin
  for I := 0 to Params.Count - 1 do
    if SliceEq(Params.Items[I].Name, AName) then
      Exit(SliceText(Params.Items[I].Value));
  Result := '';
end;

class operator TScopeGuard.Initialize(var G: TScopeGuard);
begin
  G.FScope := nil;
end;

class operator TScopeGuard.Finalize(var G: TScopeGuard);
begin
  if G.FScope <> nil then
    G.FScope.Dispose;
  G.FScope := nil;
end;

procedure TScopeGuard.Arm(AScope: TServiceScope);
begin
  FScope := AScope;
end;

end.
