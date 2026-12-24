unit Wirthy.DbClient.Test;
{ The synchronous client's paths that need NO SERVER.

  The happy path is `tests/TestPgLive.pas`, against a real Postgres 19. What is
  tested here is the other half: what the client does when there is no
  connection, when the connect fails, and when it is closed - the paths a CLI
  hits on a typo'd host and that a live test never exercises.

  NO NETWORK BEYOND A CLOSED PORT: the one "connect fails" case binds an
  ephemeral port, closes it, and connects to it. That is a real refusal from the
  kernel with nothing listening - the sandbox-safe way to prove a failure path. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry, BaseUnix, Sockets,
  Wirthy.DbClient;

type
  TDbClientTest = class(TTestCase)
  private
    { A port nothing is listening on: bind 0, read the number, close. }
    function ClosedPort: Word;
    function ConfigFor(APort: Word): TDbClientConfig;
  published
    procedure DefaultsAreSane;
    procedure QueryBeforeOpenIsRefused;
    procedure OpenAgainstAClosedPortFailsWithAReason;
    procedure QueryAfterAFailedOpenIsRefused;
    procedure CloseIsIdempotent;
    procedure AFailedQueryClearsTheResult;
    procedure CloseAfterOpenDoesNotLeak;
  end;

implementation

function TDbClientTest.ClosedPort: Word;
var
  Fd: Integer;
  Addr: TInetSockAddr;
  Len: TSockLen;
begin
  Result := 0;
  Fd := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Fd < 0 then
    Exit;
  try
    FillChar(Addr, SizeOf(Addr), 0);
    Addr.sin_family := AF_INET;
    Addr.sin_port := 0;
    Addr.sin_addr.s_addr := htonl($7F000001);
    if fpBind(Fd, @Addr, SizeOf(Addr)) <> 0 then
      Exit;
    FillChar(Addr, SizeOf(Addr), 0);
    Len := SizeOf(Addr);
    if fpGetSockName(Fd, @Addr, @Len) = 0 then
      Result := ntohs(Addr.sin_port);
  finally
    fpClose(Fd);   { CLOSED before the caller connects, so it is a refusal }
  end;
end;

function TDbClientTest.ConfigFor(APort: Word): TDbClientConfig;
begin
  Result := DefaultDbClientConfig;
  Result.Host := '127.0.0.1';
  Result.Port := APort;
  Result.User := 'postgres';
  Result.Password := 'x';
  Result.Database := 'postgres';
  Result.ConnectTimeoutMs := 500;
  Result.QueryTimeoutMs := 500;
end;

procedure TDbClientTest.DefaultsAreSane;
var
  Cfg: TDbClientConfig;
begin
  Cfg := DefaultDbClientConfig;
  AssertEquals('loopback by default', '127.0.0.1', Cfg.Host);
  AssertEquals('the standard port', 5432, Cfg.Port);
  AssertEquals('a timeout, not zero (which would mean no wait at all)',
    DbClientDefaultTimeoutMs, Cfg.ConnectTimeoutMs);
  AssertEquals('and a query timeout', DbClientDefaultTimeoutMs,
    Cfg.QueryTimeoutMs);
end;

procedure TDbClientTest.QueryBeforeOpenIsRefused;
var
  C: TDbClient;
  R: TDbResult;
  Err: string;
begin
  C := TDbClient.Create(ConfigFor(1));
  try
    AssertFalse('a query before Open fails', C.Query('SELECT 1', [], R, Err));
    AssertEquals('and says why', 'the client is not connected', Err);
    AssertTrue('no rows', R.RowCount = 0);
  finally
    C.Free;
  end;
end;

procedure TDbClientTest.OpenAgainstAClosedPortFailsWithAReason;
var
  C: TDbClient;
  Err: string;
begin
  C := TDbClient.Create(ConfigFor(ClosedPort));
  try
    { A REAL REFUSAL from the kernel: nothing is listening on that port. }
    AssertFalse('Open fails', C.Open(Err));
    AssertTrue('and says which host and port: ' + Err,
      Pos('cannot connect to 127.0.0.1:', Err) = 1);
  finally
    C.Free;
  end;
end;

procedure TDbClientTest.QueryAfterAFailedOpenIsRefused;
var
  C: TDbClient;
  R: TDbResult;
  Err: string;
begin
  C := TDbClient.Create(ConfigFor(ClosedPort));
  try
    AssertFalse('the open failed', C.Open(Err));
    Err := '';
    AssertFalse('so a query is refused too', C.Query('SELECT 1', [], R, Err));
    AssertEquals('for the same reason', 'the client is not connected', Err);
  finally
    C.Free;
  end;
end;

procedure TDbClientTest.CloseIsIdempotent;
var
  C: TDbClient;
begin
  C := TDbClient.Create(ConfigFor(1));
  try
    { A destructor may run on a client that never connected, and a caller may
      close twice; neither may fault. }
    C.Close;
    C.Close;
    AssertTrue('closed', C.Closed);
  finally
    C.Free;
  end;
end;

procedure TDbClientTest.AFailedQueryClearsTheResult;
var
  C: TDbClient;
  R: TDbResult;
  Err: string;
begin
  { A REFUSED QUERY MUST NOT LEAVE A STALE RESULT IN THE OUT-PARAM: a caller
    that checked RowCount without checking the boolean would read the previous
    query's rows. }
  C := TDbClient.Create(ConfigFor(1));
  try
    R.RowCount := 99;
    R.CommandTag := 'STALE';
    R.Error := 'stale error';
    R.SqlState := '00000';
    R.Failed := True;
    C.Query('SELECT 1', [], R, Err);
    AssertEquals('row count cleared', 0, R.RowCount);
    AssertEquals('tag cleared', '', R.CommandTag);
    AssertEquals('error cleared', '', R.Error);
    AssertEquals('sqlstate cleared', '', R.SqlState);
    AssertFalse('failed cleared', R.Failed);
  finally
    C.Free;
  end;
end;

procedure TDbClientTest.CloseAfterOpenDoesNotLeak;
var
  C: TDbClient;
  Err: string;
begin
  { Open against a closed port leaves nothing open; the destructor must free the
    adapter it created and close no descriptor it never had. The leak gate
    (`make test-leak`) is the real assertion here. }
  C := TDbClient.Create(ConfigFor(ClosedPort));
  try
    C.Open(Err);
    C.Close;
    AssertTrue('closed', C.Closed);
  finally
    C.Free;
  end;
end;

initialization
  RegisterTest(TDbClientTest);
end.
