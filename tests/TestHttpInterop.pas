unit TestHttpInterop;
{ HTTP/1.1 behaviour driven by a REAL client, not our own fixtures.

  WHY THIS EXISTS. Autobahn found five bugs in WebSocket that 68 hand-written
  tests missed, and every one was invisible to a test that used short messages and
  a single exchange. The lesson generalises: a suite that only exercises the paths
  its author imagined will confirm those paths and nothing else.

  There is no Autobahn for HTTP/1.1 - the protocol is too sprawling for a single
  reference suite - so this takes the next best shape: drive the server with
  `curl`, the most widely deployed HTTP client there is, and assert on what it
  reports. curl sends headers we would not think to write, negotiates in ways our
  fixtures do not, and fails loudly.

  EACH TEST RUNS curl AS A SUBPROCESS against a real reactor. That is slower than
  an in-process fixture and deliberately so: the point is a client we did not
  write. Where a case can be tested in-process it already is, in TestHttpParser
  and friends; this file is only for the ones that need a real peer.

  SKIPPED, NOT FAILED, WHEN curl IS ABSENT. A missing tool is not a failing
  server, and a suite that goes red on a machine without curl teaches people to
  ignore it. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, ctypes, BaseUnix,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.ServerHttpReactor;

type
  TInteropRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { Answers every request with a summary of what the SERVER parsed, so a test can
    assert on the request rather than on a canned reply. }
  TEchoRequestHandler = class
  public
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
  end;

  THttpInteropTest = class(TTestCase)
  private
    FReactor: TReactor;
    FRunner: TInteropRunner;
    FHandler: TEchoRequestHandler;
    FPort: Integer;
    function HaveCurl: Boolean;
    procedure StartServer;
    procedure StopServer;
    { Run curl and return its captured stdout. AExit receives curl's status. }
    function Curl(const AArgs: string; out AExit: Integer): string;
    function Base: string;
  protected
    procedure TearDown; override;
  published
    { A plain GET is the baseline: if this fails nothing else means anything. }
    procedure APlainGetSucceeds;
    { curl sends `Expect: 100-continue` for a large POST. A server that ignores it
      and waits for a body the client has not sent DEADLOCKS - curl waits a second
      then sends anyway, so the failure is a 1 s stall, not an error. }
    procedure ALargePostDoesNotStallOnExpectContinue;
    { HTTP/1.0 by default asks for a close-delimited response with no keep-alive.
      A server that always keeps the connection open leaves curl hanging. }
    procedure AnHttp10RequestGetsACloseDelimitedResponse;
    { `--http1.1` with several requests on ONE connection exercises real
      keep-alive, which our own client never does (it closes per request). }
    procedure KeepAliveServesSeveralRequestsOnOneConnection;
    { A HEAD must return headers and no body; curl reports the difference. }
    procedure AHeadRequestReturnsNoBody;
    { curl sets `Host` correctly; a server that mis-parses authority answers 400. }
    procedure ARequestWithAnExplicitHostHeaderIsAccepted;
    { An unrecognised method must be refused, not silently treated as GET. }
    procedure AnUnknownMethodIsRefusedNotTreatedAsGet;
  end;

implementation

function system(command: PAnsiChar): cint; cdecl; external 'c' name 'system';

constructor TInteropRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FReactor := AReactor;
end;

procedure TInteropRunner.Execute;
begin
  try
    FReactor.Run;
  except
    { A terminating reactor may raise; the assertions are on curl's output. }
  end;
end;

function TEchoRequestHandler.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
var
  Path, Body: string;
begin
  Result := True;
  if ARequest.Path.Len > 0 then
    Path := SliceText(ARequest.Path)
  else
    Path := '/';
  if ARequest.Body.Len > 0 then
    SetString(Body, PAnsiChar(ARequest.Body.P), ARequest.Body.Len)
  else
    Body := '';

  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  { Echo back what the parser saw. A test asserting on this is asserting on our
    own decoding of a real client's bytes, which is the point. }
  AResponse.SetBodyText('method=' + VerbName(ARequest.Verb) + #10 +
    'path=' + Path + #10 +
    'bodyno=' + IntToStr(ARequest.Body.Len) + #10 +
    'version=' + IntToStr(ARequest.VersionMajor) + '.' +
      IntToStr(ARequest.VersionMinor) + #10 +
    'body=' + Body);
end;

procedure THttpInteropTest.StartServer;
begin
  FHandler := TEchoRequestHandler.Create;
  FReactor := TReactor.Create(0, nil);
  FReactor.ResponseHandler := FHandler.Handle;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  FRunner := TInteropRunner.Create(FReactor);
  FRunner.Start;
  Sleep(150);
end;

procedure THttpInteropTest.StopServer;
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
end;

procedure THttpInteropTest.TearDown;
begin
  StopServer;
  FreeAndNil(FHandler);
  inherited TearDown;
end;

function THttpInteropTest.Base: string;
begin
  Result := 'http://127.0.0.1:' + IntToStr(FPort);
end;

function THttpInteropTest.HaveCurl: Boolean;
begin
  Result := system('command -v curl >/dev/null 2>&1') = 0;
end;

{ curl is run through the shell because the arguments are a string a human would
  recognise; the paths and hosts here are all generated by this test, so there is
  nothing user-supplied to quote. Output is captured to a temp file rather than
  piped, so a failing curl cannot hang the suite waiting on a full pipe. }
function THttpInteropTest.Curl(const AArgs: string; out AExit: Integer): string;
var
  OutFile: string;
  F: TFileStream;
  Rc: cint;
begin
  OutFile := '/tmp/wirthy-interop-' + IntToStr(GetProcessID) + '.out';
  Rc := system(PAnsiChar(AnsiString(
    'curl -s -o ' + OutFile + ' -w "%{http_code}" ' + AArgs +
    ' > ' + OutFile + '.code 2>/dev/null')));
  AExit := Integer(Rc);
  Result := '';
  if FileExists(OutFile) then
  begin
    F := TFileStream.Create(OutFile, fmOpenRead);
    try
      SetLength(Result, F.Size);
      if F.Size > 0 then
        F.ReadBuffer(Result[1], F.Size);
    finally
      F.Free;
    end;
    DeleteFile(OutFile);
  end;
  DeleteFile(OutFile + '.code');
end;

procedure THttpInteropTest.APlainGetSucceeds;
var
  Out1: string;
  Rc: Integer;
begin
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    Out1 := Curl(Base + '/plain', Rc);
    AssertEquals('curl succeeded', 0, Rc);
    AssertTrue('the server parsed the method: ' + Out1, Pos('method=GET', Out1) > 0);
    AssertTrue('and the path: ' + Out1, Pos('path=/plain', Out1) > 0);
  finally
    StopServer;
  end;
end;

{ curl adds `Expect: 100-continue` above ~1 KiB. RFC 9110 10.1.1 lets a server
  ignore it, but it MUST then read the body the client sends anyway - a server
  that waits for a body while the client waits for the 100 deadlocks until curl's
  1 s timeout. The symptom is a slow success, which is why only a real client
  finds it. }
procedure THttpInteropTest.ALargePostDoesNotStallOnExpectContinue;
var
  Out1: string;
  Rc: Integer;
  Started: QWord;
  Payload, BodyFile: string;
  I: Integer;
begin
  BodyFile := '/tmp/wirthy-interop-body-' + IntToStr(GetProcessID) + '.bin';
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    { 8 KiB, comfortably above curl's Expect threshold. Written to a FILE, never
      passed as `@-`: that makes curl read stdin, and under the test runner stdin
      is not a pipe that closes - the first version of this test HUNG the suite
      waiting on it. A file is also immune to shell argument-length limits. }
    SetLength(Payload, 8192);
    for I := 1 to Length(Payload) do
      Payload[I] := 'x';
    with TFileStream.Create(BodyFile, fmCreate) do
    try
      WriteBuffer(Payload[1], Length(Payload));
    finally
      Free;
    end;
    try
      Started := GetTickCount64;
      Out1 := Curl('-X POST --data-binary @' + BodyFile + ' ' + Base + '/post', Rc);
    finally
      DeleteFile(BodyFile);
    end;
    AssertTrue('the request completed', Rc = 0);
    { A 1 s stall is the Expect dance going wrong; a healthy exchange is
      milliseconds. 900 ms leaves room for scheduling without hiding the stall. }
    AssertTrue('did not stall waiting for 100-continue: ' +
      IntToStr(GetTickCount64 - Started) + ' ms', GetTickCount64 - Started < 900);
    AssertTrue('the body arrived: ' + Copy(Out1, 1, 120),
      Pos('bodyno=8192', Out1) > 0);
  finally
    StopServer;
  end;
end;

procedure THttpInteropTest.AnHttp10RequestGetsACloseDelimitedResponse;
var
  Out1: string;
  Rc: Integer;
begin
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    Out1 := Curl('--http1.0 ' + Base + '/old', Rc);
    AssertEquals('curl succeeded', 0, Rc);
    AssertTrue('served an HTTP/1.0 request: ' + Out1, Pos('version=1.0', Out1) > 0);
  finally
    StopServer;
  end;
end;

{ Two requests on ONE connection, asserted by curl's OWN connection counter.

  THE FIRST VERSION OF THIS TEST WAS WRONG. It used `-o file` before `--next`,
  and curl resets per-transfer options at `--next`, so the second response went to
  stdout and the assertion saw only the first. It failed looking like a server
  bug.

  curl's %num_connects counter is the honest measure: it counts NEW TCP
  connections, so a second request reporting 0 proves the connection was REUSED.
  Asserting "both bodies appeared" would not distinguish keep-alive from two fresh
  connections, which is the thing under test. }
procedure THttpInteropTest.KeepAliveServesSeveralRequestsOnOneConnection;
var
  OutFile: string;
  Rc: cint;
  Report: string;
  F: TFileStream;
begin
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    OutFile := '/tmp/wirthy-ka-' + IntToStr(GetProcessID) + '.txt';
    try
      Rc := system(PAnsiChar(AnsiString(
        'curl -s -o /dev/null -w "one=%{http_code}:%{num_connects} " ' +
        Base + '/one --next -s -o /dev/null -w "two=%{http_code}:%{num_connects}" ' +
        Base + '/two > ' + OutFile + ' 2>/dev/null')));
      AssertEquals('curl ran', 0, Integer(Rc));
      Report := '';
      if FileExists(OutFile) then
      begin
        F := TFileStream.Create(OutFile, fmOpenRead);
        try
          SetLength(Report, F.Size);
          if F.Size > 0 then
            F.ReadBuffer(Report[1], F.Size);
        finally
          F.Free;
        end;
      end;
      AssertTrue('first request was 200: ' + Report, Pos('one=200', Report) > 0);
      AssertTrue('second request was 200: ' + Report, Pos('two=200', Report) > 0);
      { The load-bearing assertion: the second transfer opened NO new connection. }
      AssertTrue('the second request REUSED the connection (num_connects=0): ' +
        Report, Pos('two=200:0', Report) > 0);
    finally
      DeleteFile(OutFile);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpInteropTest.AHeadRequestReturnsNoBody;
var
  Out1: string;
  Rc: Integer;
begin
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    { -I is HEAD: headers only. A server that sends the body makes curl report
      the body length as a protocol violation on a reused connection. }
    Out1 := Curl('-I ' + Base + '/head', Rc);
    AssertEquals('HEAD succeeded', 0, Rc);
    { The echo handler would put method=HEAD in a body; a correct HEAD response
      has no body at all, so the marker must NOT appear. }
    AssertTrue('no body was sent for HEAD: ' + Out1, Pos('method=', Out1) = 0);
  finally
    StopServer;
  end;
end;

procedure THttpInteropTest.ARequestWithAnExplicitHostHeaderIsAccepted;
var
  Out1: string;
  Rc: Integer;
begin
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    Out1 := Curl('-H "Host: example.test:8080" ' + Base + '/hosted', Rc);
    AssertEquals('accepted with an explicit Host', 0, Rc);
    AssertTrue('parsed the path: ' + Out1, Pos('path=/hosted', Out1) > 0);
  finally
    StopServer;
  end;
end;

{ A method we do not know must be refused. Silently treating it as GET is how a
  request-smuggling class of bug starts, and it is the kind of leniency that looks
  helpful. }
procedure THttpInteropTest.AnUnknownMethodIsRefusedNotTreatedAsGet;
var
  Out1: string;
  Rc: Integer;
begin
  if not HaveCurl then
  begin
    Ignore('curl not installed');
    Exit;
  end;
  StartServer;
  try
    Out1 := Curl('-X BREW ' + Base + '/coffee', Rc);
    { Either a 4xx or a refused connection is acceptable; what must NOT happen is
      a 200 that reports method=GET. }
    AssertTrue('an unknown method is not answered as GET: ' + Copy(Out1, 1, 120),
      Pos('method=GET', Out1) = 0);
  finally
    StopServer;
  end;
end;

initialization
  RegisterTest(THttpInteropTest);
end.
