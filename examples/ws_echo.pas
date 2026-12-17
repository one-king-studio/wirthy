program ws_echo;
{$mode delphi}{$H+}
{ A WebSocket echo server, for running the Autobahn compliance suite against.

  WHY AN EXAMPLE RATHER THAN PART OF THE FRAMEWORK. Autobahn needs a server that
  echoes every message back byte-for-byte, including fragmented ones. That is a
  test fixture, not a feature - an application would never do exactly this - so it
  lives in examples/ where it can be read and run without pretending to be API.

  IT EXERCISES THE REAL PATH: reactor, HTTP upgrade through THttpProtocol, the
  OnWebSocket hook, framing, and the client role nowhere. If this echoes
  correctly, the SEAH and the protocol both work.

  USAGE: ws_echo [--port N]
}

uses
  cthreads, SysUtils, Classes, BaseUnix,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpProtocol,
  Wirthy.NetProtocol, Wirthy.NetWebSocketFrame, Wirthy.NetWebSocket, Wirthy.HttpWebSocketUpgrade,
  Wirthy.ServerHttpReactor;

type
  TApp = class
  public
    Upgrades: Integer;
    Protocol: TWebSocketProtocol;
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    function Simple(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    procedure Ready(AProto: TWebSocketProtocol);
    function OnMessage(ASender: TObject; AOpcode: TWsOpcode;
      AData: PByte; ALen: PtrUInt): Boolean;
  end;

  TMaker = class
  public
    App: TApp;
    { TProtocolFactory: the loop hands the protocol its own surface and this
      connection's slot, and the factory binds them on. }
    function MakeOne(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
  end;

function TApp.Simple(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 500;
  ABody := 'unhandled'#10;
  Result := True;
end;

function TApp.Handle(const ARequest: TRequest;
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

  if Path = '/ws' then
  begin
    { OnWebSocket is set on the protocol by TMaker, so an upgrade on this path
      arrives at Ready below with handlers already attachable. }
    Inc(Upgrades);
    Check := WsCheckUpgrade(ARequest);
    if not Check.Ok then
    begin
      WsBuildRefusal(Check, AResponse);
      Exit;
    end;
    WsBuildUpgradeResponse(Check, AResponse);
    Exit;
  end;

  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('wirthy websocket echo'#10 +
    'connect to /ws'#10);
end;

procedure TApp.Ready(AProto: TWebSocketProtocol);
begin
  { THE HOOK THAT WAS MISSING. Without it the protocol answers control frames and
    drops every data message, so Autobahn would time out on the first case rather
    than fail it. }
  Protocol := AProto;
  AProto.OnMessage := OnMessage;
end;

function TApp.OnMessage(ASender: TObject; AOpcode: TWsOpcode;
  AData: PByte; ALen: PtrUInt): Boolean;
var
  Payload: AnsiString;
begin
  { Echo with the SAME opcode: text back as text, binary back as binary. Autobahn
    checks this - an echo that normalises binary to text fails a case. }
  case AOpcode of
    woText:
      begin
        { SetString, NOT AnsiString(PAnsiChar(AData)): a C-string cast stops at
          the first NUL, so Autobahn case 6.7.1 (payload 0x00) echoed an EMPTY
          message. This project has recorded this exact trap twice before and it
          caught me a third time. }
        SetString(Payload, PAnsiChar(AData), ALen);
        TWebSocketProtocol(ASender).SendText(Payload);
      end;
    woBinary: TWebSocketProtocol(ASender).SendBinary(AData, ALen);
  else
    ;   { Controls never reach here: the protocol handles them inline. }
  end;
  Result := True;
end;

function TMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  P := THttpProtocol.Create(DefaultParseLimits, App.Handle);
  P.OnWebSocket := App.Ready;
  P.Host := AHost;
  P.Slot := ASlot;
  Result := P;
end;

{ Handle the two control opcodes in the echo's own copy so it does not depend on
  the protocol's internals. }

var
  App: TApp;
  Maker: TMaker;
  Reactor: TReactor;
  Port: Integer;
  I: Integer;
  Arg: string;

begin
  Port := 9001;
  I := 1;
  while I <= ParamCount do
  begin
    Arg := ParamStr(I);
    if (Arg = '--port') and (I < ParamCount) then
    begin
      Inc(I);
      Port := StrToIntDef(ParamStr(I), 9001);
    end;
    Inc(I);
  end;

  App := TApp.Create;
  Maker := TMaker.Create;
  Maker.App := App;
  Reactor := TReactor.Create(Port, App.Simple);
  Reactor.ResponseHandler := App.Handle;
  Reactor.ProtocolFactory := Maker.MakeOne;
  if not Reactor.Listen then
  begin
    WriteLn(StdErr, 'could not listen on port ', Port);
    Halt(1);
  end;
  WriteLn('ws_echo listening on port ', Reactor.BoundPort, ' (path /ws)');
  Flush(Output);
  Reactor.Run;
  Reactor.Free;
  Maker.Free;
  App.Free;
end.
