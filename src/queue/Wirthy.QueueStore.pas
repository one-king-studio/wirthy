unit Wirthy.QueueStore;
{ The queue's job log: a SQLite table, the delivery state machine, and nothing
  else (docs/features/Queue/Queue_v1.SPEC.md).

  WHY IT IS A SEPARATE LIBRARY FROM THE CACHE. A cache may evict a key at any
  moment - that is its job. Losing a queued job is data loss, not a cache miss.
  Same substrate (SQLite + WAL), opposite policy.

  THE STATE MACHINE, which is the whole of v1:

      Push  -> ready    (or delayed, when a due time is in the future)
      Pop   -> leased   (attempts + 1, leased_until = now + visibility)
      Ack   -> deleted
      Nack  -> ready | delayed   (or dead at MaxAttempts)
      Reap  -> an expired lease returns to ready - or goes dead at MaxAttempts
               a delayed job whose due time has come becomes ready

  DELIVERY IS AT-LEAST-ONCE: a job is leased, never handed out twice while the
  lease is live, and an unacked job comes back. Exactly-once is out of scope;
  handlers are idempotent.

  ONE CONNECTION BEHIND ONE CRITICAL SECTION. Every operation here is a write
  (Pop leases, Reap updates, Ack deletes), so there is one writer and the read
  side is a count. WAL gives the engine's one-writer/many-readers shape; this
  store does not add a reader pool of its own until the reads justify one -
  ponytail: a reader pool is the upgrade path, and Count is the only read.

  THREADING: the reactor thread must never call SQLite (the cache's decision 4
  holds here too), so the driver parks a connection and runs these calls on a
  work-pool thread. That is why the lock is here and why every public method
  is safe to call from any thread.

  THE CLOCK IS INJECTED, as it is in the cache store: a test advances it
  instead of sleeping, and nothing here reads the wall clock directly.

  Payload and Headers are owned BYTE STRINGS, not slices: a slice points into
  a connection buffer that dies when the handler returns, and a job outlives
  every connection. (The SPEC's sketch types Payload as TSlice; a returned
  slice would dangle, so the store copies and hands back strings.) }

{$mode delphi}{$H+}

interface

uses
  SysUtils, SyncObjs, ctypes, Wirthy.Sqlite;

const
  QueueDefaultMaxPending = 100000;
  QueueDefaultVisibilityMs = 30000;
  QueueDefaultMaxAttempts = 3;
  { The schema this unit brings a database to. The queue has its own file and
    its own user_version - it is not a cache table and must not be mistaken for
    one. }
  QueueSchemaVersion = 3;

