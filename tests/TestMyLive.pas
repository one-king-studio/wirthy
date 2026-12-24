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
  Classes, SysUtils, fpcunit, testregistry, ctypes, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.Serializable, Wirthy.MyClient, Wirthy.MyQuery,
  Wirthy.MyProtocol, Wirthy.MyConn, Wirthy.NetTlsClient;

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
    procedure APreparedStatementBindsParameters;
    procedure ABoundParameterWithAQuoteSurvives;
    procedure ConnectOverTls;
    procedure FullAuthOverPlaintextUsesTheRsaExchange;
    { THE STATE MACHINE OVER TLS, against the real server. The in-memory tests
      in Wirthy.MyConn.Test drive it against a peer session; only this drives
      the whole chain against MySQL 9.7.4 - and the live suite until now
      exercised the BLOCKING client only. }
    procedure TheStateMachineCompletesAHandshakeOverTls;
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

procedure TMyLiveTest.APreparedStatementBindsParameters;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
  StmtId: LongWord;
  Params: Integer;
  T: array[0..1] of Byte;
  V: array[0..1] of AnsiString;
  N: array[0..1] of Boolean;
  Row, K, Val: TSerializable;
  St: PSerializableChunk;
  Idx: Integer;
  Name: string;
  SawId, SawName: Boolean;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Prepare: ' + Err,
      C.Prepare('SELECT ? AS id, ? AS name', StmtId, Params, Err));
    AssertEquals('two parameters', 2, Params);
    T[0] := MyTypeLongLong; T[1] := MyTypeVarString;
    V[0] := AnsiChar(42) + StringOfChar(#0, 7);
    V[1] := 'alice';
    N[0] := False; N[1] := False;
    AssertTrue('Execute: ' + Err, C.Execute(StmtId, T, V, N, R, Err));
    AssertEquals('one row', 1, R.RowCount);

    Row := R.Rows.Row(0);
    St := nil; Idx := 0;
    SawId := False; SawName := False;
    while ValueNext(Row, St, Idx, K) do
    begin
      Name := SliceText(SliceOf(K.Data, K.DataLen));
      ValueNext(Row, St, Idx, Val);
      if Name = 'id' then
      begin
        AssertEquals('id is int64', Ord(vkInt64), Ord(Val.Kind));
        AssertEquals('42', 42, Val.Int64Val);
        SawId := True;
      end
      else if Name = 'name' then
      begin
        AssertEquals('name', 'alice', SliceText(SliceOf(Val.Data, Val.DataLen)));
        SawName := True;
      end;
    end;
    AssertTrue('both columns seen', SawId and SawName);
    C.CloseStatement(StmtId);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.ABoundParameterWithAQuoteSurvives;
var
  C: TMyClient;
  Err: string;
  R: TMyResult;
  StmtId: LongWord;
  Params: Integer;
  T: array[0..0] of Byte;
  V: array[0..0] of AnsiString;
  N: array[0..0] of Boolean;
  Row, K, Val: TSerializable;
  St: PSerializableChunk;
  Idx: Integer;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  C := TMyClient.Create(Config);
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Prepare: ' + Err,
      C.Prepare('SELECT ? AS v', StmtId, Params, Err));
    { THE SECURITY BOUNDARY, against a real server: a value that would break an
      INTERPOLATED query (a quote) travels in COM_STMT_EXECUTE and comes back
      intact. An implementation that built the SQL by concatenation would fail
      this - either a syntax error or a truncated value. }
    T[0] := MyTypeVarString;
    V[0] := 'it''s a test';
    N[0] := False;
    AssertTrue('Execute: ' + Err, C.Execute(StmtId, T, V, N, R, Err));
    AssertEquals('one row', 1, R.RowCount);
    Row := R.Rows.Row(0);
    St := nil; Idx := 0;
    while ValueNext(Row, St, Idx, K) do
    begin
      ValueNext(Row, St, Idx, Val);
      AssertEquals('the quote survived', 'it''s a test',
        SliceText(SliceOf(Val.Data, Val.DataLen)));
    end;
    C.CloseStatement(StmtId);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.ConnectOverTls;
