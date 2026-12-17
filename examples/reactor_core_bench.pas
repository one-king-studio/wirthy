program reactor_core_bench;
{$mode delphi}{$H+}
{ TReactorCore + the REAL THttpProtocol, serving /health.

  WHY THIS EXISTS. TReactorCore is extracted, tested and completely unused: the
  server still runs on ServerHttpReactor. So every benchmark so far measures the
  OLD loop, and the core's cost - the thing the migration is betting on - is
  unknown.

  This is a SPIKE, not a migration. It answers one question in a small program
  instead of a multi-session refactor: is the core fast enough to be worth
  moving the server onto? If it is not, better to know now.

  IT USES THE REAL PROTOCOL, not a fixture. THttpProtocol is what the server
  runs, so a number from this is comparable with `ab` against wirthy-server.

  ONE KNOWN DIFFERENCE FROM THE SERVER, stated so the comparison is honest: this
  serves /health only, with a pre-built response and no router, container,
  lifecycle or middleware. The server's 100k rps figure includes those. So this
  measures THE LOOP, not the server - compare it against the server's PLAIN
  configuration as a sanity check, not as a like-for-like.

  USAGE: reactor_core_bench <port>
}

uses
  cthreads, SysUtils, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpProtocol,
  Wirthy.NetProtocol, Wirthy.NetReactorCore;

type
  THealthHandler = class
  public
    function Handle(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
  end;

  TMaker = class
  public
    Handler: THealthHandler;
    { TProtocolFactory: the loop hands the protocol its own surface and this
      connection's slot, and the factory binds them on - a protocol that parks
      names its slot back to the host through them. }
    function MakeOne(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
  end;

function THealthHandler.Handle(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
begin
  { The same body the demo's /health returns, so the response is the same size
    and the comparison is about the loop rather than the payload. }
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('ok');
  Result := True;
end;

function TMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  P := THttpProtocol.Create(DefaultParseLimits, Handler.Handle);
  P.Host := AHost;
  P.Slot := ASlot;
  Result := P;
end;

var
  Core: TReactorCore;
  Handler: THealthHandler;
  Maker: TMaker;
  Port: Integer;

begin
  Port := StrToIntDef(ParamStr(1), 9000);
  Handler := THealthHandler.Create;
  Maker := TMaker.Create;
  Maker.Handler := Handler;
  Core := TReactorCore.Create(Port);
  Core.ProtocolFactory := Maker.MakeOne;
  if not Core.Listen then
  begin
    WriteLn(StdErr, 'listen failed');
    Halt(1);
  end;
  WriteLn('reactor_core_bench on port ', Core.BoundPort);
  Flush(Output);
  Core.Run;
  Core.Free;
  Maker.Free;
  Handler.Free;
end.
