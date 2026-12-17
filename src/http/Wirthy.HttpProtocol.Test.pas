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
  Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpRouter, Wirthy.HttpContext, Wirthy.HttpProtocol;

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
  end;

implementation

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

initialization
  RegisterTest(THttpProtocolTest);

end.