type
  { MONOTONIC MILLISECONDS, injectable. Not the wall clock: a lease must not be
    affected by an NTP step, and a test must not sleep. }
  TQueueClockMs = function: Int64 of object;

  { A store with no bound is not a configuration, so a zero takes the default. }
  TQueueStoreConfig = record
    MaxPending: Integer;
    VisibilityMs: Integer;
    MaxAttempts: Integer;
  end;

  TQueueState = (qsReady, qsLeased, qsDelayed, qsAcked, qsDead);

  { ONE JOB. Payload and Headers are the producer's bytes, copied in and copied
    back out - a job outlives every connection. DueAtMs is an absolute
    monotonic deadline (0 = now). Attempts is what the store has handed out:
    Pop increments it. }
  TQueueJob = record
    Id: Int64;
    Queue: string;
    Payload: AnsiString;
    Headers: AnsiString;
    DueAtMs: Int64;
    Attempts: Integer;
  end;

  { qrEmpty is "nothing to pop"; qrFull is the MaxPending refusal; qrTimeout is
    the driver's (a blocking pop whose deadline passed); qrLeaseExpired and
    qrDead are the two ways a job leaves the ready set. }
  TQueueResult = (qrOk, qrEmpty, qrFull, qrTimeout, qrLeaseExpired, qrDead);

  EQueueStore = class(Exception);

  { ONE QUEUE, ONE STORE - and here "one queue" means one database file holding
    every named queue, with `queue` a column. }
  TQueueStore = class
  private
    FDb: Psqlite3;
    FPath: string;
    FClock: TQueueClockMs;
    FLock: TCriticalSection;
    FConfig: TQueueStoreConfig;
    FClockInjected: Boolean;
    { THE PENDING COUNT, kept in O(1). It used to be a SELECT COUNT(*) before
      every Push, and the query cannot seek the (queue, state, due_at) index -
      so a Push was O(n) in the backlog and the queue got slower the fuller it
      got. Measured: 3 us at 0 rows, 592 us at 10,000. Every statement that
      changes what is pending maintains this under FLock, which is already
      held. 'Pending' is ready + leased + delayed: an acked job is deleted and a
      dead letter is never delivered again. }
    FPending: Integer;
    { THE PREPARED-STATEMENT CACHE. Pop prepared two statements per call and
      Push one; prepare+finalize measured 1.55 us EACH, so ~3 us of a 16 us Pop
      was SQL re-compilation. One connection, one thread (under FLock), so the
      cache is a plain array: Prepare returns a cached stmt already reset and
      cleared, and ReleaseStmt puts it back instead of finalizing it. }
    FStmtSql: array of string;
    FStmt: array of Psqlite3_stmt;
    FStmtCount: Integer;
    function NowMs: Int64;
    procedure DbFail(const AWhat: string);
    function Prepare(const ASql: string): Psqlite3_stmt;
    { Return a statement to the cache (it is NOT finalized). }
    procedure ReleaseStmt(ASt: Psqlite3_stmt);
    procedure FinalizeStatements;
    procedure ExecSql(const ASql: string);
    procedure EnsureSchema;
    function PendingCountNow: Integer;
    procedure BindText(St: Psqlite3_stmt; AIndex: cint; const AText: string);
    procedure BindBytes(St: Psqlite3_stmt; AIndex: cint; const AData: AnsiString);
    function ColText(St: Psqlite3_stmt; AIndex: cint): string;
    function ColBytes(St: Psqlite3_stmt; AIndex: cint): AnsiString;
  public
    { AClock nil means GetTickCount64. Opens (or creates) the file and applies
      the schema - a database that cannot be opened is not something to limp
      along with. }
    constructor Create(const APath: string; const AConfig: TQueueStoreConfig;
      AClock: TQueueClockMs = nil);
    destructor Destroy; override;

    { The SPEC's signature: the id is on AJob.Id after the call. }
    function Push(const AJob: TQueueJob): TQueueResult; overload;
    { And the one a caller that needs the id immediately uses. }
    function Push(const AJob: TQueueJob; out AId: Int64): TQueueResult; overload;

    { NON-BLOCKING POP: lease the next ready job of this queue, or qrEmpty.
      AVisibilityMs <= 0 means the configured default. The lease is what makes
      delivery at-least-once: an unacked job returns when it expires. }
    function Pop(const AQueue: string; AVisibilityMs: Integer;
      out AJob: TQueueJob): TQueueResult;

    { DELETE the job - this is the ack. Not "mark it": acked work is gone, and
      that is what makes a reopened store forget it. }
    function Ack(AJobId: Int64): TQueueResult;

    { Give the job back. ARetryAtMs is when it becomes ready again (0 = now).
      At MaxAttempts it goes to the dead-letter state instead and answers
      qrDead. }
    function Nack(AJobId: Int64; ARetryAtMs: Int64): TQueueResult;

    { THE REAPER: expired leases return to ready (or dead-letter at
      MaxAttempts), delayed jobs whose due time has come become ready. Returns
      how many rows it touched. The driver calls this once per turn - the same
      contract the cache's Sweep has; a store nobody reaps keeps a dead
      consumer's job leased forever. ANowMs = 0 uses the clock. }
    function Reap(ANowMs: Int64 = 0): Integer;

    { Jobs waiting for a consumer: ready + leased + delayed. The acked ones are
      deleted; a dead letter is not "pending" - it will never be delivered. }
    function Count: Integer;
    { The same count for ONE queue (QLEN). }
    function CountOfQueue(const AQueue: string): Integer;

    { THE STORE'S CLOCK, public so a host that turns a relative time into an
      absolute deadline uses the SAME one the leases do - a test's injected
      clock and the store's must not be two clocks. }
    function NowMsForHost: Int64;

    { A single job's row, for a test and for an operator surface. False when
      there is no such row. }
    function StateOf(AJobId: Int64; out AState: TQueueState;
      out AAttempts: Integer; out ADueAtMs: Int64): Boolean;

    { PRAGMA journal_mode, READ BACK rather than assumed: SQLite can silently
      refuse WAL (it needs a write lock and cannot be set inside a transaction),
      and "we asked for WAL" is not the same as WAL. The cache's database has
      the same accessor and a test that asserts it; the queue had neither. }
    function JournalMode: string;

    { PRAGMA user_version, read back. Pins the schema this build expects - a
      migration that silently did not run, or a database from a newer build,
      is a unit test failure rather than a surprise in production. }
    function SchemaVersion: Int64;

    property Config: TQueueStoreConfig read FConfig;
    property Path: string read FPath;
  end;

function DefaultQueueStoreConfig: TQueueStoreConfig;

implementation

var
  { A ONE-BYTE STANDING BUFFER so an EMPTY value can be bound as a zero-length
    BLOB. sqlite3_bind_blob with a nil pointer binds SQL NULL instead, which a
    NOT NULL column refuses - and the error text ("NOT NULL constraint failed")
    tells a producer nothing about which argument was empty. }
  GEmptyBlob: Byte = 0;

const
  { The schema. One row per job; the partial index is what makes "the next
    ready job of this queue" a lookup rather than a scan. }
  QueueSchemaSql: array[0..5] of string = (
    'CREATE TABLE IF NOT EXISTS jobs (' +
      'id INTEGER PRIMARY KEY AUTOINCREMENT, ' +
      'queue TEXT NOT NULL, ' +
      'payload BLOB NOT NULL, ' +
      'headers BLOB NOT NULL, ' +
      'state TEXT NOT NULL, ' +
      'due_at INTEGER NOT NULL DEFAULT 0, ' +
      'leased_until INTEGER NOT NULL DEFAULT 0, ' +
      'attempts INTEGER NOT NULL DEFAULT 0)',
    'CREATE INDEX IF NOT EXISTS jobs_ready ON jobs(queue, state, due_at)',
    { THE FIFO INDEX (schema v2). Pop asks for the ready job of a queue in id
      order; with only (queue, state, due_at) the ORDER BY id cannot use the
      index (due_at is a RANGE predicate, so the index is not ordered by id) and
      SQLite sorts EVERY ready job into a temp b-tree first - 7,142 us at
      100,000 ready jobs, measured. (queue, state, id) serves the ORDER BY as a
      plain seek: 5 us. }
    'CREATE INDEX IF NOT EXISTS jobs_fifo ON jobs(queue, state, id)',
    { THE REAPER INDEXES (schema v3). Reap runs once per TURN and its three
      conditional UPDATEs each had no usable index - EXPLAIN said SCAN jobs on
      all three - so with a backlog of N every turn walked the table three
      times. It holds the writer lock while it does, so the scans blocked the
      producer and the consumer too. Measured with the reaper on versus off:
      PUSH 1.8k -> 11.1k, POP+NACK 495 -> 5.2k, BPOP wakeup 1.5ms -> 201us.
      (state, leased_until) serves the two lease statements and (state, due_at)
      the delayed one; both become SEARCH ... USING INDEX. }
    'CREATE INDEX IF NOT EXISTS jobs_leased ON jobs(state, leased_until)',
    'CREATE INDEX IF NOT EXISTS jobs_due ON jobs(state, due_at)',
    'PRAGMA user_version = 3'
  );

  SQliteOk = 0;
  SqLiteRow = 100;
  SqLiteDone = 101;

function DefaultQueueStoreConfig: TQueueStoreConfig;
begin
  Result.MaxPending := QueueDefaultMaxPending;
  Result.VisibilityMs := QueueDefaultVisibilityMs;
  Result.MaxAttempts := QueueDefaultMaxAttempts;
end;

{ ---- text and bytes helpers ---------------------------------------------- }

function StateName(AState: TQueueState): string;
begin
  case AState of
    qsReady:   Result := 'ready';
    qsLeased:  Result := 'leased';
    qsDelayed: Result := 'delayed';
    qsAcked:   Result := 'acked';
    qsDead:    Result := 'dead';
  end;
end;

function StateOfName(const AName: string): TQueueState;
begin
  if AName = 'ready' then Result := qsReady
  else if AName = 'leased' then Result := qsLeased
  else if AName = 'delayed' then Result := qsDelayed
  else if AName = 'acked' then Result := qsAcked
  else Result := qsDead;
end;

constructor TQueueStore.Create(const APath: string;
  const AConfig: TQueueStoreConfig; AClock: TQueueClockMs);
var
  Rc: cint;
  P: PAnsiChar;
begin
  inherited Create;
  FPath := APath;
  FConfig := AConfig;
  if FConfig.MaxPending <= 0 then
    FConfig.MaxPending := QueueDefaultMaxPending;
  if FConfig.VisibilityMs <= 0 then
    FConfig.VisibilityMs := QueueDefaultVisibilityMs;
  if FConfig.MaxAttempts <= 0 then
    FConfig.MaxAttempts := QueueDefaultMaxAttempts;
  FClock := AClock;
  FClockInjected := Assigned(AClock);
  FLock := TCriticalSection.Create;

  FDb := nil;
  Rc := sqlite3_open(PAnsiChar(AnsiString(APath)), @FDb);
  if Rc <> SQliteOk then
  begin
    if FDb <> nil then
      sqlite3_close(FDb);
    FreeAndNil(FLock);
    raise EQueueStore.CreateFmt('TQueueStore: cannot open %s (rc %d)',
      [APath, Rc]);
  end;
  { WAL is a database-level property and must be set outside a transaction, or
    SQLite refuses it. On the ONE connection this store owns.

    SYNCHRONOUS=NORMAL: MEASURED 2,446 us per commit at FULL on a real disk
    versus 141 us at NORMAL (btrfs + LUKS) - FULL fsyncs the WAL on every
    commit, so a durable queue could not run an operation on the reactor
    thread. (On tmpfs FULL and NORMAL are identical at ~9-30 us, which is why
    the earlier numbers never showed it.) With WAL, NORMAL is safe from
    corruption and survives a process crash; a POWER LOSS can roll back the
    most recent commits. That is the trade the synchronous path makes. }
  Rc := sqlite3_exec(FDb,
    'PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; ' +
    'PRAGMA busy_timeout=5000;', nil, nil, @P);
  if Rc <> SQliteOk then
    DbFail('PRAGMA');
  EnsureSchema;
  { THE ONE TIME A COUNT IS CORRECT TO RUN: at open. After this every
    transition keeps FPending itself, so Push never scans. }
  FPending := PendingCountNow;
end;

destructor TQueueStore.Destroy;
begin
  if FDb <> nil then
  begin
    FinalizeStatements;
    sqlite3_close(FDb);
  end;
  FreeAndNil(FLock);
  inherited;
end;

function TQueueStore.NowMs: Int64;
begin
  if FClockInjected then
    Result := FClock()
  else
    Result := Int64(GetTickCount64);
end;

procedure TQueueStore.DbFail(const AWhat: string);
begin
  raise EQueueStore.CreateFmt('TQueueStore: %s failed: %s', [AWhat,
    string(sqlite3_errmsg(FDb))]);
end;

function TQueueStore.Prepare(const ASql: string): Psqlite3_stmt;
var
  I: Integer;
  Rc: cint;
begin
  { THE CACHE FIRST. A hit is one array compare plus a reset - about 0.1 us
    against a 1.55 us prepare. Statements are reusable because the store is
    one connection on one thread (FLock), so nothing can be inside a stmt
    while another caller asks for it. }
  for I := 0 to FStmtCount - 1 do
    if FStmtSql[I] = ASql then
    begin
      sqlite3_reset(FStmt[I]);
      sqlite3_clear_bindings(FStmt[I]);
      Exit(FStmt[I]);
    end;
  Result := nil;
  Rc := sqlite3_prepare_v2(FDb, PAnsiChar(AnsiString(ASql)), -1, @Result, nil);
  if Rc <> SQliteOk then
    DbFail('prepare: ' + ASql);
  { KEEP IT. A statement the caller finalizes is a cache miss, not an error -
    ReleaseStmt is what puts it back, so a caller that finalizes simply does
    not seed the cache. }
  if FStmtCount >= Length(FStmtSql) then
    SetLength(FStmtSql, FStmtCount + 16);
  SetLength(FStmt, Length(FStmtSql));
  FStmtSql[FStmtCount] := ASql;
  FStmt[FStmtCount] := Result;
  Inc(FStmtCount);
end;

procedure TQueueStore.ReleaseStmt(ASt: Psqlite3_stmt);
begin
  { NOTHING TO DO: the cache entry IS the statement Prepare returned, so it is
    already in the array and a later Prepare finds it. Reset is done on the
    way OUT (Prepare), which is the safe place - a caller still holding the
    previous result has finished with it by then. }
  if ASt = nil then
    Exit;
  sqlite3_reset(ASt);
  sqlite3_clear_bindings(ASt);
end;

procedure TQueueStore.FinalizeStatements;
var
  I: Integer;
begin
  for I := 0 to FStmtCount - 1 do
    if FStmt[I] <> nil then
      sqlite3_finalize(FStmt[I]);
  FStmtCount := 0;
  SetLength(FStmtSql, 0);
  SetLength(FStmt, 0);
end;

procedure TQueueStore.ExecSql(const ASql: string);
var
  P: PAnsiChar;
  Rc: cint;
begin
  Rc := sqlite3_exec(FDb, PAnsiChar(AnsiString(ASql)), nil, nil, @P);
  if Rc <> SQliteOk then
    DbFail('exec: ' + ASql);
end;

procedure TQueueStore.EnsureSchema;
var
  Ver: Int64;
  I: Integer;
  St: Psqlite3_stmt;
begin
  { user_version is the migration record, the same discipline the cache's
    database uses. A version NEWER than this build is refused rather than
    guessed about. }
  St := Prepare('PRAGMA user_version');
  try
    Ver := 0;
    if sqlite3_step(St) = SqLiteRow then
      Ver := sqlite3_column_int64(St, 0);
  finally
    ReleaseStmt(St);
  end;
  if Ver = QueueSchemaVersion then
    Exit;
  if Ver > QueueSchemaVersion then
    raise EQueueStore.CreateFmt(
      'TQueueStore: schema version %d is newer than this build (%d)',
      [Ver, QueueSchemaVersion]);
  if Ver = 0 then
  begin
    { ONE TRANSACTION: a half-applied schema is a database nobody can open
      again. BEGIN IMMEDIATE takes the write lock at once. }
    ExecSql('BEGIN IMMEDIATE');
    try
      for I := 0 to High(QueueSchemaSql) do
        ExecSql(QueueSchemaSql[I]);
      ExecSql('COMMIT');
    except
      ExecSql('ROLLBACK');
      raise;
    end;
    Exit;
  end;
  if Ver = 1 then
  begin
    { v1 -> v2: the FIFO index. An existing database gets it without a rebuild;
      the index is derived data, so creating it is idempotent and safe. }
    ExecSql('BEGIN IMMEDIATE');
    try
      ExecSql('CREATE INDEX IF NOT EXISTS jobs_fifo ON jobs(queue, state, id)');
      ExecSql('PRAGMA user_version = 2');
      ExecSql('COMMIT');
    except
      ExecSql('ROLLBACK');
      raise;
    end;
    Ver := 2;
  end;
  if Ver = 2 then
  begin
    { v2 -> v3: the two reaper indexes. Same reasoning - derived data, created
      idempotently. }
    ExecSql('BEGIN IMMEDIATE');
    try
      ExecSql('CREATE INDEX IF NOT EXISTS jobs_leased ON jobs(state, leased_until)');
      ExecSql('CREATE INDEX IF NOT EXISTS jobs_due ON jobs(state, due_at)');
      ExecSql('PRAGMA user_version = 3');
      ExecSql('COMMIT');
    except
      ExecSql('ROLLBACK');
      raise;
    end;
    Exit;
  end;
  raise EQueueStore.CreateFmt('TQueueStore: no migration from schema %d', [Ver]);
end;

procedure TQueueStore.BindText(St: Psqlite3_stmt; AIndex: cint;
  const AText: string);
var
  B: AnsiString;
begin
  B := AnsiString(AText);
  if Length(B) = 0 then
    sqlite3_bind_text(St, AIndex, PAnsiChar(''), 0, SQLiteTransient)
  else
    sqlite3_bind_text(St, AIndex, PAnsiChar(@B[1]), Length(B),
      SQLiteTransient);
end;

procedure TQueueStore.BindBytes(St: Psqlite3_stmt; AIndex: cint;
  const AData: AnsiString);
begin
  { A BLOB with an EXPLICIT length, never text: a payload may contain a NUL
    and a text binding would stop there.

    AND NEVER `nil` FOR AN EMPTY VALUE: sqlite3_bind_blob with a NULL pointer
    binds SQL NULL, not a zero-length blob - which a NOT NULL column refuses
    with "NOT NULL constraint failed", reported to the producer as an
    insert failure that says nothing about the real cause. A one-byte static
    with length 0 is a zero-length BLOB. }
  if Length(AData) = 0 then
    sqlite3_bind_blob(St, AIndex, @GEmptyBlob, 0, SQLiteTransient)
  else
    sqlite3_bind_blob(St, AIndex, @AData[1], Length(AData), SQLiteTransient);
end;

function TQueueStore.ColText(St: Psqlite3_stmt; AIndex: cint): string;
var
  P: Pointer;
  N: Integer;
  B: AnsiString;
begin
  P := sqlite3_column_blob(St, AIndex);
  N := sqlite3_column_bytes(St, AIndex);
  if (P = nil) or (N <= 0) then
    Exit('');
  SetLength(B, N);
  Move(P^, B[1], N);
  Result := string(B);
end;

function TQueueStore.ColBytes(St: Psqlite3_stmt; AIndex: cint): AnsiString;
var
  P: Pointer;
  N: Integer;
begin
  Result := '';
  P := sqlite3_column_blob(St, AIndex);
  N := sqlite3_column_bytes(St, AIndex);
  if (P = nil) or (N <= 0) then
    Exit;
  SetLength(Result, N);
  Move(P^, Result[1], N);
end;

function TQueueStore.PendingCountNow: Integer;
var
  St: Psqlite3_stmt;
begin
  { THE SCAN, RUN ONCE AT OPEN. It cannot seek: the index is
    (queue, state, due_at) and a state-only predicate has no queue prefix, so
    it walks the whole index - 3 us at 0 rows, 592 us at 10,000. That is why
    the count is no longer asked here on every Push: FPending is maintained
    instead, and this exists only to seed it. }
  Result := 0;
  St := Prepare('SELECT COUNT(*) FROM jobs WHERE state IN ' +
    '(''ready'', ''leased'', ''delayed'')');
  try
    if sqlite3_step(St) = SqLiteRow then
      Result := Integer(sqlite3_column_int64(St, 0));
  finally
    ReleaseStmt(St);
  end;
end;

function TQueueStore.Count: Integer;
begin
  { O(1). Every transition keeps FPending, so this is a read of a field rather
    than a scan of the table. }
  FLock.Acquire;
  try
    Result := FPending;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.CountOfQueue(const AQueue: string): Integer;
var
  St: Psqlite3_stmt;
begin
  Result := 0;
  FLock.Acquire;
  try
    St := Prepare('SELECT COUNT(*) FROM jobs WHERE queue = ? AND state IN ' +
      '(''ready'', ''leased'', ''delayed'')');
    try
      BindText(St, 1, AQueue);
      if sqlite3_step(St) = SqLiteRow then
        Result := Integer(sqlite3_column_int64(St, 0));
    finally
      ReleaseStmt(St);
    end;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.NowMsForHost: Int64;
begin
  { PUBLIC, and the same clock the leases use: a host that turned a relative
    time into a deadline against a different clock would be off by whatever
    epoch the difference is - which in a test is the whole point. }
  Result := NowMs;
end;

function TQueueStore.JournalMode: string;
var
  St: Psqlite3_stmt;
begin
  { READ BACK, never assumed: SQLite can silently refuse WAL. }
  Result := '';
  FLock.Acquire;
  try
    St := Prepare('PRAGMA journal_mode');
    try
      if sqlite3_step(St) = SqLiteRow then
        Result := ColText(St, 0);
    finally
      ReleaseStmt(St);
    end;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.SchemaVersion: Int64;
var
  St: Psqlite3_stmt;
begin
  { READ BACK, never assumed - the same discipline as JournalMode. }
  Result := 0;
  FLock.Acquire;
  try
    St := Prepare('PRAGMA user_version');
    try
      if sqlite3_step(St) = SqLiteRow then
        Result := sqlite3_column_int64(St, 0);
    finally
      ReleaseStmt(St);
    end;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.Push(const AJob: TQueueJob): TQueueResult;
var
  Id: Int64;
begin
  Result := Push(AJob, Id);
end;

function TQueueStore.Push(const AJob: TQueueJob; out AId: Int64): TQueueResult;
var
  St: Psqlite3_stmt;
  Now, Due: Int64;
  State: string;
begin
  AId := 0;
  if AJob.Queue = '' then
    raise EQueueStore.Create('TQueueStore: a job needs a queue name');
  FLock.Acquire;
  try
    { THE BOUND REFUSES, it does not grow: an unbounded queue turns a slow
      consumer into an OOM, the same rule the cache's offload pool follows.
      O(1): the count is a field, maintained by every transition - it used to
      be a COUNT(*) here, which scans and made Push O(n) in the backlog. }
    if FPending >= FConfig.MaxPending then
      Exit(qrFull);
    Now := NowMs;
    Due := AJob.DueAtMs;
    if (Due <> 0) and (Due > Now) then
      State := StateName(qsDelayed)
    else
    begin
      State := StateName(qsReady);
      Due := 0;
    end;
    { NO EXPLICIT TRANSACTION: one INSERT is atomic on its own - SQLite wraps a
      single statement in an implicit transaction. Measured at 13 us versus
      11 us for the same insert, so BEGIN IMMEDIATE bought nothing here. It is
      still needed for the two read-modify-write pairs (Pop, Nack). }
    St := Prepare('INSERT INTO jobs (queue, payload, headers, state, due_at, ' +
      'leased_until, attempts) VALUES (?, ?, ?, ?, ?, 0, 0)');
    try
      BindText(St, 1, AJob.Queue);
      BindBytes(St, 2, AJob.Payload);
      BindBytes(St, 3, AJob.Headers);
      BindText(St, 4, State);
      sqlite3_bind_int64(St, 5, Due);
      if sqlite3_step(St) <> SqLiteDone then
        DbFail('insert job');
    finally
      ReleaseStmt(St);
    end;
    AId := Int64(sqlite3_last_insert_rowid(FDb));
    { READY OR DELAYED: both are pending. }
    Inc(FPending);
    Result := qrOk;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.Pop(const AQueue: string; AVisibilityMs: Integer;
  out AJob: TQueueJob): TQueueResult;
var
  St: Psqlite3_stmt;
  Upd: Psqlite3_stmt;
  Now, Vis: Int64;
  Id: Int64;
  Found: Boolean;
begin
  AJob := Default(TQueueJob);
  Vis := AVisibilityMs;
  if Vis <= 0 then
    Vis := FConfig.VisibilityMs;
  FLock.Acquire;
  try
    Now := NowMs;
    { SELECT AND LEASE UNDER ONE TRANSACTION: the writer lock already serializes
      callers, and the transaction makes the pair atomic against a crash
      between them. FIFO within a queue is the id order. }
    ExecSql('BEGIN IMMEDIATE');
    try
      { NO `due_at <= ?` FILTER: a READY job always has due_at = 0 - Push puts
        anything with a due time into 'delayed', and Reap/Nack set due_at = 0
        when they promote it to ready. AND THAT FILTER WAS THE BUG: `due_at` is
        a RANGE predicate, so an index on (queue, state, due_at) is not ordered
        by id and SQLite had to sort EVERY ready job into a temp b-tree before
        ORDER BY id LIMIT 1 - 7,142 us at 100,000 ready jobs. Without it, an
        index on (queue, state, id) serves the ORDER BY as a seek: 5 us. }
      St := Prepare('SELECT id, payload, headers, due_at, attempts FROM jobs ' +
        'WHERE queue = ? AND state = ''ready'' ' +
        'ORDER BY id LIMIT 1');
      try
        BindText(St, 1, AQueue);
        Found := sqlite3_step(St) = SqLiteRow;
        if Found then
        begin
          Id := sqlite3_column_int64(St, 0);
          AJob.Id := Id;
          AJob.Queue := AQueue;
          AJob.Payload := ColBytes(St, 1);
          AJob.Headers := ColBytes(St, 2);
          AJob.DueAtMs := 0;
          AJob.Attempts := Integer(sqlite3_column_int64(St, 4)) + 1;
        end;
      finally
        ReleaseStmt(St);
      end;
      if not Found then
      begin
        ExecSql('ROLLBACK');
        Exit(qrEmpty);
      end;
      Upd := Prepare('UPDATE jobs SET state = ''leased'', leased_until = ?, ' +
        'attempts = ? WHERE id = ?');
      try
        sqlite3_bind_int64(Upd, 1, Now + Vis);
        sqlite3_bind_int64(Upd, 2, AJob.Attempts);
        sqlite3_bind_int64(Upd, 3, Id);
        if sqlite3_step(Upd) <> SqLiteDone then
          DbFail('lease job');
      finally
        ReleaseStmt(Upd);
      end;
      ExecSql('COMMIT');
    except
      ExecSql('ROLLBACK');
      raise;
    end;
    Result := qrOk;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.Ack(AJobId: Int64): TQueueResult;
var
  St: Psqlite3_stmt;
begin
  FLock.Acquire;
  try
    St := Prepare('DELETE FROM jobs WHERE id = ?');
    try
      sqlite3_bind_int64(St, 1, AJobId);
      if sqlite3_step(St) <> SqLiteDone then
        DbFail('ack job');
    finally
      ReleaseStmt(St);
    end;
    if sqlite3_changes(FDb) > 0 then
    begin
      Result := qrOk;
      { AN ACKED JOB IS DELETED, so it stops being pending. Guarded so a stray
        ack cannot drive the counter negative. }
      if FPending > 0 then
        Dec(FPending);
    end
    else
      Result := qrEmpty;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.Nack(AJobId: Int64; ARetryAtMs: Int64): TQueueResult;
var
  St: Psqlite3_stmt;
  Upd: Psqlite3_stmt;
  Attempts, Now: Int64;
  Found: Boolean;
  State: string;
  WasState: TQueueState;
  Due: Int64;
begin
  FLock.Acquire;
  try
    Now := NowMs;
    ExecSql('BEGIN IMMEDIATE');
    try
      St := Prepare('SELECT attempts, state FROM jobs WHERE id = ?');
      try
        sqlite3_bind_int64(St, 1, AJobId);
        Found := sqlite3_step(St) = SqLiteRow;
        Attempts := 0;
        WasState := qsReady;
        if Found then
        begin
          Attempts := sqlite3_column_int64(St, 0);
          WasState := StateOfName(ColText(St, 1));
        end;
      finally
        ReleaseStmt(St);
      end;
      if not Found then
      begin
        ExecSql('ROLLBACK');
        Exit(qrEmpty);
      end;
      if Attempts >= FConfig.MaxAttempts then
      begin
        { DEAD-LETTERED: never retried again. The row stays so an operator can
          find what failed, and so Count does not include it. }
        State := StateName(qsDead);
        Due := 0;
      end
      else
      begin
        Due := ARetryAtMs;
        if (Due = 0) or (Due <= Now) then
        begin
          State := StateName(qsReady);
          Due := 0;
        end
        else
          State := StateName(qsDelayed);
      end;
      Upd := Prepare('UPDATE jobs SET state = ?, due_at = ?, leased_until = 0 ' +
        'WHERE id = ?');
      try
        BindText(Upd, 1, State);
        sqlite3_bind_int64(Upd, 2, Due);
        sqlite3_bind_int64(Upd, 3, AJobId);
        if sqlite3_step(Upd) <> SqLiteDone then
          DbFail('nack job');
      finally
        ReleaseStmt(Upd);
      end;
      ExecSql('COMMIT');
    except
      ExecSql('ROLLBACK');
      raise;
    end;
    if State = StateName(qsDead) then
    begin
      { A DEAD LETTER IS NEVER DELIVERED AGAIN, so it stops being pending. The
        row stays for the operator, which is why this is a counter change and
        not a delete.

        ONLY IF IT WAS PENDING BEFORE: a second nack on an already-dead row
        must not decrement again, or the counter drifts below the truth. }
      if (WasState <> qsDead) and (FPending > 0) then
        Dec(FPending);
      Result := qrDead;
    end
    else
      Result := qrOk;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.Reap(ANowMs: Int64): Integer;
var
  Now: Int64;
  N: Integer;

  function Run(const ASql: string): Integer;
  var
    Q: Psqlite3_stmt;
  begin
    Result := 0;
    Q := Prepare(ASql);
    try
      sqlite3_bind_int64(Q, 1, Now);
      if sqlite3_step(Q) <> SqLiteDone then
        DbFail('reap');
      Result := sqlite3_changes(FDb);
    finally
      ReleaseStmt(Q);
    end;
  end;

begin
  Now := ANowMs;
  if Now = 0 then
    Now := NowMs;
  FLock.Acquire;
  try
    Result := 0;
    ExecSql('BEGIN IMMEDIATE');
    try
      { 1. AN EXPIRED LEASE AT MaxAttempts IS DEAD, not redelivered: a poison
           job must not loop forever. A dead letter stops being pending, so the
           counter moves with it. }
      N := Run('UPDATE jobs SET state = ''dead'', leased_until = 0 ' +
        'WHERE state = ''leased'' AND leased_until <= ? AND attempts >= ' +
        IntToStr(FConfig.MaxAttempts));
      Inc(Result, N);
      if N > 0 then
      begin
        Dec(FPending, N);
        if FPending < 0 then
          FPending := 0;
      end;
      { 2. ANY OTHER EXPIRED LEASE RETURNS TO READY - the visibility timeout. }
      Inc(Result, Run('UPDATE jobs SET state = ''ready'', leased_until = 0 ' +
        'WHERE state = ''leased'' AND leased_until <= ?'));
      { 3. A DELAYED JOB WHOSE DUE TIME HAS COME becomes ready. }
      Inc(Result, Run('UPDATE jobs SET state = ''ready'', due_at = 0 ' +
        'WHERE state = ''delayed'' AND due_at <= ?'));
      ExecSql('COMMIT');
    except
      ExecSql('ROLLBACK');
      raise;
    end;
  finally
    FLock.Release;
  end;
end;

function TQueueStore.StateOf(AJobId: Int64; out AState: TQueueState;
  out AAttempts: Integer; out ADueAtMs: Int64): Boolean;
var
  St: Psqlite3_stmt;
begin
  Result := False;
  AState := qsReady;
  AAttempts := 0;
  ADueAtMs := 0;
  FLock.Acquire;
  try
    St := Prepare('SELECT state, attempts, due_at FROM jobs WHERE id = ?');
    try
      sqlite3_bind_int64(St, 1, AJobId);
      if sqlite3_step(St) = SqLiteRow then
      begin
        AState := StateOfName(ColText(St, 0));
        AAttempts := Integer(sqlite3_column_int64(St, 1));
        ADueAtMs := sqlite3_column_int64(St, 2);
        Result := True;
      end;
    finally
      ReleaseStmt(St);
    end;
  finally
    FLock.Release;
  end;
end;

end.
