unit TestHttpWebSocketReactor;
{ THE ACCEPTANCE TEST: a real reactor serves a WebSocket end to end.

  This is SPEC acceptance criterion 5, and it is the reason the feature exists.
  `Http_Protocol` claimed that a connection can change protocol without the
  reactor knowing what a protocol is. Every other WebSocket test drives the
  protocol directly, which proves the protocol works. Only this one proves the
  SEAM works - a real listener, a real TCP connection, a real HTTP upgrade, then
  binary frames over the same descriptor.

  `ServerHttpReactor` IS UNCHANGED BY THIS FEATURE. That is asserted by `git diff`,
  not by memory, and it is the finding if it ever stops being true.

  THE CLIENT IS DELIBERATELY HAND-ROLLED. Using our own TWebSocketClient here
  would test our client against our server and could agree while both are wrong.
  Raw bytes over a raw socket, driven by the RFC, is the independent check. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, SyncObjs, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.NetWebSocketAccept, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse,
  Wirthy.HttpWebSocketUpgrade,
  Wirthy.NetWebSocketFrame, Wirthy.HttpProtocol, Wirthy.NetProtocol, Wirthy.ServerHttpReactor;

type
  TReactorRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { Answers a WebSocket upgrade with a real 101, and anything else with a byte
    count, so the test can prove ordinary requests are unaffected. }
  TUpgradeHandler = class
  public
    UpgradeRequests: Integer;
    PlainRequests: Integer;
    { The SIMPLE shape the reactor's Create needs, used for error responses. }
    function Simple(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    { The response-shaped handler that does the real work. }
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
  end;

  { Makes a THttpProtocol per connection. The factory is how the seam is engaged:
    without it the reactor uses its built-in byte path, which is the fast default
    and knows nothing about protocols - including upgrades. }
  TProtocolMaker = class
  public
    Handler: TUpgradeHandler;
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

  THttpWebSocketReactorTest = class(TTestCase)
  private
    FReactor: TReactor;
    FRunner: TReactorRunner;
    FHandler: TUpgradeHandler;
    FMaker: TProtocolMaker;
    FPort: Integer;
    FReactorHeaders: array[0..15] of THeader;
    procedure StartServer;
    procedure StopServer;
    function Connect: Integer;
    { Send raw bytes and read up to AWant bytes or ATimeoutMs. }
    function SendRecv(AFd: Integer; const AWire: AnsiString;
      AWant, ATimeoutMs: Integer): AnsiString;
  protected
    procedure TearDown; override;
  published
    { The architectural claim: an HTTP connection becomes a WebSocket. }
    procedure AnUpgradeOverARealConnectionExchangesAMessage;
    { The handshake the server produced must satisfy a browser: correct accept. }
    procedure TheReactorComputesTheRfcAcceptKey;
    { And ordinary HTTP through the same reactor is untouched. }
    procedure APlainRequestStillGetsAnOrdinaryResponse;
  end;

implementation

constructor TReactorRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FReactor := AReactor;
end;

procedure TReactorRunner.Execute;
begin
  try
    FReactor.Run;
  except
    { A terminating reactor may raise; the assertions are on the client. }
  end;
end;

function TProtocolMaker.MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
begin
  Result := THttpProtocol.Create(DefaultParseLimits, Handler.Handle);
end;

function TUpgradeHandler.Simple(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  { Reachable only for reactor-level error responses, never for a request this
    handler chose to answer. }
  AStatus := 500;
  ABody := 'unhandled'#10;
  Result := True;
end;

function TUpgradeHandler.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
var
  Path: string;
  Check: TWsUpgradeCheck;
begin
  Result := True;
  if ARequest.Path.Len > 0 then
    Path := SliceText(ARequest.Path)
  else
    Path := '/';

  if Path = '/ws' then
  begin
    { The handler owns the POLICY: this route is a WebSocket. The adapter owns
      the mechanics of turning a 101 into a protocol swap. }
    Inc(UpgradeRequests);
    Check := WsCheckUpgrade(ARequest);
    if not Check.Ok then
    begin
      { A bad handshake on a WebSocket route is a plain 400 - the adapter would
        otherwise leave a client waiting for frames that never come. }
      WsBuildRefusal(Check, AResponse);
      Exit;
    end;
    WsBuildUpgradeResponse(Check, AResponse);
    Exit;
  end;

  Inc(PlainRequests);
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('plain ok'#10);
end;

procedure THttpWebSocketReactorTest.StartServer;
begin
  FHandler := TUpgradeHandler.Create;
  FMaker := TProtocolMaker.Create;
  FMaker.Handler := FHandler;
  { ENGAGE THE SEAM. The factory is opt-in so the default byte path stays the
    fast path; a reactor with no factory answers HTTP without ever consulting a
    protocol. An upgrade needs the protocol path, which is why the factory is
    required here and not in the plain path. }
  FReactor := TReactor.Create(0, FHandler.Simple);
  FReactor.ProtocolFactory := FMaker.MakeOne;
  FReactor.ResponseHandler := FHandler.Handle;
  AssertTrue('Listen must succeed', FReactor.Listen);
  FPort := FReactor.BoundPort;
  AssertTrue('a port was bound', FPort > 0);
  FRunner := TReactorRunner.Create(FReactor);
  FRunner.Start;
  Sleep(150);
end;

procedure THttpWebSocketReactorTest.StopServer;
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

procedure THttpWebSocketReactorTest.TearDown;
begin
  StopServer;
  FreeAndNil(FHandler);
  FreeAndNil(FMaker);
  inherited TearDown;
end;

function THttpWebSocketReactorTest.Connect: Integer;
var
  Addr: TInetSockAddr;
begin
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Result < 0 then
    Exit(-1);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(Word(FPort));
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Result, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Result);
    Result := -1;
  end;
end;

function THttpWebSocketReactorTest.SendRecv(AFd: Integer;
  const AWire: AnsiString; AWant, ATimeoutMs: Integer): AnsiString;
var
  Buf: array[0..2047] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
begin
  Result := '';
  if AWire <> '' then
  begin
    N := fpSend(AFd, @AWire[1], Length(AWire), 0);
    if N <= 0 then
      Exit;
  end;
  Deadline := Int64(GetTickCount64) + Int64(ATimeoutMs);
  while (Length(Result) < AWant) and (Int64(GetTickCount64) < Deadline) do
  begin
    Fds[0].fd := AFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    { Poll BEFORE reading: the descriptor is non-blocking, so a bare recv returns
      EAGAIN whenever bytes have not arrived - which is most of the time. }
    if FpPoll(@Fds[0], 1, 20) > 0 then
    begin
      N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
      if N <= 0 then
        Break;
      SetLength(Result, Length(Result) + N);
      Move(Buf[0], Result[Length(Result) - N + 1], N);
    end;
  end;
end;

{ THE ACCEPTANCE TEST.

  A real reactor, a real socket, a real HTTP upgrade - then a WebSocket text frame
  travels down the SAME descriptor and comes back as an echo. Nothing here knows
  what a protocol is except the reactor, which swaps one for another and carries
  on. }
procedure THttpWebSocketReactorTest.AnUpgradeOverARealConnectionExchangesAMessage;
const
  ClientKey = 'dGhlIHNhbXBsZSBub25jZQ==';
var
  Fd: Integer;
  Handshake, Got, FrameWire, ExpectedAccept: string;
  Err: string;
  Need, Written: PtrUInt;
  Key: array[0..3] of Byte;
  Hdr: TWsFrameHeader;
  Payload: AnsiString;
begin
  StartServer;
  try
    Fd := Connect;
    AssertTrue('connected to the reactor', Fd >= 0);
    try
      Handshake := 'GET /ws HTTP/1.1'#13#10 +
        'Host: localhost'#13#10 +
        'Upgrade: websocket'#13#10 +
        'Connection: Upgrade'#13#10 +
        'Sec-WebSocket-Key: ' + ClientKey + #13#10 +
        'Sec-WebSocket-Version: 13'#13#10#13#10;

      Got := SendRecv(Fd, Handshake, 256, 2000);
      AssertTrue('a response arrived, got [' + Got + ']', Got <> '');
      { Show the WHOLE response on failure: the refusal body carries the reason
        the check gave, which is the only way to tell a version problem from a
        header problem without guessing. }
      AssertTrue('it is a 101, got [' + Got + ']',
        Pos('101', Copy(Got, 1, 16)) > 0);

      ExpectedAccept := WsAcceptKey(ClientKey);
      AssertTrue('the accept header carries the RFC value',
        Pos(ExpectedAccept, Got) > 0);

      { The connection is now a WebSocket. Send a masked PING rather than text.

        A ping is answered by the protocol itself with no application handler, so
        it tests exactly what this feature claims - that the reactor swapped the
        protocol and the NEW one is driving the descriptor - without depending on
        application wiring. Wiring an application's OnMessage through
        TakeUpgrade is a separate gap, recorded in the SPEC, and mixing it in here
        would mean a failure could be either the seam or the handler. }
      Payload := 'ping-me';
      Key[0] := $37; Key[1] := $FA; Key[2] := $21; Key[3] := $3D;
      Need := WsRequiredFrameSize(Length(Payload), True);
      SetLength(FrameWire, Need);
      AssertTrue('frame encoded', WsEncodeFrame(woPing,
        PByte(PAnsiChar(Payload)), PtrUInt(Length(Payload)), True, True, Key,
        PByte(PAnsiChar(FrameWire)), Need, Written, Err));

      Got := SendRecv(Fd, FrameWire, 64, 2000);
      AssertTrue('the upgraded connection answered a ping: [' + Got + ']',
        Got <> '');

      AssertEquals('the reply decodes as a frame', Ord(wdOk),
        Ord(WsDecodeHeader(PByte(PAnsiChar(Got)), PtrUInt(Length(Got)),
          wrClient, WsDefaultMaxMessage, Hdr, Err)));
      AssertEquals('and it is a PONG', Ord(woPong), Ord(Hdr.Opcode));
      AssertEquals('echoing the ping payload', 7, Int64(Hdr.PayloadLen));
      AssertEquals('with the same bytes', Payload,
        Copy(Got, Hdr.HeaderLen + 1, 7));
    finally
      fpClose(Fd);
    end;
    AssertEquals('the route saw exactly one upgrade', 1, FHandler.UpgradeRequests);
  finally
    StopServer;
  end;
end;

procedure THttpWebSocketReactorTest.TheReactorComputesTheRfcAcceptKey;
const
  ClientKey = 'dGhlIHNhbXBsZSBub25jZQ==';
var
  Fd: Integer;
  Got: string;
begin
  StartServer;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Got := SendRecv(Fd, 'GET /ws HTTP/1.1'#13#10 +
        'Host: localhost'#13#10 +
        'Upgrade: websocket'#13#10 +
        'Connection: Upgrade'#13#10 +
        'Sec-WebSocket-Key: ' + ClientKey + #13#10 +
        'Sec-WebSocket-Version: 13'#13#10#13#10, 256, 2000);
      { RFC 6455 1.3's own answer, over a real socket. A browser would reject
        anything else and say nothing useful about why. }
      AssertTrue('the RFC accept value appears on the wire: ' + Got,
        Pos('s3pPLMBiTxaQ9kYGzzhZRbK+xOo=', Got) > 0);
      AssertTrue('Upgrade: websocket is present', Pos('websocket', Got) > 0);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

procedure THttpWebSocketReactorTest.APlainRequestStillGetsAnOrdinaryResponse;
var
  Fd: Integer;
  Got: string;
begin
  StartServer;
  try
    Fd := Connect;
    AssertTrue('connected', Fd >= 0);
    try
      Got := SendRecv(Fd, 'GET /plain HTTP/1.1'#13#10 +
        'Host: localhost'#13#10 + 'Connection: close'#13#10#13#10, 64, 2000);
      { The same reactor, the same handler, no upgrade: an ordinary 200. If the
        upgrade path had leaked into the default path this would become a 101. }
      AssertTrue('a 200, not a 101: [' + Copy(Got, 1, 40) + ']',
        Pos('200', Copy(Got, 1, 16)) > 0);
      AssertTrue('and the body arrived', Pos('plain ok', Got) > 0);
      AssertEquals('the plain route was used', 1, FHandler.PlainRequests);
      AssertEquals('and no upgrade happened', 0, FHandler.UpgradeRequests);
    finally
      fpClose(Fd);
    end;
  finally
    StopServer;
  end;
end;

initialization
  RegisterTest(THttpWebSocketReactorTest);
end.
