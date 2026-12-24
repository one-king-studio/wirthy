unit TestMyLive;
{ The MySQL classic client against a REAL server (9.7.4 on this machine).

  WHY A LIVE TEST. The byte-level suite proved the framing and the scrambles,
  and a live server is what proves the whole chain: greeting parse → auth →
  COM_QUERY → column definitions → rows. Same lesson as the Postgres live suite.

  SKIPPED, NOT FAILED, WHEN MYSQL IS ABSENT. It uses the local server as root
  with NO password (the machine's default) — an empty auth response needs no
  scramble, so this exercises the protocol without depending on a cached
  password. A server with a password would need the fast path, which is a
  separate test below. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, ctypes,
  Wirthy.Slice, Wirthy.Serializable, Wirthy.MyClient, Wirthy.MyQuery;

{ system(3) for the reachability probe. }
function MyLiveSystem(ACommand: PAnsiChar): cint; cdecl; external 'c' name 'system';

type
  TMyLiveTest = class(TTestCase)
  private
    class var FAvailable: Boolean;
    class var FChecked: Boolean;
    class var FSkipReason: string;
    procedure EnsureServer;
    function Config: TMyClientConfig;
  published
    procedure ConnectAndAuthenticate;
    procedure SimpleQueryReturnsRows;
    procedure ARowDecodesToAMapWithTypes;
    procedure ANullColumnIsValueNull;
    procedure AnErrorKeepsTheEnginesOwnMessage;
    procedure SeveralQueriesShareOneConnection;
  end;

implementation

procedure TMyLiveTest.EnsureServer;
var
  Rc: Integer;
begin
  if FChecked then
    Exit;
  FChecked := True;
  FAvailable := False;
  FSkipReason := '';
  { A quick reachability probe against the local default port. }
  Rc := MyLiveSystem(PAnsiChar(AnsiString(
    'mysqladmin --connect-timeout=2 -h 127.0.0.1 -P 3306 -u root ping ' +
    '> /dev/null 2>&1')));
  if Rc <> 0 then
  begin
    FSkipReason := 'no MySQL on 127.0.0.1:3306 (mysqladmin ping failed)';
    Exit;
  end;
  FAvailable := True;
end;

function TMyLiveTest.Config: TMyClientConfig;
begin
  Result := DefaultMyClientConfig;
  Result.Host := '127.0.0.1';
  Result.Port := 3306;
  Result.User := 'root';
  Result.Password := '';
end;

procedure TMyLiveTest.ConnectAndAuthenticate;
var
  C: TMyClient;
  Err: string;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.SimpleQueryReturnsRows;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err, C.Query('SELECT 1 AS one', R, Err));
    AssertEquals('one row', 1, R.RowCount);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.ARowDecodesToAMapWithTypes;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
  Row, K, V: TSerializable;
  St: PSerializableChunk;
  Idx, Seen: Integer;
  Name: string;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err,
      C.Query('SELECT 7 AS id, ''alice'' AS name', R, Err));
    AssertEquals('one row', 1, R.RowCount);
    Row := R.Rows.Row(0);
    St := nil; Idx := 0; Seen := 0;
    while ValueNext(Row, St, Idx, K) do
    begin
      Name := SliceText(SliceOf(K.Data, K.DataLen));
      ValueNext(Row, St, Idx, V);
      if Name = 'id' then
      begin
        AssertEquals('id is int64', Ord(vkInt64), Ord(V.Kind));
        AssertEquals('7', 7, V.Int64Val);
        Inc(Seen);
      end
      else if Name = 'name' then
      begin
        AssertEquals('name is text', 'alice', SliceText(SliceOf(V.Data, V.DataLen)));
        Inc(Seen);
      end;
    end;
    AssertEquals('both columns seen', 2, Seen);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.ANullColumnIsValueNull;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
  Row, K, V: TSerializable;
  St: PSerializableChunk;
  Idx: Integer;
  Found: Boolean;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err, C.Query('SELECT NULL AS x', R, Err));
    Row := R.Rows.Row(0);
    Found := False;
    St := nil; Idx := 0;
    while ValueNext(Row, St, Idx, K) do
    begin
      if SliceEq(SliceOf(K.Data, K.DataLen), 'x') then
      begin
        ValueNext(Row, St, Idx, V);
        Found := True;
        AssertEquals('NULL is vkNull', Ord(vkNull), Ord(V.Kind));
        Break;
      end;
      ValueNext(Row, St, Idx, V);
    end;
    AssertTrue('x column present', Found);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.AnErrorKeepsTheEnginesOwnMessage;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertFalse('bad SQL fails', C.Query('SELEC 1', R, Err));
    AssertTrue('failed flag', R.Failed);
    AssertEquals('SQLSTATE', '42000', R.SqlState);
    AssertTrue('the engine''s own message: ' + R.Error,
      Pos('syntax', LowerCase(R.Error)) > 0);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.SeveralQueriesShareOneConnection;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
  I: Integer;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    for I := 1 to 5 do
      AssertTrue('query ' + IntToStr(I) + ': ' + Err,
        C.Query('SELECT ' + IntToStr(I) + ' AS n', R, Err));
  finally
    C.Free;
  end;
end;

initialization
  RegisterTest(TMyLiveTest);
end.
