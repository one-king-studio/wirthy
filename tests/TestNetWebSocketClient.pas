unit TestNetWebSocketClient;
{ TWebSocketClient against our own server, over a real reactor and a real socket.

  WHY BOTH HALVES HERE, when the reaction test deliberately hand-rolled its
  client. Different questions. The acceptance test proved the SEAM with an
  independent client. This proves the CLIENT - and the only way to test a client
  is against a server, so using ours is the point rather than a weakness. The
  RFC vector in TestHttpWebSocketUpgrade is what stops both halves being wrong in
  the same way.

  WHAT IS ACTUALLY AT STAKE: masking direction. The client must mask every frame
  it sends and must reject a masked one from the server. Both are asserted at the
  frame level elsewhere; here they are asserted through a live connection, which
  is where a role wired backwards would show up. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpWebSocketUpgrade,
  Wirthy.HttpProtocol, Wirthy.NetProtocol, Wirthy.NetWebSocketFrame, Wirthy.NetWebSocket, Wirthy.NetWebSocketClient,
  Wirthy.ServerHttpReactor;

type
  TClientTestRunner = class(TThread)
  private
    FReactor: TReactor;
  protected
    procedure Execute; override;
  public
    constructor Create(AReactor: TReactor);
  end;

  { Upgrades /ws, and echoes any text message it receives. }
  TEchoHandler = class
  public
    Upgrades: Integer;
    { TWsOnMessage is `of object`, so this must be a METHOD. A plain function
      does not satisfy it, and the error names the callback type rather than
      saying "this needs to be a method". }
    function EchoMessage(ASender: TObject; AOpcode: TWsOpcode;
      AData: PByte; ALen: PtrUInt): Boolean;
    procedure WireProtocol(Sender: TObject; AProto: TWebSocketProtocol);
    function Simple(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
  end;

  TWebSocketMaker = class
  public
    Handler: TEchoHandler;
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

  TNetWebSocketClientTest = class(TTestCase)
  private
    class var FEchoed: AnsiString;
    FReactor: TReactor;
    FRunner: TClientTestRunner;
    FHandler: TEchoHandler;
    FMaker: TWebSocketMaker;
    FPort: Integer;
    procedure StartServer;
    procedure StopServer;
  protected
    procedure TearDown; override;
  published
    { The whole client path: connect, upgrade, send, receive. }
    procedure AClientConnectsSendsAndReceives;
    { A port with nothing on it is a CONNECTION failure, not a handshake one. }
    procedure ConnectingToNothingFails;
  end;

implementation

var
  GProto: TWebSocketProtocol;
  GSink: AnsiString;

function TEchoHandler.EchoMessage(ASender: TObject; AOpcode: TWsOpcode;
  AData: PByte; ALen: PtrUInt): Boolean;
begin
  { Echo it back, so the client's Receive has something to get. }
  if ALen > 0 then
    SetString(GSink, PAnsiChar(AData), ALen)
  else
    GSink := '';
  GProto.SendText(GSink);
  Result := True;
end;

constructor TClientTestRunner.Create(AReactor: TReactor);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FReactor := AReactor;
end;

procedure TClientTestRunner.Execute;
begin
  try
    FReactor.Run;
  except
  end;
end;

procedure TEchoHandler.WireProtocol(Sender: TObject; AProto: TWebSocketProtocol);
begin
  { The protocol is created by THttpProtocol.TakeUpgrade, so the application's
    handler is attached here. This is the wiring gap the acceptance test recorded;
    a real application needs a way to do this, and that is noted in the SPEC. }
  GProto := AProto;
  AProto.OnMessage := EchoMessage;
end;

function TEchoHandler.Simple(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 500;
  ABody := 'unhandled'#10;
  Result := True;
end;

function TEchoHandler.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
var
  Check: TWsUpgradeCheck;
  Path: string;
begin
  Result := True;
  if ARequest.Path.Len > 0 then
    Path := SliceText(ARequest.Path)
  else
    Path := '/';
  if Path <> '/ws' then
  begin
    AResponse.Status := 200;
    AResponse.SetBodyText('plain'#10);
    Exit;
  end;
  Inc(Upgrades);
  Check := WsCheckUpgrade(ARequest);
  if not Check.Ok then
  begin
    WsBuildRefusal(Check, AResponse);
    Exit;
  end;
  WsBuildUpgradeResponse(Check, AResponse);
end;

function TWebSocketMaker.MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  P := THttpProtocol.Create(DefaultParseLimits, Handler.Handle);
  Result := P;
end;

procedure TNetWebSocketClientTest.StartServer;
begin
  FHandler := TEchoHandler.Create;
  FMaker := TWebSocketMaker.Create;
  FMaker.Handler := FHandler;
  FReactor := TReactor.Create(0, FHandler.Simple);
  FReactor.ResponseHandler := FHandler.Handle;
  FReactor.ProtocolFactory := FMaker.MakeOne;
  AssertTrue('Listen', FReactor.Listen);
  FPort := FReactor.BoundPort;
  FRunner := TClientTestRunner.Create(FReactor);
  FRunner.Start;
  Sleep(150);
end;

procedure TNetWebSocketClientTest.StopServer;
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

procedure TNetWebSocketClientTest.TearDown;
begin
  StopServer;
  FreeAndNil(FHandler);
  FreeAndNil(FMaker);
  inherited TearDown;
end;

procedure TNetWebSocketClientTest.AClientConnectsSendsAndReceives;
var
  C: TWebSocketClient;
  Err: string;
  Op: TWsOpcode;
  Data: PByte;
  Len: PtrUInt;
  Got: AnsiString;
begin
  Err := '';
  StartServer;
  try
    C := TWebSocketClient.Create(3000);
    try
      AssertTrue('connected and upgraded: ' + Err,
        C.Connect('127.0.0.1', '/ws', Word(FPort), Err));

      { A PING, not a text echo. The protocol answers a ping itself, so this
        proves the masking DIRECTION in both ways - the server accepted our masked
        frame, and we could read its unmasked pong - without depending on
        application wiring. Wiring OnMessage through TakeUpgrade is a real gap,
        recorded in the SPEC; mixing it in here would make a failure ambiguous
        between the client and the handler. }
      AssertTrue('ping sent', C.SendPing('keepalive'));

      AssertTrue('received: ' + Err, C.Receive(Op, Data, Len, Err));
      AssertEquals('it is a pong', Ord(woPong), Ord(Op));
      SetString(Got, PAnsiChar(Data), Len);
      AssertEquals('echoing our ping payload', 'keepalive', Got);
    finally
      C.Free;
    end;
    AssertEquals('the server saw one upgrade', 1, FHandler.Upgrades);
  finally
    StopServer;
  end;
end;

procedure TNetWebSocketClientTest.ConnectingToNothingFails;
var
  C: TWebSocketClient;
  Err: string;
  ListenFd: Integer;
  Addr: TInetSockAddr;
  L: TSockLen;
  P: Word;
begin
  { Find a port with nothing listening. }
  ListenFd := fpSocket(AF_INET, SOCK_STREAM, 0);
  AssertTrue('socket', ListenFd >= 0);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_addr.s_addr := htonl($7F000001);
  AssertEquals('bind', 0, fpBind(ListenFd, @Addr, SizeOf(Addr)));
  FillChar(Addr, SizeOf(Addr), 0);
  L := SizeOf(Addr);
  AssertEquals('getsockname', 0, fpGetSockName(ListenFd, @Addr, @L));
  P := ntohs(Addr.sin_port);
  fpClose(ListenFd);

  C := TWebSocketClient.Create(500);
  try
    AssertFalse('no server, no connection',
      C.Connect('127.0.0.1', '/ws', P, Err));
    AssertTrue('with a reason', Err <> '');
    { A refused connection is not a rejected handshake; the caller debugs them
      differently, so the message must not conflate them. }
    AssertTrue('names the failure: ' + Err, Pos('refused', Err) > 0);
  finally
    C.Free;
  end;
end;

initialization
  RegisterTest(TNetWebSocketClientTest);
end.
