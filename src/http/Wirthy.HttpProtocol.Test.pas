unit Wirthy.HttpProtocol.Test;
{ The HTTP adapter, driven with BYTES rather than sockets.

  This is the point of the seam: a protocol is testable by feeding it a buffer
  and asserting the action and output. No listener, no thread, no reactor. If
  any test here needed a socket, `IConnectionProtocol` would have failed its
  purpose.

  The split-across-reads and pipelining cases are the ones that matter, because
  those are what a real connection does and what a naive adapter gets wrong: it
  parses once and drops the remainder, or assumes one read is one request. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.Slice, Wirthy.NetProtocol,
  Wirthy.NetOutbound,
  Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpRouter, Wirthy.HttpContext, Wirthy.HttpProtocol,
  Wirthy.HttpDispatch, Wirthy.HttpRequestState;

type
  { Answers 200 with a fixed body, echoing the path so a test can tell WHICH
    request was served - which is what makes pipelining assertable. }
  TProtocolProbe = class
  public
    Calls: Integer;
    LastPath: string;
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
  end;

  { A ROUTE ACTION, distinct from the protocol handler, so a test can tell which
    of the cascade's branches answered. That distinction is the point of the
    routed test: before Phase 2 the route table existed only on the built-in
    path, so a protocol-path server answered 404 for every route. }
  TRouteProbe = class
  public
    Hits: Integer;
    LastPath: string;
    function Serve(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
  end;

  { A streaming handler: `Pipe` with no length makes the response chunked.
    Emits AChunks chunks of 5 bytes each, so the test can assert the framing
    byte-for-byte without depending on timing or buffer sizes. }
  TStreamProbe = class
  private
    FLeft: Integer;
  public
    constructor Create(AChunks: Integer);
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
  end;

  { A PRODUCER THAT HAS NOTHING YET: returns bsNotReady AStalls times, then one
    chunk and done. This is the shape a body whose next chunk comes from a
    database or a worker has - and the shape the seam could not express before
    the stall probe: TakeOutput returned an empty slice and the connection sat
    waiting for a readable event that never comes. }
  TStallProbe = class
  private
    FStalls: Integer;
    Served: Boolean;
  public
    constructor Create(AStalls: Integer);
    property StallCount: Integer read FStalls;
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
  end;

  { A HOST whose only job is to hold the answer the reactor would have stowed:
    the park-await seam's TakeParked half, with no core and no sockets. }
  TParkHostStub = class(TInterfacedObject, IProtocolHost)
  public
    Status: Word;
    Body: string;
    HasResult: Boolean;
    Parked: Integer;
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
    { What TReactor.ResolveParked does in a real server: stow, then resume. }
    procedure Stow(AStatus: Word; const ABody: string);
  end;

  { A HANDLER THAT HAS NOT ANSWERED YET: it sets Await and returns. It also
    records the slot it was given, which is what a cache-aside handler needs in
    order to name itself back to the reactor. }
  TAwaitProbe = class
  public
    Calls: Integer;
    LastSlot: Integer;
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    function HandleCtx(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
  end;

  THttpProtocolTest = class(TTestCase)
  private
    FProbe: TProtocolProbe;
    FProto: THttpProtocol;
    function Limits: TParseLimits;
    { Feed a string and return the action. }
    function Feed(const ABytes: AnsiString): TProtocolAction;
    function OutputText: AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    { A partial request asks for more rather than rejecting: poIncomplete is a
      different outcome from poRejected, and conflating them would answer a
      truncated request with a 400. }
    procedure APartialRequestAsksForMore;
    { A whole request is answered, and the action says the output is ready. }
    procedure AWholeRequestIsAnswered;
    { The body that comes back is the handler's, framed with Content-Length. }
    procedure TheResponseCarriesTheHandlersBody;
    { A request split across TWO reads is answered once, not rejected and not
      answered twice. This is the common real case and the easiest to get
      wrong. }
    procedure ARequestSplitAcrossReadsIsAnswered;
    { TWO pipelined requests in one buffer: the first is answered and the
      remainder SURVIVES for the next call. Dropping it would silently lose a
      request the client believes was sent. }
    procedure APipelinedSecondRequestSurvives;
    { Connection: close makes the adapter report paClose, so the reactor knows
      to shut the connection after flushing. }
    procedure ConnectionCloseReportsClose;
    { A malformed request is answered with an error status rather than dropped
      or silently swallowed. }
    procedure AMalformedRequestIsAnsweredWithAnError;
    { Output is taken once; a second take is empty, so the reactor cannot flush
      the same bytes twice. }
    procedure OutputIsTakenOnce;
    { OnData before the previous output was taken reports paRespond instead of
      parsing again - two responses must not interleave. }
    procedure DataBeforeFlushDoesNotParseAgain;
    { A ROUTED route answers on the protocol path. This is the failure the
      phase exists to prevent: routing existed only on the built-in path, so a
      protocol-path server silently 404'd every route. The action increments its
      own counter and the handler's is ALSO asserted, so the test can tell the
      route answered rather than the fallback. }
    procedure ARoutedRouteAnswersOnTheProtocolPath;
    { A streaming body arrives, chunked. This replaces the 501 that used to be
      the honest answer: the adapter now pulls the producer itself. }
    procedure AStreamingBodyArrivesChunked;
    { A closed protocol stops answering. }
    procedure OnClosedStopsServing;
    { HTTP is not long-lived by protocol: it is request/response, so the
      reactor applies the short idle policy. }
    procedure HttpIsNotLongLived;
    { The adapter never upgrades, and says so with nil. }
    procedure HttpNeverUpgrades;
    { An empty slice is legal: the reactor drains buffered data with no new
      bytes. }
    procedure EmptyInputIsLegal;
    { PARK-AWAIT: a handler that sets Await has not answered, so the protocol
      parks the connection (paPark) and sends NOTHING - the answer arrives by a
      later OnResume. This is what a cache-aside route needs. }
    procedure AHandlerThatAwaitsParksAndSendsNothing;
    { The answer the host stowed is serialised on resume, framed by the ONE
      serialiser: status line, Content-Length, body, all the handler never set. }
    procedure OnResumeSerialisesTheStowedAnswer;
    { A resumed request keeps the connection: the response is framed keep-alive
      when the request was, so a parked request is not the end of the socket. }
    procedure AResumedKeepAliveRequestAnswersAndStaysOpen;
    { THE SLOT the dispatcher served on reaches the handler through
      TRequestContext - what a cache-aside handler needs to name itself back. }
    procedure TheContextCarriesTheDispatchingSlot;
    { A response record REUSED for a second request must not carry the first
      one's await: an ordinary handler after an awaiting one still answers
      inline. }
    procedure AnOrdinaryRequestAfterAnAwaitingOneStillAnswersInline;
    { A handler that sets a BODY and then Await has contradicted itself. The
      body wins and the response is serialised - not parked, which would drop
      those bytes in silence (SPEC decision 8). }
    procedure AnAwaitWithABodyAlreadySetIsAnsweredNotParked;
    { A PARKED ROUTE THAT DECLARED ITS TYPE KEEPS IT. The resume path used the
      plain-text framing helper, so a JSON cache-aside route (the /pg route)
      answered application/json on a cache HIT and text/plain on the parked
      MISS - the same body, two content types, depending on the cache. }
    procedure AnAwaitedResponseKeepsItsContentType;
    { STREAMING STALL: a producer that reports bsNotReady has nothing to send
      and no wake path - so TakeOutput comes back EMPTY and the connection used
      to sit waiting for a readable event that never comes (the client is
      waiting for the body, not sending). The protocol now SAYS so, and the
      reactor parks the slot instead. }
    procedure AStallingProducerReportsTheStall;
    { The stall clears on resume, so the next pull gets the chunk - without it a
      single bsNotReady would park the connection for ever. }
    procedure TheStallClearsAndTheNextPullSendsTheChunk;
    { A producer that never stalls reports nothing, so an ordinary stream is
      untouched by the probe. }
    procedure AReadyProducerNeverReportsAStall;
  end;

implementation

{ --- the park-await host stub ---------------------------------------------- }

function TParkHostStub.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
begin
  Inc(Parked);
  Result := True;
end;

function TParkHostStub.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  Result := False;
end;

function TParkHostStub.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := Status;
  ABody := Body;
  Result := HasResult;
end;

procedure TParkHostStub.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
  { The counters are the reactor's business; nothing to do here. }
end;

procedure TParkHostStub.NoteHandlerFailure;
begin
end;

procedure TParkHostStub.Stow(AStatus: Word; const ABody: string);
begin
  Status := AStatus;
  Body := ABody;
  HasResult := True;
end;

{ --- the awaiting probe ---------------------------------------------------- }

function TAwaitProbe.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
begin
  Inc(Calls);
  if SliceEq(ARequest.Path, '/plain') then
  begin
    { AN ORDINARY ROUTE on the same protocol: answers inline, so a test can
      prove a previous request's Await did not leak into this one. }
    AResponse.Status := Status200OK;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('plain');
    Exit(True);
  end;
  if SliceEq(ARequest.Path, '/await-body') then
  begin
    { A HANDLER THAT CONTRADICTS ITSELF: it sets a body and then asks to be
      parked. The body wins - the response is serialised - rather than those
      bytes vanishing into a park nobody can see (SPEC decision 8). }
    AResponse.Status := Status200OK;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('I already answered');
    AResponse.Await := True;
    Exit(True);
  end;
  if SliceEq(ARequest.Path, '/await-json') then
  begin
    { A PARKED ROUTE THAT DECLARED ITS TYPE, which is what a JSON cache-aside
      handler does (the /pg route): it sets Content-Type before Await and the
      resumed answer must keep it. The status the handler set is NOT carried -
      SPEC decision 8 says the answer is the resume's status and body only -
      but the TYPE is a framing decision the handler already made. }
    AResponse.Status := Status200OK;
    AResponse.SetHeader('Content-Type', 'application/json');
    AResponse.Await := True;
    Exit(True);
  end;
  { NOT YET: no status, no body - the answer comes from the resume. }
  AResponse.Await := True;
  Result := True;
end;

function TAwaitProbe.HandleCtx(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  Inc(Calls);
  { THE SLOT THE DISPATCHER SERVED THIS REQUEST ON, which is what a
    cache-aside handler names back to ResolveParked. }
  LastSlot := ACtx.Slot;
  AResponse.Await := True;
  Result := True;
end;

function TProtocolProbe.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
begin
  Inc(Calls);
  LastPath := SliceText(ARequest.Path);
  AResponse.Status := Status200OK;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('path=' + LastPath);
  Result := True;
end;

function TRouteProbe.Serve(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  Inc(Hits);
  LastPath := SliceText(ARequest.Path);
  AResponse.Status := Status200OK;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('routed:' + LastPath);
  Result := True;
end;

constructor TStreamProbe.Create(AChunks: Integer);
begin
  inherited Create;
  FLeft := AChunks;
end;

function TStreamProbe.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
begin
  AResponse.Status := Status200OK;
  AResponse.SetHeader('Content-Type', 'text/plain');
  { NO length: this is the genuinely unbounded case, so the wire format is
    chunked and the protocol must frame each chunk itself. }
  AResponse.Pipe(Produce);
  Result := True;
end;

function TStreamProbe.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N, I: Integer;
begin
  AWritten := 0;
  if FLeft <= 0 then
    Exit(bsDone);
  N := 5;
  if N > AMax then
    N := AMax;
  for I := 0 to N - 1 do
    ABuf[I] := Ord('x');
  AWritten := N;
  Dec(FLeft);
  if FLeft > 0 then
    Result := bsMore
  else
    Result := bsDone;
end;

{ --- the stalling producer ------------------------------------------------ }

constructor TStallProbe.Create(AStalls: Integer);
begin
  inherited Create;
  FStalls := AStalls;
  Served := False;
end;

function TStallProbe.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
begin
  AResponse.Status := Status200OK;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.Pipe(Produce);
  Result := True;
end;

function TStallProbe.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N: Integer;
begin
  AWritten := 0;
  { NOT YET - and there is nothing to send. Each call burns one stall. }
  if FStalls > 0 then
  begin
    Dec(FStalls);
    Exit(bsNotReady);
  end;
  if Served then
    Exit(bsDone);
  Served := True;
  N := 5;
  if N > AMax then
    N := AMax;
  FillChar(ABuf^, N, Ord('s'));
  AWritten := N;
  Result := bsDone;
end;

procedure THttpProtocolTest.SetUp;
begin
  FProbe := TProtocolProbe.Create;
  FProto := THttpProtocol.Create(Limits, FProbe.Handle);
end;

procedure THttpProtocolTest.TearDown;
begin
  { Free, NOT `:= nil`. THttpProtocol is a TInterfacedObject, but FProto is a
    CLASS reference: its RefCount is 0, so nothing releases it automatically and
    assigning nil leaks the object and its 64 KiB arena. The leak gate caught
    this - the functional tests could not. }
  FreeAndNil(FProto);
  FreeAndNil(FProbe);
  inherited TearDown;
end;

function THttpProtocolTest.Limits: TParseLimits;
begin
  Result := DefaultParseLimits;
end;

function THttpProtocolTest.Feed(const ABytes: AnsiString): TProtocolAction;
var
  S: TSlice;
begin
  S := SliceOf(PAnsiChar(ABytes), PtrUInt(Length(ABytes)));
  Result := FProto.OnData(S);
end;

function THttpProtocolTest.OutputText: AnsiString;
var
  S: TSlice;
begin
  S := FProto.TakeOutput;
  Result := '';
  if S.Len > 0 then
    SetString(Result, PAnsiChar(S.P), S.Len);
end;

procedure THttpProtocolTest.APartialRequestAsksForMore;
begin
  AssertTrue('a partial request asks for more',
    Feed('GET /hea') = paContinue);
  AssertEquals('and nothing was answered', 0, FProbe.Calls);
  AssertEquals('and nothing was produced', 0, Length(OutputText));
end;

procedure THttpProtocolTest.AWholeRequestIsAnswered;
begin
  AssertTrue('a whole request is answered',
    Feed('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
  AssertEquals('the handler ran once', 1, FProbe.Calls);
end;

procedure THttpProtocolTest.TheResponseCarriesTheHandlersBody;
var
  Out: AnsiString;
begin
  Feed('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  Out := OutputText;
  AssertTrue('a status line: ' + Copy(Out, 1, 40), Pos('HTTP/1.1 200', Out) = 1);
  AssertTrue('a Content-Length', Pos('Content-Length: ', Out) > 0);
  AssertTrue('and the handler''s body', Pos('path=/health', Out) > 0);
end;

procedure THttpProtocolTest.ARequestSplitAcrossReadsIsAnswered;
begin
  { The first read ends mid-header. A naive adapter rejects here; a correct one
    waits. }
  AssertTrue('first half asks for more',
    Feed('GET /split HTTP/1.1'#13#10'Ho') = paContinue);
  AssertEquals('nothing answered yet', 0, FProbe.Calls);
  AssertTrue('second half completes it',
    Feed('st: t'#13#10#13#10) = paRespond);
  AssertEquals('answered exactly once', 1, FProbe.Calls);
  AssertEquals('and it was the right request', '/split', FProbe.LastPath);
end;

procedure THttpProtocolTest.APipelinedSecondRequestSurvives;
begin
  { Two complete requests in one buffer. The adapter answers the first and must
    keep the rest. }
  AssertTrue('the first is answered',
    Feed('GET /one HTTP/1.1'#13#10'Host: t'#13#10#13#10'GET /two HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
  AssertEquals('exactly one request served so far', 1, FProto.RequestsServed);
  AssertEquals('and it was the first', '/one', FProbe.LastPath);
  OutputText;

  { The retained bytes must produce the SECOND request on the next call. An
    adapter that dropped the remainder would stall here forever. }
  AssertTrue('the second is answered from the retained bytes',
    Feed('') = paRespond);
  AssertEquals('two requests served', 2, FProto.RequestsServed);
  AssertEquals('and it was the second', '/two', FProbe.LastPath);
end;

procedure THttpProtocolTest.ConnectionCloseReportsClose;
begin
  AssertTrue('Connection: close reports paClose',
    Feed('GET /bye HTTP/1.1'#13#10'Host: t'#13#10'Connection: close'#13#10#13#10) = paClose);
  AssertEquals('but it was still answered', 1, FProbe.Calls);
  AssertTrue('and the output says close',
    Pos('Connection: close', OutputText) > 0);
end;

procedure THttpProtocolTest.AMalformedRequestIsAnsweredWithAnError;
var
  Out: AnsiString;
  Act: TProtocolAction;
begin
  { No Host on an HTTP/1.1 request is rejected by the parser (RFC 7230 5.4),
    and the adapter must ANSWER that rather than drop the connection. }
  Act := Feed('GET /x HTTP/1.1'#13#10#13#10);
  AssertTrue('the malformed request closes', Act = paClose);
  AssertEquals('the handler never ran', 0, FProbe.Calls);
  Out := OutputText;
  AssertTrue('an error status was sent: ' + Copy(Out, 1, 40),
    Pos('HTTP/1.1 400', Out) = 1);
end;

procedure THttpProtocolTest.OutputIsTakenOnce;
begin
  Feed('GET /health HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertTrue('the first take has bytes', Length(OutputText) > 0);
  AssertEquals('the second take is empty', 0, Length(OutputText));
end;

procedure THttpProtocolTest.DataBeforeFlushDoesNotParseAgain;
begin
  Feed('GET /one HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  { Output is still pending. A second request arriving now must NOT be parsed:
    two responses in one buffer would interleave. }
  AssertTrue('the adapter asks to flush first',
    Feed('GET /two HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
  AssertEquals('and only one request was served', 1, FProto.RequestsServed);
end;

procedure THttpProtocolTest.ARoutedRouteAnswersOnTheProtocolPath;
var
  Router: TRouter;
  Routes: TRouteProbe;
  Out: AnsiString;
begin
  { BEFORE THIS FEATURE the router existed only on the reactor's built-in
    byte path, so a connection driven by THttpProtocol saw a 404 for every
    route. Asserting the route's OWN counter (not the handler's) is what makes
    this test able to fail: a handler that always answers would pass a
    weaker version of it. }
  Routes := TRouteProbe.Create;
  Router := TRouter.Create;
  try
    Router.Get('/routed', Routes.Serve);
    Router.Compile;
    FreeAndNil(FProto);
    { No handler: if the route did not answer, nothing else could - so a 404 or
      500 here is the failure, not a fallback that happens to look right. }
    FProto := THttpProtocol.Create(Limits, nil);
    FProto.Dispatcher.Router := Router;

    AssertTrue('a routed request answers',
      Feed('GET /routed HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    AssertEquals('the route action ran', 1, Routes.Hits);
    AssertEquals('and it was the right path', '/routed', Routes.LastPath);
    Out := OutputText;
    AssertTrue('a 200 with the route''s body: ' + Copy(Out, 1, 60),
      Pos('HTTP/1.1 200', Out) = 1);
    AssertTrue('the body is the route''s', Pos('routed:/routed', Out) > 0);
  finally
    Router.Free;
    Routes.Free;
  end;
end;

procedure THttpProtocolTest.AStreamingBodyArrivesChunked;
var
  Stream: TStreamProbe;
  Out, All: AnsiString;
  S: TSlice;
  Tries: Integer;
begin
  { The adapter used to answer a producer with a 501. Now it pulls the producer
    itself, one bounded chunk per TakeOutput, exactly as the reactor's write
    path used to. THIS is the gap that would have broken /stream on the
    protocol path. }
  Stream := TStreamProbe.Create(3);
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Stream.Handle);

    AssertTrue('the streaming request answers',
      Feed('GET /stream HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    All := OutputText;
    AssertTrue('chunked framing, not a Content-Length: ' + Copy(All, 1, 120),
      Pos('Transfer-Encoding: chunked', All) > 0);
    AssertTrue('and NO Content-Length', Pos('Content-Length:', All) = 0);

    { Each TakeOutput is one flush cycle in the reactor: pull until the body is
      done. Bounded so a producer that never finishes fails the test instead of
      hanging it. }
    Tries := 0;
    while Tries < 20 do
    begin
      S := FProto.TakeOutput;
      if S.Len = 0 then
        Break;
      SetLength(Out, S.Len);
      Move(S.P^, Out[1], S.Len);
      All := All + Out;
      Inc(Tries);
    end;
    AssertTrue('the terminator arrived: [' + All + ']',
      Pos('0'#13#10#13#10, All) > 0);
    AssertTrue('and the chunks carry the producer''s bytes',
      Pos('5'#13#10'xxxxx'#13#10, All) > 0);
  finally
    Stream.Free;
  end;
end;

procedure THttpProtocolTest.OnClosedStopsServing;
begin
  FProto.OnClosed;
  AssertTrue('a closed protocol reports close', Feed('') = paClose);
  AssertEquals('and runs no handler', 0, FProbe.Calls);
end;

procedure THttpProtocolTest.HttpIsNotLongLived;
begin
  AssertFalse('HTTP is request/response', FProto.IsLongLived);
end;

procedure THttpProtocolTest.HttpNeverUpgrades;
begin
  AssertTrue('this adapter never upgrades', FProto.TakeUpgrade = nil);
end;

procedure THttpProtocolTest.EmptyInputIsLegal;
begin
  { The reactor drains with no new bytes; an adapter that treated that as an
    error would break the drain path. }
  AssertTrue('an empty slice is a legal call', Feed('') = paContinue);
  AssertEquals('and serves nothing', 0, FProto.RequestsServed);
end;

{ --- park-await (docs/features/Cache_Fill/ParkAwait_v1) ------------------- }

procedure THttpProtocolTest.AHandlerThatAwaitsParksAndSendsNothing;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  Out: AnsiString;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Probe.Handle);
    FProto.Host := Host;
    FProto.Slot := 0;

    AssertTrue('an awaiting handler parks the connection',
      Feed('GET /await HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paPark);
    AssertEquals('the handler ran once', 1, Probe.Calls);
    Out := OutputText;
    { NOTHING was sent: a half response would lie about its Content-Length,
      and the answer is the resume's, not the handler's. }
    AssertEquals('and nothing was sent: [' + Out + ']', 0, Length(Out));
  finally
    FProto.Host := nil;
    Probe.Free;
  end;
end;

procedure THttpProtocolTest.OnResumeSerialisesTheStowedAnswer;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  Out: AnsiString;
  Act: TProtocolAction;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Probe.Handle);
    FProto.Host := Host;
    FProto.Slot := 0;

    AssertTrue('parks',
      Feed('GET /await HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paPark);
    OutputText;

    { THE ANSWER, stowed by the reactor (TReactor.ResolveParked) after the
      producer finished - the handler never set a status or a body. }
    Host.Stow(Status200OK, 'filled by the leader'#10);
    Act := FProto.OnResume;
    AssertTrue('the resume answers', Act = paRespond);
    Out := OutputText;
    AssertTrue('a status line: ' + Copy(Out, 1, 60),
      Pos('HTTP/1.1 200', Out) = 1);
    AssertTrue('a Content-Length', Pos('Content-Length: ', Out) > 0);
    AssertTrue('and the stowed body: ' + Copy(Out, 1, 160),
      Pos('filled by the leader', Out) > 0);
  finally
    FProto.Host := nil;
    Probe.Free;
  end;
end;

procedure THttpProtocolTest.AResumedKeepAliveRequestAnswersAndStaysOpen;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  Out: AnsiString;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Probe.Handle);
    FProto.Host := Host;
    FProto.Slot := 0;

    AssertTrue('parks',
      Feed('GET /await HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paPark);
    OutputText;
    Host.Stow(Status200OK, 'ok'#10);
    { A KEEP-ALIVE REQUEST that parked and resumed must NOT close the socket:
      the keep-alive decision was taken before the park and carried through it. }
    AssertTrue('the resumed keep-alive request answers',
      FProto.OnResume = paRespond);
    Out := OutputText;
    AssertTrue('and says keep-alive: ' + Copy(Out, 1, 120),
      Pos('Connection: keep-alive', Out) > 0);
  finally
    FProto.Host := nil;
    Probe.Free;
  end;
end;

procedure THttpProtocolTest.TheContextCarriesTheDispatchingSlot;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  State: TRequestState;
  Disp: THttpDispatcher;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  { A WIDER REQUEST STATE: the protocol's own has ONE slot (it is built for a
    direct drive), and slot 7 must be in range for the dispatcher to publish it.
    Adopted through ApplyDispatch, which is the same path the reactor uses. }
  State := TRequestState.Create(16);
  Disp := THttpDispatcher.Create(nil, State);
  try
    FreeAndNil(FProto);
    { No handler: the CONTEXT handler answers, which is the shape a
      cache-aside route needs - it needs the slot to name itself back. }
    FProto := THttpProtocol.Create(Limits, nil);
    FProto.Host := Host;
    FProto.ApplyDispatch(Disp, State);
    FProto.Dispatcher.ContextHandler := Probe.HandleCtx;
    FProto.Slot := 7;

    AssertTrue('parks',
      Feed('GET /await HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paPark);
    { 7, not 0 - the default would pass even if the dispatcher never set it. }
    AssertEquals('the handler saw the dispatching slot', 7, Probe.LastSlot);
    AssertEquals('the handler ran once', 1, Probe.Calls);
  finally
    FProto.Host := nil;
    Probe.Free;
    { ApplyDispatch sets FOwnDispatch False, so the protocol does not free these
      - the caller that created them does. }
    Disp.Free;
    State.Free;
  end;
end;

procedure THttpProtocolTest.AnOrdinaryRequestAfterAnAwaitingOneStillAnswersInline;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  Out: AnsiString;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Probe.Handle);
    FProto.Host := Host;
    FProto.Slot := 0;

    { ONE protocol, one dispatcher, one response record - so a leaked Await on
      the record would park this plain request forever. }
    AssertTrue('the first request parks',
      Feed('GET /await HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paPark);
    OutputText;
    Host.Stow(Status200OK, 'resumed'#10);
    AssertTrue('its answer arrives on resume', FProto.OnResume = paRespond);
    OutputText;

    AssertTrue('the plain request answers INLINE',
      Feed('GET /plain HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    Out := OutputText;
    AssertTrue('with its own body: ' + Copy(Out, 1, 160),
      Pos('plain', Out) > 0);
  finally
    FProto.Host := nil;
    Probe.Free;
  end;
end;

procedure THttpProtocolTest.AnAwaitWithABodyAlreadySetIsAnsweredNotParked;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  Out: AnsiString;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Probe.Handle);
    FProto.Host := Host;
    FProto.Slot := 0;

    { THE CONTRADICTION: a body was set AND Await was set. The body wins - the
      response is serialised - because parking would drop those bytes in
      silence and answer from the resume instead: a wrong reply nobody could
      diagnose from the outside. }
    AssertTrue('the response is answered, not parked',
      Feed('GET /await-body HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    Out := OutputText;
    AssertTrue('the body the handler set is on the wire: ' + Copy(Out, 1, 160),
      Pos('I already answered', Out) > 0);
  finally
    FProto.Host := nil;
    Probe.Free;
  end;
end;

procedure THttpProtocolTest.AnAwaitedResponseKeepsItsContentType;
var
  Probe: TAwaitProbe;
  Host: TParkHostStub;
  Out: AnsiString;
begin
  Probe := TAwaitProbe.Create;
  Host := TParkHostStub.Create;
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Probe.Handle);
    FProto.Host := Host;
    FProto.Slot := 0;

    { The handler declared application/json before Await - the shape a JSON
      cache-aside route has (the /pg route). }
    AssertTrue('parks',
      Feed('GET /await-json HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paPark);
    OutputText;

    Host.Stow(Status200OK, '[{"id":2}]');
    AssertTrue('the resume answers', FProto.OnResume = paRespond);
    Out := OutputText;
    AssertTrue('the resumed response keeps the handler''s Content-Type: ' +
      Copy(Out, 1, 200),
      Pos('Content-Type: application/json', Out) > 0);
    AssertTrue('and not the plain-text fallback',
      Pos('Content-Type: text/plain', Out) = 0);
  finally
    FProto.Host := nil;
    Probe.Free;
  end;
end;

{ --- the streaming stall -------------------------------------------------- }

procedure THttpProtocolTest.AStallingProducerReportsTheStall;
var
  Stall: TStallProbe;
  Out: AnsiString;
  Probe: IStreamStallProbe;
begin
  Stall := TStallProbe.Create(1);
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Stall.Handle);

    AssertTrue('the streaming request answers',
      Feed('GET /stream HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    Out := OutputText;
    AssertTrue('the head went out with chunked framing: ' + Copy(Out, 1, 120),
      Pos('Transfer-Encoding: chunked', Out) > 0);

    { THE FIRST PULL meets the stall. TakeOutput returns EMPTY - which is the
      only signal it could carry, since it returns a slice and not an action. }
    Out := OutputText;
    AssertEquals('no bytes for a stalled producer', 0, Length(Out));

    { SO THE PROTOCOL SAYS IT OUT LOUD, through the probe the reactor checks. }
    AssertTrue('the protocol implements the probe',
      Supports(FProto, IStreamStallProbe, Probe));
    AssertTrue('and reports the stall', Probe.StreamStalled);
  finally
    { THE INTERFACE OWNS IT ONCE Supports HAS RUN. FProto is a CLASS reference
      with RefCount 0, so the Supports reference is the only one: dropping it
      destroys the protocol, and TearDown's FreeAndNil would then free a
      dangling pointer - which is exactly the AV this comment exists to stop
      the next reader re-introducing. }
    Probe := nil;
    FProto := nil;
    Stall.Free;
  end;
end;

procedure THttpProtocolTest.TheStallClearsAndTheNextPullSendsTheChunk;
var
  Stall: TStallProbe;
  Out, All: AnsiString;
  Probe: IStreamStallProbe;
  S: TSlice;
  Tries: Integer;
begin
  Stall := TStallProbe.Create(1);
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Stall.Handle);
    AssertTrue('the request answers',
      Feed('GET /stream HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    All := OutputText;
    OutputText;   { the empty pull that meets the stall }

    AssertTrue('stalled', Supports(FProto, IStreamStallProbe, Probe) and
      Probe.StreamStalled);

    { THE RESUME: the reactor answers the park. The flag must go down or this
      connection is parked for ever - a single bsNotReady would be fatal. }
    AssertTrue('the resume answers the parked stream',
      FProto.OnResume = paRespond);
    AssertFalse('and the stall is cleared', Probe.StreamStalled);

    { THE NEXT PULL gets the chunk the producer was holding. }
    Tries := 0;
    while Tries < 20 do
    begin
      S := FProto.TakeOutput;
      if S.Len = 0 then
        Break;
      SetLength(Out, S.Len);
      Move(S.P^, Out[1], S.Len);
      All := All + Out;
      Inc(Tries);
    end;
    AssertTrue('the stalled chunk arrived: [' + All + ']',
      Pos('5'#13#10'sssss'#13#10, All) > 0);
  finally
    { See the note in AStallingProducerReportsTheStall: the Supports reference
      is the only one this object has. }
    Probe := nil;
    FProto := nil;
    Stall.Free;
  end;
end;

procedure THttpProtocolTest.AReadyProducerNeverReportsAStall;
var
  Stream: TStreamProbe;
  Probe: IStreamStallProbe;
begin
  { THE PROBE COSTS A READY STREAM NOTHING: a producer that never says
    bsNotReady leaves the flag down, so an ordinary body is unaffected. }
  Stream := TStreamProbe.Create(2);
  try
    FreeAndNil(FProto);
    FProto := THttpProtocol.Create(Limits, Stream.Handle);
    AssertTrue('the request answers',
      Feed('GET /stream HTTP/1.1'#13#10'Host: t'#13#10#13#10) = paRespond);
    OutputText;
    AssertTrue('never stalled', Supports(FProto, IStreamStallProbe, Probe) and
      (not Probe.StreamStalled));
  finally
    { See the note in AStallingProducerReportsTheStall. }
    Probe := nil;
    FProto := nil;
    Stream.Free;
  end;
end;

initialization
  RegisterTest(THttpProtocolTest);

end.
