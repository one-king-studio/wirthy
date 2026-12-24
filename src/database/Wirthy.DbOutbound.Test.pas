unit Wirthy.DbOutbound.Test;
{ The database query as an IOutboundCall, exercised against real sockets.

  THE PROPERTY THAT MATTERS MOST is the same one `TestHttpExchange` asserts: ONE
  Step NEVER BLOCKS. A query driven through this unit must return while the
  server is still silent, so a reactor can interleave it with everything else. A
  Step that looped internally until ReadyForQuery would be the blocking client
  wearing a different name, and every test that only "drove it to completion"
  would pass for both.

  NO POSTGRES HERE. A stub listener accepts the connection and says nothing,
  which is enough to prove the connect, the send, the read and the timeout
  without a server. The full exchange against a real Postgres is the live suite's
  job (tests/TestPgLive.pas). }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.NetOutbound, Wirthy.NetTcpConnect, Wirthy.PgQuery,
  Wirthy.DbOutbound;

type
  TDbOutboundTest = class(TTestCase)
  private
    FListenFd: Integer;
    FPort: Word;
    procedure OpenListener;
    function ConfigForPort(APort: Word): TDbOutboundConfig;
    { A port nothing is listening on, for THIS run: bind-0-then-close. }
    function DeadPort: Word;
  protected
    procedure TearDown; override;
  published
    { An empty host is a caller error, refused before any socket exists. }
    procedure AnEmptyHostFailsImmediately;
    { A host that does not resolve is reported as such, not as a timeout. }
    procedure AnUnresolvableHostFailsWithAReason;
    { Nothing listening: the connect is refused and the reason says so. }
    procedure ARefusedConnectionFailsWithAReason;
    { Close is idempotent - a destructor may run on a call that never connected. }
    procedure CloseIsIdempotent;
    { THE PROPERTY: a Step returns while the server is silent. Asserted by the
      clock, because a blocking implementation would only fail this. }
    procedure StepReturnsWhileTheServerIsSilent;
    { A call that never gets an answer ends in failure at its deadline rather
      than pending for ever. }
    procedure ASilentServerTimesOut;
    { The socket is exposed so the reactor can watch it, and NeedsWrite says
      which interest. }
    procedure NeedsWriteIsTrueUntilTheQueryIsSent;
    { TakeResult is False before the exchange is done, and can be taken once. }
    procedure TakeResultIsFalseUntilDone;
  end;

implementation

procedure TDbOutboundTest.OpenListener;
var
  Addr: TInetSockAddr;
  Len: TSockLen;
  One: cint;
begin
  FListenFd := fpSocket(AF_INET, SOCK_STREAM, 0);
  AssertTrue('listener socket', FListenFd >= 0);
  One := 1;
  fpSetSockOpt(FListenFd, SOL_SOCKET, SO_REUSEADDR, @One, SizeOf(One));
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := 0;
  Addr.sin_addr.s_addr := htonl($7F000001);
  AssertEquals('bind', 0, fpBind(FListenFd, @Addr, SizeOf(Addr)));
  AssertEquals('listen', 0, fpListen(FListenFd, 8));
  FillChar(Addr, SizeOf(Addr), 0);
  Len := SizeOf(Addr);
  AssertEquals('getsockname', 0, fpGetSockName(FListenFd, @Addr, @Len));
  FPort := ntohs(Addr.sin_port);
end;

function TDbOutboundTest.DeadPort: Word;
var
  Fd: Integer;
  Addr: TInetSockAddr;
  Len: TSockLen;
begin
  Result := 0;
  Fd := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Fd < 0 then
    Exit;
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := 0;
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpBind(Fd, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Fd);
    Exit;
  end;
  FillChar(Addr, SizeOf(Addr), 0);
  Len := SizeOf(Addr);
  if fpGetSockName(Fd, @Addr, @Len) = 0 then
    Result := ntohs(Addr.sin_port);
  fpClose(Fd);
end;

function TDbOutboundTest.ConfigForPort(APort: Word): TDbOutboundConfig;
begin
  Result := DefaultDbOutboundConfig;
  Result.Host := '127.0.0.1';
  Result.Port := APort;
  Result.User := 'user';
  Result.Password := 'pencil';
  Result.Database := 'test';
  { Short, so a silent server fails the test quickly rather than in five
    seconds. }
  Result.ConnectTimeoutMs := 300;
  Result.QueryTimeoutMs := 300;
end;

procedure TDbOutboundTest.TearDown;
begin
  if FListenFd >= 0 then
  begin
    fpClose(FListenFd);
    FListenFd := -1;
  end;
  inherited TearDown;
end;

procedure TDbOutboundTest.AnEmptyHostFailsImmediately;
var
  Cfg: TDbOutboundConfig;
  Call: TDbOutbound;