var
  C: TMyClient;
  Cfg: TMyClientConfig;
  Err: string;
  R: TMyResult;
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;
  Cfg := Config;
  { THE SSLREQUEST PATH: an SSLRequest goes out on the plaintext socket, the
    socket is wrapped, and the handshake response is sent over TLS with
    sequence 2. Root has no password, so no full-auth step is needed here. }
  Cfg.UseTls := True;
  Cfg.TlsPolicy := InsecureTlsClientPolicy;
  C := TMyClient.Create(Cfg);
  try
    AssertTrue('Open over TLS: ' + Err, C.Open(Err));
    AssertTrue('Query over TLS: ' + Err, C.Query('SELECT 1 AS one', R, Err));
    AssertEquals('one row', 1, R.RowCount);
  finally
    C.Free;
  end;
end;

procedure TMyLiveTest.FullAuthOverPlaintextUsesTheRsaExchange;
var
  C: TMyClient;
  Cfg: TMyClientConfig;
  Err: string;
  R: TMyResult;
  Rc: Integer;
const
  User = 'wirthy_rsa';
  Pass = 'pencil';
begin
  Err := '';
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;

  { A PASSWORD USER, and a COLD password cache.

    Both are necessary: caching_sha2_password finishes in one round trip (0x03)
    once the server has the password cached, and none of the RSA exchange runs.
    FLUSH PRIVILEGES empties the cache - it is what makes the next connection
    demand full auth.

    The user is created here rather than assumed, so the test says what it needs
    instead of depending on whatever happens to be in mysql.user. }
  Rc := MyLiveSystem(PAnsiChar(AnsiString(
    'mysql -h 127.0.0.1 -P 3306 -u root -e "CREATE USER IF NOT EXISTS ''' +
    User + '''@''%'' IDENTIFIED BY ''' + Pass + '''; ' +
    'GRANT ALL ON *.* TO ''' + User + '''@''%''; FLUSH PRIVILEGES;" ' +
    '> /dev/null 2>&1')));
  if Rc <> 0 then
  begin
    Ignore('cannot create the RSA test user (root access needed)');
    Exit;
  end;

  Cfg := Config;
  Cfg.User := User;
  Cfg.Password := Pass;
  { TLS OFF - that is the whole point. This is the plaintext path. }
  Cfg.UseTls := False;
  C := TMyClient.Create(Cfg);
  try
    AssertTrue('Open via the RSA public-key exchange: ' + Err, C.Open(Err));
    { A QUERY, not only the handshake: the encrypted password has to be
      ACCEPTED, and the only proof of that is a statement that returns a row. }
    AssertTrue('Query after the RSA exchange: ' + Err,
      C.Query('SELECT current_user() AS u', R, Err));
    AssertEquals('one row', 1, R.RowCount);
  finally
    C.Free;
  end;
end;

function ConnectBlockingTo(const AHost: string; APort: Word): Integer;
var
  Addr: TInetSockAddr;
  Fd: Integer;
begin
  Result := -1;
  Fd := fpSocket(AF_INET, SOCK_STREAM, 0);
  if Fd < 0 then
    Exit;
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(APort);
  Addr.sin_addr.s_addr := htonl($7F000001);
  if fpConnect(Fd, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(Fd);
    Exit;
  end;
  Result := Fd;
end;

{ Write every byte. Loop rather than assume one send takes it all: a TLS flight
  can be larger than a socket buffer. }
function SendAllTo(AFd: Integer; const AData: AnsiString;
  out AErr: string): Boolean;
var
  Sent, N: Integer;
begin
  Result := False;
  AErr := '';
  Sent := 0;
  while Sent < Length(AData) do
  begin
    N := fpSend(AFd, PAnsiChar(@AData[Sent + 1]), Length(AData) - Sent, 0);
    if N <= 0 then
    begin
      AErr := 'cannot send to the server';
      Exit;
    end;
    Inc(Sent, N);
  end;
  Result := True;
end;

{ ONE STEP OF THE PUMP: feed whatever the socket has to the state machine, and
  send back everything it produces. This is what a reactor does around
  OnData/TakeOutput - written flat here so the test needs no reactor. }
function PumpOnce(AFd: Integer; AConn: TMyConn; out AErr: string): Boolean;
var
  Buf: array[0..16383] of Byte;
  Out_: AnsiString;
  N: Integer;
  Fds: array[0..0] of TPollFd;
begin
  Result := False;
  AErr := '';
  Fds[0].fd := AFd;
  Fds[0].events := POLLIN;
  Fds[0].revents := 0;
  if FpPoll(@Fds[0], 1, 5000) <= 0 then
  begin
    AErr := 'timed out waiting for the server';
    Exit;
  end;
  N := fpRecv(AFd, @Buf[0], SizeOf(Buf), 0);
  if N <= 0 then
  begin
    AErr := 'the server closed the connection';
    Exit;
  end;
  { FeedBytes takes ANY slice - a whole packet, half a packet, TLS ciphertext -
    and returns every byte to write. }
  Out_ := AConn.FeedBytes(@Buf[0], PtrUInt(N));
  if Out_ = '' then
    Exit(True);
  Result := SendAllTo(AFd, Out_, AErr);
end;

procedure TMyLiveTest.TheStateMachineCompletesAHandshakeOverTls;
var
  Cfg: TMyConnConfig;
  Conn: TMyConn;
  Fd: Integer;
  Err, QueryBytes: string;
  I: Integer;
begin
  EnsureServer;
  if not FAvailable then begin Ignore('MySQL not available: ' + FSkipReason); Exit; end;

  Fd := ConnectBlockingTo('127.0.0.1', 3306);
  AssertTrue('connected to MySQL', Fd >= 0);
  Cfg.Host := '127.0.0.1';
  Cfg.User := 'root';
  Cfg.Password := '';
  Cfg.Database := '';
  Cfg.Slot := 1;
  Cfg.Wake := nil;
  { TLS ON. Root has no password, so no full-auth step - what this proves is the
    TLS path of the STATE MACHINE against a real server: SSLRequest, the
    handshake inside the state machine, then the encrypted handshake response
    and the encrypted reply. }
  Cfg.UseTls := True;
  Cfg.TlsPolicy := InsecureTlsClientPolicy;

  Conn := TMyConn.Create(Cfg);
  try
    Err := Conn.Start;
    AssertEquals('MySQL speaks first: nothing to send', 0, Length(Err));

    { Pump until the connection is ready or fails. The greeting arrives first
      and the state machine answers with SSLRequest + ClientHello. }
    I := 0;
    while (I < 60) and (Conn.State <> mcReady) and (Conn.State <> mcFailed) do
    begin
      if not PumpOnce(Fd, Conn, Err) then
      begin
        Fail('the exchange stalled: ' + Err + ' (state ' + IntToStr(Ord(Conn.State)) + ')');
        Break;
      end;
      Inc(I);
    end;
    if Conn.State = mcFailed then
      Fail('the state machine failed: ' + Conn.ErrorText);
    AssertEquals('ready over TLS', Ord(mcReady), Ord(Conn.State));

    { A QUERY through the state machine, to prove the session is usable and not
      only handshaken. Query parks; the wake fires on the EOF after the rows.

      Query RETURNS the bytes to write - it does not send them - so they go out
      here. Forgetting this is a 5-second timeout in the pump and looks exactly
      like a broken TLS path. }
    QueryBytes := Conn.Query('SELECT 1 AS one');
    AssertTrue('the query was framed', Length(QueryBytes) > 0);
    if not SendAllTo(Fd, QueryBytes, Err) then
      Fail('cannot send the query: ' + Err);
    I := 0;
    while (I < 60) and (Conn.State = mcQuerySent) do
    begin
      if not PumpOnce(Fd, Conn, Err) then
      begin
        Fail('the query stalled: ' + Err);
        Break;
      end;
      Inc(I);
    end;
    if Conn.State = mcFailed then
      Fail('the query failed: ' + Conn.ErrorText);
    AssertEquals('one row over TLS', 1, Conn.Results.RowCount);
  finally
    Conn.Free;
    fpClose(Fd);
  end;
end;

initialization
  RegisterTest(TMyLiveTest);
end.
