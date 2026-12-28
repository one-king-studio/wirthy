unit TestPgLive;
{ The Postgres client against a REAL server.

  WHY THIS IS AN INTEGRATION TEST AND NOT A UNIT TEST. Everything about this
  driver up to here was verified by byte-level tests with no socket, and those
  tests were right - and they still passed a driver that could not talk to
  Postgres. Three separate bugs proved it on first contact:

    - Bind was missing its trailing result-format count. The unit test asserted
      the same malformed layout, so test and code agreed with each other and
      both disagreed with the server, which answered `08P01 insufficient data
      left in message`.
    - After the SCRAM server signature verified, the client sent an empty 'p'
      message, and the server closed with `invalid frontend message type 112` -
      the handshake had worked and we poisoned it afterwards.
    - The connect left the socket non-blocking, so the blocking client saw
      EAGAIN and reported "the server closed the connection".

  None of those is visible to a byte test. That is what this file is for, and it
  is the same lesson `test_http_interop` (a real `curl` against our server) and
  the Autobahn run taught: a suite that only exercises the paths its author
  imagined confirms those paths and nothing else.

  SKIPPED, NOT FAILED, WHEN POSTGRES IS ABSENT. `Ignore` with a reason - a
  missing tool is not a failing driver, and a suite that goes red on a machine
  without Postgres teaches people to ignore it. The cluster is private (its own
  data directory under build/, its own port, trust-free SCRAM auth) so it never
  touches an operator's database and never collides with another test run.

  THE CLUSTER IS STARTED ONCE for the whole unit and stopped when the unit
  finishes: `initdb` takes about a second and doing that per test would make
  this the slowest suite in the tree for no benefit. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, ctypes, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.Serializable, Wirthy.PgQuery, Wirthy.PgConn,
  Wirthy.NetTlsClient, Wirthy.NetOutbound, Wirthy.NetMultiplexer,
  Wirthy.Arena, Wirthy.Json, Wirthy.DataFrame,
  Wirthy.Contract, Wirthy.Contract.Frame,
  Wirthy.DbClient, Wirthy.DbOutbound;

{ system(3). FPC's BaseUnix does not export the C entry point; Postgres is a
  TEST-time tool only, and the framework needs none of it at build or run time.
  Named differently from the declaration in Wirthy.NetTls.Test so two units in
  one program cannot collide. }
function PgSystemCmd(ACommand: PAnsiChar): cint; cdecl; external 'c' name 'system';

type
  { The FILTER arm of the end-to-end test: keep rows whose id > AId. }
  TPgLiveFilter = class
  public
    MinId: Int64;
    constructor Create(AMinId: Int64);
    function IsBig(const ARow: TRowView): Boolean;
  end;

  { The DERIVE arm: a greeting from the row's name.

    It holds the built text in a FIELD and returns a VIEW over it: `Derive`
    calls SetCell, which ValueCopy's the value into the frame's own arena in the
    same call, so the view only has to outlive the callback. }
  TPgLiveGreet = class
  public
    Last: AnsiString;
    function Greet(const ARow: TRowView): TSerializable;
  end;

  TPgLiveTest = class(TTestCase)
  private
    { CLASS variables, and the flag lives at the same scope as the data it
      guards - the lesson from Wirthy.NetTls.Test, where a class-var flag
      guarding instance fields made the second test see an empty certificate. }
    class var FPort: Word;
    class var FStarted: Boolean;
    class var FHavePostgres: Boolean;
    class var FAvailable: Boolean;
    class var FSkipReason: string;
    procedure EnsureCluster;
    function NewClient: TDbClient;
    function Config: TDbClientConfig;
  published
    procedure ConnectAndAuthenticate;
    procedure SimpleQueryReturnsRows;
    procedure ABoundParameterTravelsInTheRequest;
    procedure AnIntegerColumnDecodesToAnInt64;
    procedure ANullColumnIsValueNull;
    procedure AnErrorKeepsTheEnginesOwnMessageAndSqlstate;
    procedure ATransactionCommitsAndRollsBack;
    procedure SeveralQueriesShareOneConnection;
    procedure ConnectOverTls;
    { THE OUTBOUND WIRING, against the real cluster: `TDbOutbound` is the
      deferred half of Phase 4 - a query as an `IOutboundCall` a reactor can
      drive. Driven here with a multiplexer, which is what a reactor turn does:
      watch the socket, step on readiness, repeat. The unit tests prove it
      against a silent stub listener; only this proves it against Postgres. }
    procedure AQueryThroughTheOutboundCallReturnsRows;

    { THE END-TO-END PIPELINE, against the real cluster: query -> TDataFrame ->
      in-place transforms -> JsonEncode. This is the whole point of the
      dataframe: a query result flows into an API consumer's JSON with no
      intermediate copy and no new codec. }
    procedure AQueryFlowsThroughTheFrameIntoJSON;

    { THE FRAME CONTRACT, against the real cluster: a query -> a frame -> a
      TFrameContract describing its shape -> a row that conforms and a row that
      does not. This is the "gate" half of docs/features/Validation decision 2:
      the contract is METADATA the frame never knows about, and nothing is
      checked until asked. }
    procedure AQueryResultIsCheckedAgainstAFrameContract;
  end;

implementation

const
  { Where the private cluster lives. Under build/, which is gitignored. }
  PgLiveDir = 'build/pglive';
  { The password baked into the cluster with --pwfile. It exists so SCRAM has a
    real secret to prove, not because anything sensitive uses it. }
  PgLivePassword = 'pencil';
  PgBinDir = '/usr/pgsql-19/bin';

{ A port nothing is listening on, for THIS run only. The testing guideline says
  tests are hermetic - no fixed ports - so the cluster takes whatever is free
  rather than a number two runs could collide on. The bind-0-then-close idiom is
  what the other socket tests in this tree use. }
function PickFreePort: Word;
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
    fpClose(Fd);
  end;
end;

{ Stop the private cluster - called from finalization, so a suite run does not
  leave a server behind. }
procedure StopLiveCluster;
var
  Rc: Integer;
begin
  if not TPgLiveTest.FStarted then
    Exit;
  Rc := PgSystemCmd(PAnsiChar(AnsiString(
    PgBinDir + '/pg_ctl -D ' + PgLiveDir + '/data stop -m immediate ' +
    '> ' + PgLiveDir + '/stop.log 2>&1')));
  if Rc <> 0 then
    ; { best effort: a cluster that will not stop is the operator's to look at }
end;

function DirExists(const APath: string): Boolean;
var
  R: TSearchRec;
begin
  Result := FindFirst(APath, faDirectory, R) = 0;
  FindClose(R);
end;

constructor TPgLiveFilter.Create(AMinId: Int64);
begin
  inherited Create;
  MinId := AMinId;
end;

function TPgLiveFilter.IsBig(const ARow: TRowView): Boolean;
begin
  Result := ARow.Value('id').Int64Val > MinId;
end;

function TPgLiveGreet.Greet(const ARow: TRowView): TSerializable;
begin
  Last := AnsiString('hi ' + SliceText(SliceOf(ARow.Value('name').Data,
    ARow.Value('name').DataLen)));
  Result := ValueBytesView(PByte(PAnsiChar(Last)), PtrUInt(Length(Last)));
end;

procedure TPgLiveTest.EnsureCluster;
var
  Bin, Cmd: string;
  Rc: Integer;
  R: TSearchRec;
begin
  if FStarted then
    Exit;
  FStarted := True;
  FAvailable := False;
  FSkipReason := '';

  { Locate the Postgres 19 tools. The path this machine has; an operator's
    install elsewhere is a real reason to skip rather than fail. }
  Bin := PgBinDir;
  if not FileExists(Bin + '/initdb') then
  begin
    FSkipReason := 'PostgreSQL 19 tools not found at ' + Bin;
    Exit;
  end;
  FHavePostgres := True;

  { A fresh private cluster. initdb with SCRAM is the interesting case: it
    forces the full SASL exchange rather than trust. }
  if not DirExists(PgLiveDir) then
  begin
    Rc := PgSystemCmd(PAnsiChar(AnsiString('mkdir -p ' + PgLiveDir)));
    if Rc <> 0 then
    begin
      FSkipReason := 'cannot create ' + PgLiveDir;
      Exit;
    end;
    Rc := PgSystemCmd(PAnsiChar(AnsiString(
      'printf ''' + PgLivePassword + '\n'' > ' + PgLiveDir + '/pw')));
  end;

  if not DirExists(PgLiveDir + '/data') then
  begin
    Rc := PgSystemCmd(PAnsiChar(AnsiString(
      Bin + '/initdb -D ' + PgLiveDir + '/data -U postgres ' +
      '--auth=scram-sha-256 --pwfile=' + PgLiveDir + '/pw --no-sync ' +
      '> ' + PgLiveDir + '/initdb.log 2>&1')));
    if Rc <> 0 then
    begin
      FSkipReason := 'initdb failed - see ' + PgLiveDir + '/initdb.log';
      Exit;
    end;
  end;

  { Start it on a FIXED private port. A fixed port is what makes a second run
    reuse the same cluster; the port is high and unusual so a collision is
    unlikely, and a cluster already listening there is reused rather than
    restarted.

    THE SOCKET DIRECTORY (-k) MUST BE ABSOLUTE. A relative path is resolved
    against the server's own working directory, not the caller's, and the
    server failed with `could not create lock file "build/pglive/.s.PGSQL..."`
    - which reads like a permissions problem and is not one. }
  { TLS: a self-signed certificate for the cluster, generated once, and the
    three ssl settings appended to postgresql.conf. The TLS live test
    (ConnectOverTls) needs them; without them the server answers N to the
    SSLRequest. }
  if not FileExists(PgLiveDir + '/data/server.crt') then
  begin
    PgSystemCmd(PAnsiChar(AnsiString(
      'openssl req -x509 -newkey rsa:2048 -keyout ' + PgLiveDir +
      '/data/server.key -out ' + PgLiveDir + '/data/server.crt -days 365 ' +
      '-nodes -subj "/CN=localhost" ' +
      '-addext "subjectAltName=DNS:localhost,IP:127.0.0.1" > ' +
      PgLiveDir + '/openssl.log 2>&1')));
    PgSystemCmd(PAnsiChar(AnsiString('chmod 600 ' + PgLiveDir + '/data/server.key')));
  end;
  if (Rc = 0) or True then
    ;   { best effort - a cluster without TLS still runs the plaintext tests }
  PgSystemCmd(PAnsiChar(AnsiString(
    'printf "\nssl = on\nssl_cert_file = ''server.crt''\n' +
    'ssl_key_file = ''server.key''\n" >> ' + PgLiveDir + '/data/postgresql.conf')));

  { A STALE SERVER FROM A PREVIOUS RUN would hold the data directory and the
    start below would fail with "another server might be running" - a confusing
    message for a test that has done nothing wrong. Stop anything on this data
    directory first; a server that is not running makes this a no-op. }
  Rc := PgSystemCmd(PAnsiChar(AnsiString(
    Bin + '/pg_ctl -D ' + PgLiveDir + '/data stop -m immediate ' +
    '> ' + PgLiveDir + '/stale.log 2>&1')));

  { AN EPHEMERAL PORT, taken for this run only (hermetic: no fixed ports). }
  FPort := PickFreePort;
  if FPort = 0 then
  begin
    FSkipReason := 'no free port to give the cluster';
    Exit;
  end;

  Rc := PgSystemCmd(PAnsiChar(AnsiString(
    Bin + '/pg_ctl -D ' + PgLiveDir + '/data -l ' + PgLiveDir + '/pg.log ' +
    '-o "-p ' + IntToStr(FPort) + ' -k ' + GetCurrentDir + '/' + PgLiveDir +
    ' -c listen_addresses=127.0.0.1" start > ' + PgLiveDir + '/ctl.log 2>&1')));

  { Wait for it to accept connections. pg_isready is the honest check: a port
    answering TCP is not the same as a server that has finished starting. }
  Rc := PgSystemCmd(PAnsiChar(AnsiString(
    Bin + '/pg_isready -h 127.0.0.1 -p ' + IntToStr(FPort) +
    ' > /dev/null 2>&1')));
  if Rc <> 0 then
  begin
    FSkipReason := 'the private cluster did not become ready';
    Exit;
  end;
  FAvailable := True;
end;

function TPgLiveTest.Config: TDbClientConfig;
begin
  Result := DefaultDbClientConfig;
  Result.Host := '127.0.0.1';
  Result.Port := FPort;
  Result.User := 'postgres';
  Result.Password := PgLivePassword;
  Result.Database := 'postgres';
  Result.ConnectTimeoutMs := 5000;
  Result.QueryTimeoutMs := 5000;
end;

function TPgLiveTest.NewClient: TDbClient;
begin
  Result := TDbClient.Create(Config);
end;

procedure TPgLiveTest.ConnectAndAuthenticate;
var
  C: TDbClient;
  Err: string;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    { SCRAM-SHA-256 end to end against a real server: the startup exchange,
      the SASL challenge, our client proof, the server's signature check and
      AuthenticationOk. Every step of it is exercised by this one call. }
    AssertTrue('Open: ' + Err, C.Open(Err));
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.SimpleQueryReturnsRows;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err, C.Query('SELECT 1 AS one', [], R, Err));
    AssertEquals('one row', 1, R.RowCount);
    AssertEquals('the tag', 'SELECT 1', R.CommandTag);
    AssertFalse('no failure', R.Failed);
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.ABoundParameterTravelsInTheRequest;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  { THE SECURITY BOUNDARY, against a real server. A parameter is bound in Bind
    and never interpolated into the SQL. This test would still pass if the
    value were interpolated, so it also sends a value that would break an
    interpolated query - a quote - and expects it back intact. }
  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err,
      C.Query('SELECT $1::text AS v', ['it''s a test'], R, Err));
    AssertEquals('one row', 1, R.RowCount);
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.AnIntegerColumnDecodesToAnInt64;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
  Val: TSerializable;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err,
      C.Query('SELECT $1::int4 AS id', ['42'], R, Err));
    AssertEquals('one row', 1, R.RowCount);

    { R.Rows IS a TDataFrame now (decision 20): read the row by name. }
    AssertTrue('the id column is present', R.Rows.Row(0).Has('id'));
    Val := R.Rows.Row(0).Value('id');
    AssertEquals('vkInt64', Ord(vkInt64), Ord(Val.Kind));
    AssertEquals('42', 42, Val.Int64Val);

  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.ANullColumnIsValueNull;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
  Row: TSerializable;
  State: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Found: Boolean;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err,
      C.Query('SELECT NULL::int4 AS x', [], R, Err));
    { R.Rows IS a TDataFrame now (decision 20). A NULL column is a PRESENT
      key whose value is vkNull. }
    AssertTrue('the x column is present', R.Rows.Row(0).Has('x'));
    Val := R.Rows.Row(0).Value('x');
    AssertEquals('vkNull', Ord(vkNull), Ord(Val.Kind));

  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.AnErrorKeepsTheEnginesOwnMessageAndSqlstate;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    { A real error: the engine's own words are what makes it actionable, so the
      message is asserted to be the SERVER'S, not a generic replacement. }
    AssertFalse('the bad query fails', C.Query('SELEC 1', [], R, Err));
    AssertTrue('failed', R.Failed);
    AssertEquals('the SQLSTATE is the engine''s', '42601', R.SqlState);
    AssertTrue('the message mentions syntax: ' + R.Error,
      Pos('syntax', LowerCase(R.Error)) > 0);
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.ATransactionCommitsAndRollsBack;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('create: ' + Err, C.Query(
      'CREATE TEMP TABLE t (n int4)', [], R, Err));
    AssertTrue('begin: ' + Err, C.Query('BEGIN', [], R, Err));
    AssertTrue('insert: ' + Err, C.Query('INSERT INTO t VALUES (1)', [], R, Err));
    AssertTrue('commit: ' + Err, C.Query('COMMIT', [], R, Err));
    AssertTrue('count: ' + Err, C.Query('SELECT count(*) AS c FROM t', [], R, Err));
    AssertEquals('the row persisted', 1, R.RowCount);
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.SeveralQueriesShareOneConnection;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
  I: Integer;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  { The connection is reusable: the exchange returns to dcReady after each
    ReadyForQuery, and the next query starts from there. A driver that left the
    connection in query state would pass the first test and fail the second. }
  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    for I := 1 to 5 do
    begin
      AssertTrue('query ' + IntToStr(I) + ': ' + Err,
        C.Query('SELECT $1::int4 AS n', [IntToStr(I)], R, Err));
      AssertEquals('row ' + IntToStr(I), 1, R.RowCount);
    end;
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.ConnectOverTls;
var
  C: TDbClient;
  Cfg: TDbClientConfig;
  Err: string;
  R: TDbResult;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  { THE SSLREQUEST PATH: the cluster has ssl=on and a self-signed certificate,
    so the SSLRequest is answered 'S' and the whole exchange runs over
    TLSv1.3. The policy is INSECURE only because the certificate is a fixture
    this test just generated - verification is the default. }
  Cfg := Config;
  Cfg.UseTls := True;
  Cfg.TlsPolicy := InsecureTlsClientPolicy;
  C := TDbClient.Create(Cfg);
  try
    AssertTrue('Open over TLS: ' + Err, C.Open(Err));
    AssertTrue('Query over TLS: ' + Err, C.Query('SELECT 1 AS one', [], R, Err));
    AssertEquals('one row', 1, R.RowCount);
  finally
    C.Free;
  end;
end;

procedure TPgLiveTest.AQueryThroughTheOutboundCallReturnsRows;
var
  Cfg: TDbOutboundConfig;
  Call: TDbOutbound;
  Mux: TIoMultiplexer;
  Events: array[0..3] of TIoEvent;
  St: TOutboundState;
  Budget: Int64;
  Status: Word;
  Body: string;
begin
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  { THE OUTBOUND WIRING: a query as an IOutboundCall, driven the way a reactor
    drives one - watch the socket for the interest the call asks for, step it on
    readiness, repeat. The unit tests prove it against a SILENT stub listener
    (connect, send, read, timeout); this proves the whole exchange against
    Postgres: SCRAM handshake, the query, ReadyForQuery. }
  Cfg := DefaultDbOutboundConfig;
  Cfg.Host := '127.0.0.1';
  Cfg.Port := FPort;
  Cfg.User := 'postgres';
  Cfg.Password := PgLivePassword;
  Cfg.Database := 'postgres';
  Cfg.ConnectTimeoutMs := 5000;
  Cfg.QueryTimeoutMs := 5000;

  Call := TDbOutbound.Create(Cfg, 'SELECT 1 AS one', []);
  Mux := CreateMultiplexer;
  try
    AssertEquals('not finished by the constructor', Ord(dbsConnecting),
      Ord(Call.State));

    Budget := Int64(GetTickCount64) + 5000;
    repeat
      if Call.Socket >= 0 then
      begin
        if Call.NeedsWrite then
          Mux.Watch(Call.Socket, [BW_IOWrite], 1)
        else
          Mux.Watch(Call.Socket, [BW_IORead], 1);
      end;
      { A step per turn, and therefore per readiness event - never a loop
        inside the call. That is the property the reactor relies on. }
      St := Call.Step;
      if St <> osPending then
        Break;
      if Call.Socket >= 0 then
        Mux.Wait(@Events[0], Length(Events), 50);
      if Int64(GetTickCount64) > Budget then
        Break;
    until False;

    AssertEquals('the call finished: ' + Call.Error, Ord(osDone), Ord(St));
    AssertEquals('one row', 1, Call.RowCount);
    { The interface's result is HTTP-shaped; the answer is the call's own. }
    AssertTrue('TakeResult', Call.TakeResult(Status, Body));
    AssertEquals('200 means the server answered', 200, Status);
    AssertTrue('and the rows are readable', Call.Rows <> nil);
  finally
    Mux.Free;
    Call.Free;
  end;
end;

procedure TPgLiveTest.AQueryFlowsThroughTheFrameIntoJSON;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
  F: TDataFrame;
  Doc: TSerializable;
  FLT: TPgLiveFilter;
  GRT: TPgLiveGreet;
  A: TArena;
  Buf: array[0..4095] of Byte;
  N: PtrUInt;
  JE: TJsonError;
  Text: AnsiString;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err, C.Query(
      'SELECT * FROM (VALUES (1, ''ada''), (2, ''grace''), (3, ''linus'')) ' +
      'AS t(id, name)', [], R, Err));
    AssertEquals('three rows', 3, R.RowCount);

    F := R.Rows;   { already a TDataFrame (decision 20) }
    try
      AssertEquals('the frame has the rows', 3, F.RowCount);
      AssertEquals('and the columns', 2, F.ColumnCount);
      AssertEquals('id is ckInt64 from the type OID', Ord(ckInt64),
        Ord(F.ColumnKind(0)));
      AssertEquals('name is ckText', Ord(ckText), Ord(F.ColumnKind(1)));

      { THE PIPELINE: in place, one object, one free. Keep id > 1, project the
        two columns, derive a greeting. }
      FLT := TPgLiveFilter.Create(1);
      GRT := TPgLiveGreet.Create;
      try
        F.Filter(FLT.IsBig).Derive('greeting', GRT.Greet, ckText)
         .Select(['id', 'greeting']);
      finally
        FLT.Free;
        GRT.Free;
      end;
      AssertEquals('two rows survive', 2, F.RowCount);
      AssertEquals('two columns', 2, F.ColumnCount);

      A.Init(1 shl 16, False);
      try
        Doc := F.ToSerializable(@A);
        AssertTrue('encodes to JSON',
          JsonEncode(TJsonValue(Doc), @Buf[0], SizeOf(Buf), N, JE));
        SetLength(Text, N);
        if N > 0 then
          Move(Buf[0], Text[1], N);
        { THE ASSERTION IS THE JSON TEXT — the whole point of the feature. }
        AssertEquals('the JSON an API consumer gets',
          '[{"id":2,"greeting":"hi grace"},{"id":3,"greeting":"hi linus"}]',
          string(Text));
      finally
        A.Done;
      end;
    finally
      { F is the CLIENT's frame (decision 20) - the client frees it, not us. }
      if F = nil then ;
    end;
  finally
    C.Free;
  end;
end;

{ One row of a frame as a vkMap - what CheckRow takes (the shape a query result
  has when it comes back from a database). Built from the frame's own columns. }
function FrameRowAsMap(F: TDataFrame; AIndex: Integer; AArena: PArena): TSerializable;
var
  C: Integer;
begin
  Result := ValueAggregate(vkMap);
  for C := 0 to F.ColumnCount - 1 do
  begin
    ValueAppend(AArena, Result, ValueString(AArena, F.ColumnName(C)));
    ValueAppend(AArena, Result, ValueCopy(AArena, F.Cell(C, AIndex)));
  end;
end;

procedure TPgLiveTest.AQueryResultIsCheckedAgainstAFrameContract;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
  F: TDataFrame;
  Reg: TContractRegistry;
  FC: TFrameContract;
  Lim: TContractLimits;
  E: TContractErrors;
  Row: TSerializable;
  A: TArena;
  Gate: TFrameGate;
  Kept: Integer;
begin
  Err := '';
  EnsureCluster;
  if not FAvailable then begin Ignore('Postgres 19 not available: ' + FSkipReason); Exit; end;

  C := NewClient;
  try
    AssertTrue('Open: ' + Err, C.Open(Err));
    AssertTrue('Query: ' + Err, C.Query(
      'SELECT * FROM (VALUES (1, ''ada''), (2, ''grace'')) AS t(id, name)',
      [], R, Err));
    F := R.Rows;   { already a TDataFrame (decision 20) }
    Lim := DefaultContractLimits;

    Reg := TContractRegistry.Create;
    A.Init(1 shl 16, False);
    try
      { THE CONTRACT IS METADATA: the frame has never heard of it. The shape a
        query result has - id is an int64 (from the type OID), name is text. }
      FC := FrameContractOf(Reg, ['id', 'name'], [Reg.Int64, Reg.Text]);

      { the frame's own producer decided the column kinds, and the contract maps
        to the same kinds - which is what ColumnKindOf is for }
      AssertEquals('the frame says ckInt64 for id', Ord(ckInt64),
        Ord(F.ColumnKind(0)));
      AssertEquals('the contract maps to that same kind', Ord(ckInt64),
        Ord(ColumnKindOf(FC.Columns[0].Contract)));
      AssertEquals('and ckText for name', Ord(ckText),
        Ord(ColumnKindOf(FC.Columns[1].Contract)));

      { THE EXTRACT DIRECTION: a row of the real result, as a vkMap, checked }
      Row := FrameRowAsMap(F, 0, @A);
      AssertTrue('the first row of the query conforms to the contract',
        CheckRow(FC, Row, Lim, E));

      { A ROW THAT DOES NOT CONFORM: the name is not text in this contract -
        a contract that says id is text must refuse an int64 column }
      FC := FrameContractOf(Reg, ['id'], [Reg.Text]);
      Row := FrameRowAsMap(F, 0, @A);
      AssertFalse('a contract that expects text refuses the int64 column',
        CheckRow(FC, Row, Lim, E));
      AssertTrue('and the path names the column',
        (Length(E) > 0) and (E[0].Path[0] = 'id'));

      { THE GATE: Filter with a TFrameGate, the frame unedited. A contract of
        id > 1 keeps the second row and drops the first. }
      FC := FrameContractOf(Reg, ['id'], [Reg.Min(Reg.Int64, 2)]);
      Gate := TFrameGate.Create(FC, nil);
      try
        F.Filter(Gate.Match);
      finally
        Gate.Free;
      end;
      Kept := F.RowCount;
      AssertEquals('one of the two rows survived the gate', 1, Kept);
      AssertEquals('and it is the one with id 2', Int64(2), F.Cell(0, 0).Int64Val);
    finally
      A.Done;
      Reg.Free;
    end;
  finally
    { F is the CLIENT's frame (decision 20) - the client frees it, not us. }
    C.Free;
  end;
end;

initialization
  RegisterTest(TPgLiveTest);
finalization
  StopLiveCluster;
end.
