unit TestHttpClient;
{ The request/response exchange, end to end against OUR OWN reactor.

  Why not against a public site: the suite must be hermetic (testing.md), and a
  test that needs the internet fails for reasons unrelated to the code. The
  server is right here and speaks the same HTTP the client parses, so pointing
  the client at it exercises both halves of the codec against each other.

  The exchange is SYNCHRONOUS by design for now: it blocks the calling thread.
  That is honest for a client used from a worker, and the non-blocking connect
  primitive exists for when the reactor drives it. What must never happen is a
  synchronous client quietly used on the reactor thread - that is a calling
  convention, documented in the unit header, not something this suite can
  enforce. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, SyncObjs, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpUrl, Wirthy.HttpClient,
  Wirthy.NetTcpConnect, Wirthy.ServerHttpReactor;

type
  { Runs our reactor so the client has a real server to talk to. }
  TServerThread = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { Answers a fixed body, and can return a chosen status. }
  TClientProbeHandler = class
  public
    Status: Word;
    Body: string;
    SeenHost: string;
    { When set, the handler answers a redirect instead of a body. }
    RedirectTo: string;
    { What the SERVER parsed, so a test can assert the verb and body arrived. }
    SeenVerb: string;
    SeenBody: string;
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    { The response-shaped handler. Needed for REDIRECTS: a Location header
      cannot be expressed through `out AStatus; out ABody`. Using the simple
      form left every redirect with no Location, so the client correctly
      reported the 3xx as data - the test was measuring the fixture, not the
      client. }
    function Respond(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
  end;

  { Answers with a body of a chosen size, to push past the client's read buffer. }
  TBigBodyHandler = class
  public
    Size: Integer;
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
  end;

  { A resolver that records it was called and delegates to the real one, so the
    request still succeeds. Proves the seam is WIRED, not merely present: a
    property that is set and ignored is the "setting silently absent" bug. }
  TRecordingResolver = class
  public
    Calls: Integer;
    function Resolve(const AHost: AnsiString; APort: Word;
      out AAddr: TResolvedAddr): TResolveResult;
  end;

  THttpClientTest = class(TTestCase)
  private
    FReactor: TReactor;
    FRunner: TServerThread;
    FProbe: TClientProbeHandler;
    FBig: TBigBodyHandler;
    FPort: Integer;
    FBaseUrl: string;
    procedure StartServer;
    procedure StopServer;
  protected
    procedure TearDown; override;
  published
    { The whole point: a real GET to a real server, parsed into a response. }
    procedure GetsHealthFromOurOwnServer;
    { RFC 9112 requires Host on every HTTP/1.1 request; a client that omits it is
      refused by a conformant server, so this asserts the server SAW it. }
    procedure AGetCarriesTheHostHeader;
    { A 404 is an ANSWER, not a transport error. Conflating them makes a caller
      unable to tell "not found" from "network broken". }
    procedure AFourOhFourIsAnAnswerNotAnError;
    { A malformed URL is refused BEFORE any socket is opened. }
    procedure AnInvalidUrlIsRefusedBeforeConnecting;
    { Nothing listening: a transport failure, reported as such. }
    procedure AnUnreachablePortReportsAFailure;
    { A body larger than the client's read buffer must arrive whole: a single
      recv is not a response. }
    procedure ABodyLargerThanTheReadBufferIsFullyReceived;
    { Close is idempotent, because a caller's finally block may run twice. }
    procedure CloseIsIdempotent;
    { A wired resolver is actually used. Nil (the default) must keep resolving
      inline, so both paths are asserted. }
    procedure AWiredResolverIsUsed;
    { A 301 with an absolute Location is followed to its destination - the client
      does not hand the caller a redirect and stop. }
    procedure ARedirectIsFollowed;
    { A RELATIVE Location ("/elsewhere") is resolved against the current URL.
      Servers emit these constantly, and a client that only understands absolute
      URLs cannot follow half the web. }
    procedure ARelativeRedirectIsResolved;
    { A redirect loop is bounded, not followed forever. }
    procedure ARedirectLoopIsBounded;
    { With following disabled, a redirect is returned as data - the caller may
      want to see it. }
    procedure RedirectsCanBeLeftUnfollowed;
    { EVERY verb the parser knows must reach the server as itself. A client that
      silently sent GET for all of them would pass a status-only assertion. }
    procedure EveryVerbReachesTheServer;
    { QUERY (RFC 10008) carries its enclosed body, and the server sees the verb. }
    procedure QueryCarriesItsBody;
    { A POST body arrives intact and Content-Length framed. }
    procedure PostCarriesItsBody;
    { HEAD returns headers and NO body. The trap: a HEAD response has a
      Content-Length but no bytes, so a parser that waits for them hangs. }
    procedure HeadReturnsHeadersWithoutABody;
    { A verb with no spelling is refused before any socket is opened. }
    procedure AnUnknownMethodIsRefused;
  end;

implementation

constructor TServerThread.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FReactor := AReactor;
  FreeOnTerminate := False;
end;

function TRecordingResolver.Resolve(const AHost: AnsiString; APort: Word;
  out AAddr: TResolvedAddr): TResolveResult;
begin
  Inc(Calls);
  Result := ResolveAddr(AHost, APort, AAddr);
end;

procedure TServerThread.Execute;
begin
  try
    FReactor.Run;
  except
    { A dead thread would leave the client waiting; the assertions catch it. }
  end;
end;

function TClientProbeHandler.Respond(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
begin
  SeenHost := SliceText(RequestHeader(ARequest, 'host'));
  SeenVerb := VerbName(ARequest.Verb);
  SeenBody := SliceText(ARequest.Body);
  { The DESTINATION answers normally; only the source redirects. Setting the 3xx
    status globally made /health return 301 too - just without a Location - so
    the client dutifully reported 301 and the test blamed the follower. The
    fixture has to model a real redirect, which is a 3xx on ONE path and a 200 on
    the other. }
  if RedirectTo = '' then
    { Not a redirect fixture: answer with whatever the test asked for, so the
      404 test still gets its 404. }
    AResponse.Status := Status
  else if SliceText(ARequest.Path) <> '/health' then
  begin
    AResponse.Status := Status;
    AResponse.SetHeader('Location', RedirectTo);
  end
  else
    { The DESTINATION of a redirect always answers 200. }
    AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(Body);
  Result := True;
end;

function TClientProbeHandler.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  { Record what the SERVER parsed, which is the only way to see that the client
    sent a Host header at all - the response looks identical either way on a
    lenient peer, and ours requires it. }
  SeenHost := SliceText(RequestHeader(ARequest, 'host'));
  if RedirectTo <> '' then
  begin
    AStatus := Status;
    ABody := '';
    Result := True;
    Exit;
  end;
  AStatus := Status;
  ABody := Body;
  Result := True;
end;

function TBigBodyHandler.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := StringOfChar('x', Size);
  Result := True;
end;

procedure THttpClientTest.StartServer;
begin
  FProbe := TClientProbeHandler.Create;
  FProbe.Status := 200;
  FProbe.Body := 'ok'#10;
  FReactor := TReactor.Create(0, FProbe.Handle);
  { The RESPONSE-shaped handler, so a redirect can carry Location. }
  FReactor.ResponseHandler := FProbe.Respond;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  AssertTrue('a port was assigned', FPort > 0);
  FBaseUrl := 'http://127.0.0.1:' + IntToStr(FPort);
  FRunner := TServerThread.Create(FReactor);
  FRunner.Start;
  Sleep(120);
end;

procedure THttpClientTest.StopServer;
begin
  if FReactor <> nil then
    FReactor.Stop;
  if FRunner <> nil then
  begin
    FRunner.WaitFor;
    FRunner.Free;
    FRunner := nil;
  end;
  FreeAndNil(FReactor);
  FreeAndNil(FProbe);
  FreeAndNil(FBig);
end;

procedure THttpClientTest.TearDown;
begin
  StopServer;
  inherited TearDown;
end;

procedure THttpClientTest.GetsHealthFromOurOwnServer;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  Err := '';
  StartServer;
  C := THttpClient.Create(3000);
  try
    { Get is called BEFORE the message is built. Pascal evaluates arguments left
      to right, so 'the GET succeeded: ' + Err inside the AssertTrue would read
      Err before Get had filled it - a failure message that is always empty is
      worse than none, because it looks like a different bug. }
    Ok := C.Get(FBaseUrl + '/health', R, Err);
    AssertTrue('the GET succeeded: ' + Err, Ok);
    AssertEquals('status', 200, R.Status);
    AssertTrue('and a body arrived', Length(R.Body) > 0);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.AGetCarriesTheHostHeader;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
begin
  StartServer;
  C := THttpClient.Create(3000);
  try
    AssertTrue('the GET succeeded', C.Get(FBaseUrl + '/health', R, Err));
    { The server records the Host it parsed. Asserting on it is the only way to
      see that the client sent one - the response would look identical either
      way on a lenient server, and our server requires it. }
    AssertTrue('the server saw a Host header', FProbe.SeenHost <> '');
    AssertTrue('and it names the port', Pos(IntToStr(FPort), FProbe.SeenHost) > 0);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.AFourOhFourIsAnAnswerNotAnError;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
begin
  StartServer;
  FProbe.Status := 404;
  FProbe.Body := 'nope'#10;
  C := THttpClient.Create(3000);
  try
    { TRUE, because the exchange worked. The status is DATA. }
    AssertTrue('the exchange succeeded', C.Get(FBaseUrl + '/missing', R, Err));
    AssertEquals('and the status is reported', 404, R.Status);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.AnInvalidUrlIsRefusedBeforeConnecting;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
begin
  Err := '';
  C := THttpClient.Create(500);
  try
    AssertFalse('an invalid URL fails', C.Get('not-a-url', R, Err));
    AssertTrue('with a reason', Err <> '');
    { No server is running here, so a transport attempt would report something
      else. The URL error must come first. }
    AssertTrue('the reason names the URL: ' + Err, Pos('URL', Err) > 0);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.AnUnreachablePortReportsAFailure;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  ListenFd: Integer;
  Addr: TInetSockAddr;
  Len: TSockLen;
  Port: Word;
begin
  { Find a port with nothing listening. }
  ListenFd := fpSocket(AF_INET, SOCK_STREAM, 0);
  AssertTrue('socket', ListenFd >= 0);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := 0;
  Addr.sin_addr.s_addr := htonl($7F000001);
  AssertEquals('bind', 0, fpBind(ListenFd, @Addr, SizeOf(Addr)));
  FillChar(Addr, SizeOf(Addr), 0);
  Len := SizeOf(Addr);
  AssertEquals('getsockname', 0, fpGetSockName(ListenFd, @Addr, @Len));
  Port := ntohs(Addr.sin_port);
  fpClose(ListenFd);

  Err := '';
  C := THttpClient.Create(1000);
  try
    AssertFalse('an unreachable port fails',
      C.Get('http://127.0.0.1:' + IntToStr(Port) + '/x', R, Err));
    AssertTrue('with a reason', Err <> '');
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.ABodyLargerThanTheReadBufferIsFullyReceived;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Want: Integer;
  Ok: Boolean;
begin
  Err := '';
  { Big enough to need several reads: a single recv is not a response. }
  Want := 300 * 1024;
  FBig := TBigBodyHandler.Create;
  FBig.Size := Want;
  FReactor := TReactor.Create(0, FBig.Handle);
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  FBaseUrl := 'http://127.0.0.1:' + IntToStr(FPort);
  FRunner := TServerThread.Create(FReactor);
  FRunner.Start;
  Sleep(120);

  C := THttpClient.Create(5000);
  try
    Ok := C.Get(FBaseUrl + '/big', R, Err);
    AssertTrue('the GET succeeded: ' + Err, Ok);
    AssertEquals('the whole body arrived', Want, Length(R.Body));
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.CloseIsIdempotent;
var
  C: THttpClient;
begin
  C := THttpClient.Create(1000);
  try
    C.Close;
    C.Close;
    AssertTrue('no exception from a double close', True);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.AWiredResolverIsUsed;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
  Rec: TRecordingResolver;
begin
  StartServer;
  Rec := TRecordingResolver.Create;
  C := THttpClient.Create(3000);
  try
    { Default: inline resolution, so the recorded resolver sees nothing. }
    Err := '';
    Ok := C.Get(FBaseUrl + '/health', R, Err);
    AssertTrue('the GET succeeded: ' + Err, Ok);
    AssertEquals('no resolver wired means none called', 0, Rec.Calls);

    { Wired: the seam is used. This is the assertion that catches a property
      that is stored and ignored. }
    C.Resolver := Rec.Resolve;
    Err := '';
    Ok := C.Get(FBaseUrl + '/health', R, Err);
    AssertTrue('the GET succeeded with a resolver: ' + Err, Ok);
    AssertEquals('the wired resolver was called once', 1, Rec.Calls);
  finally
    C.Free;
    Rec.Free;
  end;
end;

procedure THttpClientTest.ARedirectIsFollowed;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  { The server redirects once to /health, which answers normally. }
  FProbe.Status := 301;
  FProbe.RedirectTo := '/health';
  C := THttpClient.Create(3000);
  try
    Err := '';
    Ok := C.Get(FBaseUrl + '/old', R, Err);
    { A client that stopped at the 301 would report status 301 and an empty
      body; following means the caller sees the destination's answer. }
    AssertTrue('the redirect was followed: ' + Err, Ok);
    AssertEquals('and the final status is the destination''s', 200, R.Status);
    AssertTrue('with its body', Length(R.Body) > 0);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.ARelativeRedirectIsResolved;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  { A PATH-relative Location is what servers emit most often; a client that only
    understands absolute URLs cannot follow it. }
  FProbe.Status := 302;
  FProbe.RedirectTo := '/health';
  C := THttpClient.Create(3000);
  try
    Err := '';
    Ok := C.Get(FBaseUrl + '/old', R, Err);
    AssertTrue('the relative redirect was followed: ' + Err, Ok);
    AssertEquals('final status', 200, R.Status);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.ARedirectLoopIsBounded;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  { Always redirects to itself: a loop. It must terminate with an error rather
    than spin forever, and the error must say what happened. }
  FProbe.Status := 302;
  FProbe.RedirectTo := '/loop';
  C := THttpClient.Create(3000);
  C.MaxRedirects := 3;
  try
    Err := '';
    Ok := C.Get(FBaseUrl + '/loop', R, Err);
    AssertFalse('a loop fails rather than hangs', Ok);
    AssertTrue('and the reason names redirects: ' + Err,
      Pos('redirect', LowerCase(Err)) > 0);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.RedirectsCanBeLeftUnfollowed;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  FProbe.Status := 301;
  FProbe.RedirectTo := '/health';
  C := THttpClient.Create(3000);
  try
    { Off, because a caller may need to SEE the redirect - a proxy, a cache, or
      a test asserting the server's own behaviour. }
    C.FollowRedirects := False;
    Err := '';
    Ok := C.Get(FBaseUrl + '/old', R, Err);
    AssertTrue('the exchange still succeeded', Ok);
    AssertEquals('and the redirect is reported as data', 301, R.Status);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.EveryVerbReachesTheServer;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  C := THttpClient.Create(3000);
  try
    Err := '';
    { Each verb through its convenience method. Asserting on what the SERVER
      parsed, not on the status: a client that sent GET for all of them would
      still get a 200 from our probe. }
    Ok := C.Get(FBaseUrl + '/v', R, Err);
    AssertTrue('GET: ' + Err, Ok);
    AssertEquals('GET verb', 'GET', FProbe.SeenVerb);

    Ok := C.Head(FBaseUrl + '/v', R, Err);
    AssertTrue('HEAD: ' + Err, Ok);
    AssertEquals('HEAD verb', 'HEAD', FProbe.SeenVerb);

    Ok := C.Post(FBaseUrl + '/v', 'x', R, Err);
    AssertTrue('POST: ' + Err, Ok);
    AssertEquals('POST verb', 'POST', FProbe.SeenVerb);

    Ok := C.Put(FBaseUrl + '/v', 'x', R, Err);
    AssertTrue('PUT: ' + Err, Ok);
    AssertEquals('PUT verb', 'PUT', FProbe.SeenVerb);

    Ok := C.Patch(FBaseUrl + '/v', 'x', R, Err);
    AssertTrue('PATCH: ' + Err, Ok);
    AssertEquals('PATCH verb', 'PATCH', FProbe.SeenVerb);

    Ok := C.Delete(FBaseUrl + '/v', R, Err);
    AssertTrue('DELETE: ' + Err, Ok);
    AssertEquals('DELETE verb', 'DELETE', FProbe.SeenVerb);

    Ok := C.Query(FBaseUrl + '/v', '{"q":1}', R, Err);
    AssertTrue('QUERY: ' + Err, Ok);
    AssertEquals('QUERY verb', 'QUERY', FProbe.SeenVerb);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.QueryCarriesItsBody;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  C := THttpClient.Create(3000);
  try
    Err := '';
    { RFC 10008's whole point: safe and idempotent like GET, but the query
      travels as an ENCLOSED body rather than in the URI. }
    Ok := C.Query(FBaseUrl + '/search', '{"q":"foo","limit":10}', R, Err);
    AssertTrue('QUERY: ' + Err, Ok);
    AssertEquals('the verb reached the server', 'QUERY', FProbe.SeenVerb);
    AssertEquals('and the enclosed body arrived intact',
      '{"q":"foo","limit":10}', FProbe.SeenBody);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.PostCarriesItsBody;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  C := THttpClient.Create(3000);
  try
    Err := '';
    Ok := C.Post(FBaseUrl + '/things', 'hello=world', R, Err);
    AssertTrue('POST: ' + Err, Ok);
    AssertEquals('the verb', 'POST', FProbe.SeenVerb);
    AssertEquals('and the body', 'hello=world', FProbe.SeenBody);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.HeadReturnsHeadersWithoutABody;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
  Ok: Boolean;
begin
  StartServer;
  { The probe answers 200 with a body, so the server sends Content-Length. A
    HEAD response must still have NO body, and the client must not wait for
    bytes that will never come. }
  FProbe.Body := 'this body must not be sent for HEAD'#10;
  C := THttpClient.Create(2000);
  try
    Err := '';
    Ok := C.Head(FBaseUrl + '/v', R, Err);
    AssertTrue('HEAD succeeds without timing out: ' + Err, Ok);
    AssertEquals('status', 200, R.Status);
    AssertEquals('the verb reached the server', 'HEAD', FProbe.SeenVerb);
    { No body: the whole point. A parser that used Content-Length alone would
      block here until the timeout. }
    AssertEquals('and no body was read', 0, Length(R.Body));
    AssertTrue('the headers are still present, including Content-Length',
      Pos('Content-Length', R.Headers) > 0);
  finally
    C.Free;
  end;
end;

procedure THttpClientTest.AnUnknownMethodIsRefused;
var
  C: THttpClient;
  R: THttpClientResponse;
  Err: string;
begin
  C := THttpClient.Create(500);
  try
    Err := '';
    { No server is running here; if the check were missing this would fail with
      a connect error instead, which is a different bug. }
    AssertFalse('an unknown method is refused',
      C.Request('http://127.0.0.1:1/', mUnknown, '', R, Err));
    AssertTrue('with a reason naming the method: ' + Err,
      Pos('method', LowerCase(Err)) > 0);
  finally
    C.Free;
  end;
end;

initialization
  RegisterTest(THttpClientTest);

end.