begin
  Cfg := DefaultDbOutboundConfig;
  Cfg.Host := '';
  Call := TDbOutbound.Create(Cfg, 'SELECT 1', []);
  try
    AssertEquals('failed', Ord(dbsFailed), Ord(Call.State));
    AssertTrue('with a reason', Call.Error <> '');
    AssertEquals('no socket', -1, Call.Socket);
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.AnUnresolvableHostFailsWithAReason;
var
  Cfg: TDbOutboundConfig;
  Call: TDbOutbound;
begin
  Cfg := DefaultDbOutboundConfig;
  Cfg.Host := 'no-such-host.invalid';
  Call := TDbOutbound.Create(Cfg, 'SELECT 1', []);
  try
    { A name that does not resolve is a DIFFERENT failure from a timeout -
      retrying it is pointless, so the caller must be able to tell. }
    AssertEquals('failed', Ord(dbsFailed), Ord(Call.State));
    AssertTrue('names the host', Pos('no-such-host.invalid', Call.Error) > 0);
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.ARefusedConnectionFailsWithAReason;
var
  Call: TDbOutbound;
  Budget: Int64;
  St: TOutboundState;
begin
  Call := TDbOutbound.Create(ConfigForPort(DeadPort), 'SELECT 1', []);
  try
    Budget := Int64(GetTickCount64) + 2000;
    repeat
      St := Call.Step;
      if St <> osPending then
        Break;
      if Int64(GetTickCount64) > Budget then
        Break;
      Sleep(2);
    until False;
    AssertEquals('the call failed', Ord(osFailed), Ord(St));
    { The engine's own message is preserved, and here the "engine" is the
      kernel's refusal. Either way it must SAY something. }
    AssertTrue('with a reason', Call.Error <> '');
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.CloseIsIdempotent;
var
  Call: TDbOutbound;
begin
  { A destructor may run on a call that never connected, and the reactor may
    close after a failure and again on shutdown. }
  Call := TDbOutbound.Create(ConfigForPort(DeadPort), 'SELECT 1', []);
  try
    Call.Close;
    Call.Close;
    AssertEquals('still closed', -1, Call.Socket);
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.StepReturnsWhileTheServerIsSilent;
var
  Call: TDbOutbound;
  St: TOutboundState;
  Elapsed: Int64;
begin
  { THE PROPERTY THIS UNIT EXISTS FOR. The listener accepts and says NOTHING,
    so a Step that looped until ReadyForQuery would sit here for the query
    timeout. A correct one returns at once, still pending. }
  OpenListener;
  Call := TDbOutbound.Create(ConfigForPort(FPort), 'SELECT 1', []);
  try
    AssertTrue('the call is not already finished',
      Call.State in [dbsConnecting, dbsSending, dbsReading]);
    Elapsed := GetTickCount64;
    St := Call.Step;
    Elapsed := GetTickCount64 - Elapsed;
    AssertEquals('still pending after one step', Ord(osPending), Ord(St));
    AssertTrue('and it returned promptly (' + IntToStr(Elapsed) + ' ms)',
      Elapsed < 150);
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.ASilentServerTimesOut;
var
  Call: TDbOutbound;
  St: TOutboundState;
  Budget: Int64;
begin
  { A server that accepts and never answers must end in FAILURE at the
    deadline, not stay pending for ever. That is the ceiling IOutboundCall
    documents: -1 for ever is a spin. }
  OpenListener;
  Call := TDbOutbound.Create(ConfigForPort(FPort), 'SELECT 1', []);
  try
    Budget := Int64(GetTickCount64) + 3000;
    repeat
      St := Call.Step;
      if St <> osPending then
        Break;
      if Int64(GetTickCount64) > Budget then
        Break;
      Sleep(2);
    until False;
    AssertEquals('failed at the deadline', Ord(osFailed), Ord(St));
    AssertTrue('and says it timed out', Pos('timed out', Call.Error) > 0);
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.NeedsWriteIsTrueUntilTheQueryIsSent;
var
  Call: TDbOutbound;
begin
  { The connection has to be written to first - the startup message, then the
    query - so NeedsWrite is True until the exchange is waiting on the server.
    A call that reported READ immediately would be watched for the wrong event
    and stall. }
  OpenListener;
  Call := TDbOutbound.Create(ConfigForPort(FPort), 'SELECT 1', []);
  try
    AssertTrue('write first', Call.NeedsWrite);
    AssertTrue('and there is a socket to watch', Call.Socket >= 0);
  finally
    Call.Free;
  end;
end;

procedure TDbOutboundTest.TakeResultIsFalseUntilDone;
var
  Call: TDbOutbound;
  Status: Word;
  Body: string;
begin
  OpenListener;
  Call := TDbOutbound.Create(ConfigForPort(FPort), 'SELECT 1', []);
  try
    { Before the exchange finishes there is no result to take, and saying so
      is what stops a caller reading a half-filled row set. }
    AssertFalse('nothing to take yet', Call.TakeResult(Status, Body));
    AssertEquals('status untouched', 0, Status);
  finally
    Call.Free;
  end;
end;

initialization
  RegisterTest(TDbOutboundTest);
end.
