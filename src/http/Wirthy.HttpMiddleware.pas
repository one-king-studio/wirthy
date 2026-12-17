unit Wirthy.HttpMiddleware;
{ An ordered chain around a handler, each link able to short-circuit.

  WHY A CHAIN AND NOT LIFECYCLE OPERATORS. `TSubject<TRequestStage>` in
  `HttpLifecycle.pas` is hot and already wired, and it is the wrong tool here for
  one decisive reason: an observer cannot short-circuit. A stage subscriber is
  told what happened; middleware decides whether the handler runs at all. Auth is
  the canonical case - it must answer 401 INSTEAD of the handler, not after it.
  The two compose rather than compete: middleware runs inside rsHandling, and the
  lifecycle still publishes stages for metrics.

  WHY BUILD AT BOOT. FPC has no closure syntax, so a link's "next" is a method
  reference. Chaining N links means closing over N bound references; doing that
  per request would allocate per link per request. Build assembles the whole
  chain ONCE and returns the outermost callable, so a request costs a sequence of
  calls and nothing else.

  THE EMPTY CASE IS THE DEFAULT CASE. With no links, Build returns the terminal
  reference UNCHANGED - same code pointer, same data pointer. A wrapper that
  merely behaved the same would still allocate and still add a call; identity is
  what makes "middleware costs nothing when unused" true rather than nearly
  true. `TestMiddleware.AnEmptyChainReturnsTheTerminalUnchanged` asserts the
  pointers, not the behaviour. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpContext;

type
  { The next link. Calling it runs the rest of the chain and eventually the
    terminal handler. NOT calling it short-circuits.

    A method reference rather than a plain procedure so a link can carry bound
    state without a global. }
  TNextLink = function(const ARequest: TRequest;
    var AResponse: TResponse; const ACtx: TRequestContext): Boolean of object;

  { One middleware. TNextLink plus a `Next` parameter - which is what lets the
    chain be assembled by closing over the next link.

    Structurally, the terminal of a chain is a TNextLink, and TRouteAction has
    the same call shape, so a route needs only a thin adapter at the reactor
    boundary (src/http may not know the reactor exists). }
  TMiddleware = function(const ARequest: TRequest;
    var AResponse: TResponse; const ACtx: TRequestContext;
    const ANext: TNextLink): Boolean of object;

  { A link in the built chain. Holds the middleware and what comes after it.

    A small class rather than a record array because the assembled chain is a
    linked structure the compiler can follow with one method call per hop; a
    parallel-array representation would need an index passed through every call
    signature and would be slower for no gain. }
  TMiddlewareLink = class
  private
    FMiddleware: TMiddleware;
    FNext: TNextLink;
  public
    constructor Create(const AMiddleware: TMiddleware; const ANext: TNextLink);
    { The bound entry point: matches TNextLink so the chain nests. }
    function Invoke(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
  end;

  TMiddlewareChain = class
  private
    FLinks: array of TMiddleware;
    FCount: Integer;
    { Objects created by Build. Owned HERE so a caller never has to free them,
      and so a second Build does not leak the first chain. }
    FBuilt: array of TMiddlewareLink;
  public
    constructor Create;
    destructor Destroy; override;
    { Append a link. Registration order is execution order, outermost first. }
    procedure Add(const AMiddleware: TMiddleware);
    { Wrap ATerminal in the registered links and return the outermost callable.
      With no links this returns ATerminal UNCHANGED.

      Rebuilds from scratch on each call and frees the previous build, so it is
      safe to call twice - a test or a reconfigure does not leak. }
    function Build(const ATerminal: TNextLink): TNextLink;
    function Count: Integer;
  end;

implementation

constructor TMiddlewareLink.Create(const AMiddleware: TMiddleware;
  const ANext: TNextLink);
begin
  inherited Create;
  FMiddleware := AMiddleware;
  FNext := ANext;
end;

function TMiddlewareLink.Invoke(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  Result := FMiddleware(ARequest, AResponse, ACtx, FNext);
end;

constructor TMiddlewareChain.Create;
begin
  inherited Create;
  FCount := 0;
  SetLength(FLinks, 0);
  SetLength(FBuilt, 0);
end;

destructor TMiddlewareChain.Destroy;
var
  I: Integer;
begin
  for I := 0 to High(FBuilt) do
    FBuilt[I].Free;
  FBuilt := nil;
  FLinks := nil;
  inherited Destroy;
end;

procedure TMiddlewareChain.Add(const AMiddleware: TMiddleware);
begin
  { A nil link is a crash at request time - calling address 0 - so it is refused
    where the mistake can still be seen, at registration. }
  if not Assigned(AMiddleware) then
    raise Exception.Create('TMiddlewareChain: cannot add a nil middleware');
  SetLength(FLinks, FCount + 1);
  FLinks[FCount] := AMiddleware;
  Inc(FCount);
end;

function TMiddlewareChain.Count: Integer;
begin
  Result := FCount;
end;

function TMiddlewareChain.Build(const ATerminal: TNextLink): TNextLink;
var
  I: Integer;
  Call: TNextLink;
  Link: TMiddlewareLink;
begin
  if not Assigned(ATerminal) then
    raise Exception.Create('TMiddlewareChain: a terminal is required');

  { Free the previous build. Without this a second Build leaks every link, and
    Build is called from Listen, which a test may call more than once. }
  for I := 0 to High(FBuilt) do
    FBuilt[I].Free;
  SetLength(FBuilt, 0);

  { Wrap from the INSIDE OUT: the last-registered link is wrapped first, so the
    first-registered ends up outermost and therefore runs first. }
  Call := ATerminal;
  SetLength(FBuilt, FCount);
  for I := FCount - 1 downto 0 do
  begin
    Link := TMiddlewareLink.Create(FLinks[I], Call);
    FBuilt[I] := Link;
    Call := Link.Invoke;
  end;

  { With no links Call is still ATerminal - the same reference, not a copy.
    That identity is the no-middleware fast path. }
  Result := Call;
end;

end.
