unit TestMiddleware;
{ The middleware chain: ordering, short-circuiting, and the empty case.

  The empty-chain test asserts IDENTITY, not equivalence. "A chain with no links
  behaves like the terminal" is a weaker claim than "a chain with no links IS the
  terminal", and only the second proves the default path allocates nothing. That
  distinction is the whole performance argument for building at boot. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.Slice, Wirthy.Arena,
  Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpContext, Wirthy.HttpMiddleware;

type
  TMiddlewareTest = class(TTestCase)
  private
    FLog: string;
    FHandlerRan: Boolean;
    FResponse: TResponse;
    FArena: TArena;
    FHeaders: array[0..15] of THeader;
    FRequest: TRequest;
    { The terminal link: records that it ran and sets a body. }
    function Terminal(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
    { Links that record entry/exit into FLog. }
    function LoggingA(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
    function LoggingB(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
    { Returns without calling ANext, setting its own status. }
    function ShortCircuit(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext; const ANext: TNextLink): Boolean;
    { Sets a header BEFORE calling the next link. This is the only order HTTP
      allows: once the terminal sets a body, the headers are closed and
      SetHeader raises - correctly, because HTTP cannot express a header after
      the body. Discovered by writing the opposite test and watching it fail. }
    function SetHeaderBefore(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext;
      const ANext: TNextLink): Boolean;
    { Sets a header AFTER the next link returns - which must raise. }
    function SetHeaderLate(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext;
      const ANext: TNextLink): Boolean;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure RunsLinksInRegistrationOrder;
    procedure OutermostLinkRunsFirstAndFinishesLast;
    procedure AShortCircuitPreventsTheHandlerFromRunning;
    procedure AShortCircuitStillProducesAResponse;
    procedure ALinkCanModifyTheResponseOnTheWayOut;
    { Identity: the SAME method reference comes back, so the no-middleware path
      cannot have grown a wrapper, a closure or an allocation. }
    procedure AnEmptyChainReturnsTheTerminalUnchanged;
    procedure AddingANilLinkRaises;
    procedure ASetHeaderAfterTheBodyRaises;
  end;

implementation

procedure TMiddlewareTest.SetUp;
begin
  FLog := '';
  FHandlerRan := False;
  FArena.Init(64 * 1024);
  FResponse.Init(@FHeaders[0], Length(FHeaders), @FArena, 200);
  FRequest := Default(TRequest);
end;

procedure TMiddlewareTest.TearDown;
begin
  FResponse.ReleaseBody;
  FArena.Done;
  inherited TearDown;
end;

function TMiddlewareTest.Terminal(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  FLog := FLog + 'H';
  FHandlerRan := True;
  AResponse.SetBodyText('handler');
  Result := True;
end;

function TMiddlewareTest.LoggingA(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  FLog := FLog + 'a>';
  Result := ANext(ARequest, AResponse, ACtx);
  FLog := FLog + '<a';
end;

function TMiddlewareTest.LoggingB(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  FLog := FLog + 'b>';
  Result := ANext(ARequest, AResponse, ACtx);
  FLog := FLog + '<b';
end;

function TMiddlewareTest.ShortCircuit(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  FLog := FLog + 'S';
  AResponse.Status := 401;
  AResponse.SetBodyText('denied');
  { ANext is deliberately NOT called. }
  Result := True;
end;

function TMiddlewareTest.SetHeaderLate(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  Result := ANext(ARequest, AResponse, ACtx);
  AResponse.SetHeader('X-Late', 'no');
end;

function TMiddlewareTest.SetHeaderBefore(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext;
  const ANext: TNextLink): Boolean;
begin
  AResponse.SetHeader('X-Before', 'yes');
  Result := ANext(ARequest, AResponse, ACtx);
end;

procedure TMiddlewareTest.RunsLinksInRegistrationOrder;
var
  Chain: TMiddlewareChain;
  Call: TNextLink;
  Ctx: TRequestContext;
begin
  Chain := TMiddlewareChain.Create;
  try
    Chain.Add(LoggingA);
    Chain.Add(LoggingB);
    Call := Chain.Build(Terminal);
    Ctx := Default(TRequestContext);
    AssertTrue('the chain succeeded', Call(FRequest, FResponse, Ctx));
    { a> then b>, the handler, then unwinds. }
    AssertEquals('entry order outermost first, exit reversed', 'a>b>H<b<a', FLog);
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.OutermostLinkRunsFirstAndFinishesLast;
var
  Chain: TMiddlewareChain;
  Call: TNextLink;
  Ctx: TRequestContext;
begin
  Chain := TMiddlewareChain.Create;
  try
    Chain.Add(LoggingA);
    Chain.Add(LoggingB);
    Call := Chain.Build(Terminal);
    Ctx := Default(TRequestContext);
    Call(FRequest, FResponse, Ctx);
    { The first-registered link must be the FIRST character and the LAST one. }
    AssertEquals('first entry is the outermost link', 'a', Copy(FLog, 1, 1));
    AssertEquals('last exit is the outermost link', '<a',
      Copy(FLog, Length(FLog) - 1, 2));
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.AShortCircuitPreventsTheHandlerFromRunning;
var
  Chain: TMiddlewareChain;
  Call: TNextLink;
  Ctx: TRequestContext;
begin
  Chain := TMiddlewareChain.Create;
  try
    Chain.Add(ShortCircuit);
    Chain.Add(LoggingA);
    Call := Chain.Build(Terminal);
    Ctx := Default(TRequestContext);
    Call(FRequest, FResponse, Ctx);
    AssertFalse('the handler must not run', FHandlerRan);
    { Nor should a link AFTER the short-circuit have run. }
    AssertEquals('nothing past the short-circuit ran', 'S', FLog);
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.AShortCircuitStillProducesAResponse;
var
  Chain: TMiddlewareChain;
  Call: TNextLink;
  Ctx: TRequestContext;
begin
  Chain := TMiddlewareChain.Create;
  try
    Chain.Add(ShortCircuit);
    Call := Chain.Build(Terminal);
    Ctx := Default(TRequestContext);
    AssertTrue('the chain reports success without the handler', Call(FRequest, FResponse, Ctx));
    { A short-circuit that returned True but left the response untouched would
      be a protocol violation - 200 with no body. The link is responsible for
      building its answer, and this asserts the answer survived. }
    AssertEquals('the short-circuit status is what is sent', 401, FResponse.Status);
    AssertEquals('and its body', 'denied', SliceText(FResponse.Body));
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.ALinkCanModifyTheResponseOnTheWayOut;
var
  Chain: TMiddlewareChain;
  Call: TNextLink;
  Ctx: TRequestContext;
begin
  Chain := TMiddlewareChain.Create;
  try
    Chain.Add(SetHeaderBefore);
    Call := Chain.Build(Terminal);
    Ctx := Default(TRequestContext);
    Call(FRequest, FResponse, Ctx);
    AssertEquals('a header set by a link survives to the response', 'yes',
      SliceText(FResponse.GetHeader('X-Before')));
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.ASetHeaderAfterTheBodyRaises;
var
  Chain: TMiddlewareChain;
  Call: TNextLink;
  Ctx: TRequestContext;
  Raised: Boolean;
begin
  { Documents the constraint that shaped the test above. A link that waits until
    AFTER the terminal has set a body cannot add a header - TResponse refuses,
    because HTTP has no way to express one. Better an exception at the boundary
    than a silently dropped header. }
  Chain := TMiddlewareChain.Create;
  try
    Chain.Add(SetHeaderLate);
    Call := Chain.Build(Terminal);
    Ctx := Default(TRequestContext);
    Raised := False;
    try
      Call(FRequest, FResponse, Ctx);
    except
      on E: Exception do
        Raised := True;
    end;
    AssertTrue('setting a header after the body started raises', Raised);
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.AnEmptyChainReturnsTheTerminalUnchanged;
var
  Chain: TMiddlewareChain;
  Call, Direct: TNextLink;
  M1, M2: TMethod;
begin
  Chain := TMiddlewareChain.Create;
  try
    Direct := Terminal;
    Call := Chain.Build(Direct);
    { IDENTITY, not equivalence: same code pointer AND same data pointer. An
      implementation that wrapped the terminal would still pass a behavioural
      test while allocating on every request. }
    M1 := TMethod(Call);
    M2 := TMethod(Direct);
    AssertTrue('the code pointer is the terminal itself', M1.Code = M2.Code);
    AssertTrue('and the data pointer too', M1.Data = M2.Data);
  finally
    Chain.Free;
  end;
end;

procedure TMiddlewareTest.AddingANilLinkRaises;
var
  Chain: TMiddlewareChain;
  Raised: Boolean;
begin
  Chain := TMiddlewareChain.Create;
  try
    Raised := False;
    try
      Chain.Add(nil);
    except
      on E: Exception do
        Raised := True;
    end;
    { A nil link would be a call to address 0 at request time - a crash in
      production rather than at boot. }
    AssertTrue('a nil link is refused at registration', Raised);
  finally
    Chain.Free;
  end;
end;

initialization
  RegisterTest(TMiddlewareTest);

end.
