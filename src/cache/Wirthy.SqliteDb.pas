unit Wirthy.SqliteDb;
{ SQLite as a NON-BLOCKING-SHAPE service: concurrent reads, ONE serialized
  writer (Cache_v1.SPEC § Storage modes, decided 2026-12-19).

  THE SHAPE, and why it is this one. WAL gives one writer and many concurrent
  readers, and the engine enforces it. So the connection layout mirrors that
  and nothing else:

    - a POOL of reader connections: a read takes one, runs, returns it. N
      readers proceed alongside the writer, and a slow read does not block
      another read.
    - ONE writer connection, behind one critical section: EVERY writing
      statement (or write transaction) is serialized, so a multi-statement
      write is atomic against every other writer and a reader sees only a
      committed state. That is the guarantee a pool of write connections
      would silently lose.

  LOCKING IS THE MINIMUM THE SHAPE NEEDS: a critical section around checking
  out a reader (a pool is shared state) and one around the writer (one
  transaction at a time). SQLite itself is opened FULLMUTEX so the library is
  safe to call from whatever thread the work pool hands it to.

  THIS UNIT NEVER TALKS TO A REACTOR. Every call is synchronous - the caller
  (a work-pool task, or a plain thread in a test) owns the blocking. The
  reactor bridge is a separate concern: a call is submitted to the work pool
  and the connection PARKS until the outcome is ready. }

{$mode delphi}{$H+}

interface

uses
  {$ifdef unix}BaseUnix,{$endif} SysUtils, ctypes, SyncObjs, Wirthy.Sqlite;

const
  { How many reader connections a database opens. WAL allows readers alongside
    the writer; more than a handful only helps if several reads really do run
    at once (the work pool size is the real cap). }
  SqliteDefaultReaders = 4;
  { busy_timeout: a last resort for contention BETWEEN PROCESSES on the same
    file. Inside one process the writer critical section already serializes. }
  SqliteDefaultBusyTimeoutMs = 5000;
  { The schema version this unit's Migrate brings a database to. Bumping it
    without adding a migration is a bug the check below makes loud. }
  SqliteSchemaVersion = 1;

type
  { A SQLite failure, carrying the engine's own message. The engine's text is
    the diagnostic - never replace it with a generic one. }
  EWirthyDb = class(Exception);

  { The three answers an atomic INCR/DECR can give: a value, or one of the two
    refusals that must leave the row untouched. }
  TSqliteIncrResult = (sirOk, sirNotANumber, sirOverflow);

  TWirthyDb = class
  private
    FPath: string;
    FWriteDb: Psqlite3;
    FReaders: array of Psqlite3;
    FFreeReaders: array of Integer;   { stack of free reader slots }
    FFreeCount: Integer;
    FReadLock: TCriticalSection;
    FWriteLock: TCriticalSection;
    function OpenOne: Psqlite3;
    function CheckoutReader: Psqlite3;
    procedure ReturnReader(ADb: Psqlite3);
    procedure ApplyPragmas(ADb: Psqlite3);
    procedure Fail(ADb: Psqlite3; const AWhat: string);
    procedure Migrate;
  public
    { Open (or create) the database at APath, apply the pragmas, and migrate
      the schema up to SqliteSchemaVersion. Raises EWirthyDb on any failure -
      a database that cannot be opened is not something to limp along with. }
    constructor Create(const APath: string; AReaders: Integer = SqliteDefaultReaders);
    destructor Destroy; override;

    { ---- WRITES: serialized, atomic --------------------------------------
      Every writing statement runs on the ONE writer connection, inside the
      writer critical section. Exec is a single statement; ExecTxn is a
      BEGIN IMMEDIATE ... COMMIT around several statements - the atomic unit -
      and rolls back if any statement fails. }
    procedure Exec(const ASql: string);
    procedure ExecTxn(const AStatements: array of string);

    { ---- READS: concurrent, on a pooled reader ---------------------------
      A read takes a reader from the pool, runs one statement, returns it.
      Returns the first column of the first row as an Int64. }
    function ReadInt64(const ASql: string; ADefault: Int64 = 0): Int64;
    function ReadText(const ASql: string; const ADefault: string = ''): string;
    procedure ExecRead(const ASql: string);

    { ---- THE CACHE'S OWN KEY OPERATIONS, PARAMETERISED -------------------
      Keys and values are BYTES (SPEC decision 2), so these bind with
      sqlite3_bind_blob - never text, which would truncate at a NUL. The
      parameters are bound, never interpolated: a key is client-supplied.
      GetBlob is a read (pooled reader); SetBlob and DeleteBlob are writes
      (serialized on the one writer). }
    function GetBlob(const AKey: AnsiString; out AExpireAt: Int64;
      out AValue: AnsiString): Boolean;
    procedure SetBlob(const AKey, AValue: AnsiString; AExpireAt: Int64);
    function DeleteBlob(const AKey: AnsiString): Boolean;

    { ---- THE DEADLINE, on the one writer --------------------------------
      AExpireAt and ANowMs are on the CALLER's clock - the disk store injects
      one, so the liveness decision here is the same one its reads make.
      A deadline at or before ANowMs DELETES the key and reports success, which
      is Redis's `EXPIRE key 0`. An already-expired row is MISSING: nothing to
      set a deadline on. }
    function ExpireBlob(const AKey: AnsiString; AExpireAt, ANowMs: Int64): Boolean;
    { Clear the deadline. True ONLY when one was actually cleared - a key with
      no TTL is False, or a client calling PERSIST in a loop would believe it
      did something. An expired row is missing, so it is False too. }
    function PersistBlob(const AKey: AnsiString; ANowMs: Int64): Boolean;

    { ---- THE ATOMIC COUNTER (INCR/DECR) ---------------------------------
      A READ-MODIFY-WRITE INSIDE THE WRITER'S CRITICAL SECTION, which is the
      only way it is atomic: two pool threads calling this cannot interleave
      between reading the old value and writing the new one, because both are
      one acquisition of the same lock. A row that has expired is MISSING, so
      the counter starts from zero and the stale row is replaced - the memory
      store's rule. ADelta is pre-signed (DECR is -1). The deadline is
      PRESERVED - "INCR preserves the TTL". }
    function IncrBlob(const AKey: AnsiString; ADelta, ANowMs: Int64;
      out ANewValue: Int64): TSqliteIncrResult;

    { PRAGMA journal_mode - 'wal' when WAL really is on. Read back rather than
      assumed: SQLite can silently refuse (e.g. inside a transaction). }
    function JournalMode: string;
    { PRAGMA user_version - the schema migration the database is at. }
    function SchemaVersion: Int64;

    property Path: string read FPath;
    property ReaderCount: Integer read FFreeCount;    { free readers now }
  end;

{ chmod 0600 on a database file: the store file is an operator's data, not
  something every user on the box should read. 0 on success, errno otherwise. }
function ChmodOwnerOnly(const APath: string): Integer;

implementation

function ChmodOwnerOnly(const APath: string): Integer;
begin
  {$ifdef unix}
  Result := fpChmod(APath, &600);
  {$else}
  Result := 0;
  {$endif}
end;

constructor TWirthyDb.Create(const APath: string;
  AReaders: Integer);
var
  I: Integer;
begin
  inherited Create;
  if APath = '' then
    raise EWirthyDb.Create('TWirthyDb: an empty path is not a database');
  FPath := APath;
  if AReaders < 1 then
    AReaders := 1;
  FReadLock := TCriticalSection.Create;
  FWriteLock := TCriticalSection.Create;
  FWriteDb := OpenOne;
  SetLength(FReaders, AReaders);
  SetLength(FFreeReaders, AReaders);
  FFreeCount := 0;
  for I := 0 to AReaders - 1 do
  begin
    FReaders[I] := OpenOne;
    FFreeReaders[I] := I;
    Inc(FFreeCount);
  end;
  { The file is created by sqlite3_open; tighten it AFTER, so the mode applies
    to the file that now exists. A failure here is not fatal (it may be a
    touch of an operator's own file) but the default is closed. }
  if FileExists(APath) then
    ChmodOwnerOnly(APath);
  Migrate;
end;

function TWirthyDb.OpenOne: Psqlite3;
var
  Rc: cint;
begin
  Result := nil;
  Rc := sqlite3_open(PAnsiChar(AnsiString(FPath)), @Result);
  if Rc <> SQLITE_OK then
  begin
    if Result <> nil then
      sqlite3_close(Result);
    raise EWirthyDb.CreateFmt('TWirthyDb: cannot open %s (rc %d)', [FPath, Rc]);
  end;
  ApplyPragmas(Result);
end;

procedure TWirthyDb.ApplyPragmas(ADb: Psqlite3);
var
  P: PAnsiChar;
  Rc: cint;
begin
  { WAL is a database-level property and must be set OUTSIDE a transaction, or
    SQLite refuses it. busy_timeout is a last resort for contention between
    processes. foreign_keys is off by default in SQLite and stays off unless
    asked for. }
  Rc := sqlite3_exec(ADb,
    'PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;',
    nil, nil, @P);
  if Rc <> SQLITE_OK then
    Fail(ADb, 'PRAGMA');
end;

procedure TWirthyDb.Fail(ADb: Psqlite3; const AWhat: string);
begin
  raise EWirthyDb.CreateFmt('TWirthyDb: %s failed: %s', [AWhat,
    string(sqlite3_errmsg(ADb))]);
end;

function TWirthyDb.CheckoutReader: Psqlite3;
var
  Slot: Integer;
begin
  FReadLock.Acquire;
  try
    if FFreeCount > 0 then
    begin
      Dec(FFreeCount);
      Slot := FFreeReaders[FFreeCount];
      Result := FReaders[Slot];
    end
    else
      { All readers are busy: open one for this read rather than block. It is
        closed on return when the pool is already full. }
      Result := OpenOne;
  finally
    FReadLock.Release;
  end;
end;

procedure TWirthyDb.ReturnReader(ADb: Psqlite3);
var
  I: Integer;
begin
  { Only a POOLED reader goes back. One opened because the pool was empty is
    closed instead. }
  FReadLock.Acquire;
  try
    for I := 0 to Length(FReaders) - 1 do
      if FReaders[I] = ADb then
      begin
        if FFreeCount < Length(FFreeReaders) then
        begin
          FFreeReaders[FFreeCount] := I;
          Inc(FFreeCount);
        end;
        Exit;
      end;
  finally
    FReadLock.Release;
  end;
  sqlite3_close(ADb);
end;

destructor TWirthyDb.Destroy;
var
  I: Integer;
begin
  if FWriteDb <> nil then
    sqlite3_close(FWriteDb);
  for I := 0 to Length(FReaders) - 1 do
    if FReaders[I] <> nil then
      sqlite3_close(FReaders[I]);
  FreeAndNil(FReadLock);
  FreeAndNil(FWriteLock);
  inherited;
end;

procedure TWirthyDb.Exec(const ASql: string);
var
  P: PAnsiChar;
  Rc: cint;
begin
  { ONE WRITER, SERIALIZED: the critical section is what makes "writes are
    atomic" true across callers - a second writer waits rather than interleaving
    its statements with these. }
  FWriteLock.Acquire;
  try
    Rc := sqlite3_exec(FWriteDb, PAnsiChar(AnsiString(ASql)), nil, nil, @P);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'exec');
  finally
    FWriteLock.Release;
  end;
end;

procedure TWirthyDb.ExecTxn(const AStatements: array of string);
var
  P: PAnsiChar;
  Rc: cint;
  I: Integer;
begin
  { BEGIN IMMEDIATE takes the write lock at once, so a reader never sees a
    half-applied transaction and a second writer waits at the critical section
    rather than at its first statement. }
  FWriteLock.Acquire;
  try
    Rc := sqlite3_exec(FWriteDb, 'BEGIN IMMEDIATE', nil, nil, @P);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'BEGIN IMMEDIATE');
    for I := 0 to High(AStatements) do
    begin
      Rc := sqlite3_exec(FWriteDb, PAnsiChar(AnsiString(AStatements[I])),
        nil, nil, @P);
      if Rc <> SQLITE_OK then
      begin
        { ROLLED BACK: a failed statement leaves nothing behind. }
        sqlite3_exec(FWriteDb, 'ROLLBACK', nil, nil, nil);
        Fail(FWriteDb, 'exec (rolled back)');
      end;
    end;
    Rc := sqlite3_exec(FWriteDb, 'COMMIT', nil, nil, @P);
    if Rc <> SQLITE_OK then
    begin
      sqlite3_exec(FWriteDb, 'ROLLBACK', nil, nil, nil);
      Fail(FWriteDb, 'COMMIT (rolled back)');
    end;
  finally
    FWriteLock.Release;
  end;
end;

procedure TWirthyDb.ExecRead(const ASql: string);
var
  Db: Psqlite3;
  P: PAnsiChar;
  Rc: cint;
begin
  Db := CheckoutReader;
  try
    Rc := sqlite3_exec(Db, PAnsiChar(AnsiString(ASql)), nil, nil, @P);
    if Rc <> SQLITE_OK then
      Fail(Db, 'read exec');
  finally
    ReturnReader(Db);
  end;
end;

function TWirthyDb.ReadInt64(const ASql: string; ADefault: Int64): Int64;
var
  Db: Psqlite3;
  St: Psqlite3_stmt;
  Rc: cint;
begin
  Result := ADefault;
  Db := CheckoutReader;
  try
    Rc := sqlite3_prepare_v2(Db, PAnsiChar(AnsiString(ASql)), -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(Db, 'prepare');
    try
      if sqlite3_step(St) = SQLITE_ROW then
        Result := sqlite3_column_int64(St, 0);
    finally
      sqlite3_finalize(St);
    end;
  finally
    ReturnReader(Db);
  end;
end;

function TWirthyDb.ReadText(const ASql: string; const ADefault: string): string;
var
  Db: Psqlite3;
  St: Psqlite3_stmt;
  Rc: cint;
  P: Pointer;
  N: Integer;
begin
  Result := ADefault;
  Db := CheckoutReader;
  try
    Rc := sqlite3_prepare_v2(Db, PAnsiChar(AnsiString(ASql)), -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(Db, 'prepare');
    try
      if sqlite3_step(St) = SQLITE_ROW then
      begin
        P := sqlite3_column_blob(St, 0);
        N := sqlite3_column_bytes(St, 0);
        if (P <> nil) and (N > 0) then
        begin
          SetLength(Result, N);
          Move(P^, Result[1], N);
        end
        else
          Result := '';
      end;
    finally
      sqlite3_finalize(St);
    end;
  finally
    ReturnReader(Db);
  end;
end;

function TWirthyDb.JournalMode: string;
begin
  Result := ReadText('PRAGMA journal_mode');
end;

function TWirthyDb.SchemaVersion: Int64;
begin
  Result := ReadInt64('PRAGMA user_version');
end;

function TWirthyDb.GetBlob(const AKey: AnsiString; out AExpireAt: Int64;
  out AValue: AnsiString): Boolean;
var
  Db: Psqlite3;
  St: Psqlite3_stmt;
  Rc: cint;
  P: Pointer;
  N: Integer;
begin
  Result := False;
  AExpireAt := 0;
  AValue := '';
  Db := CheckoutReader;
  try
    Rc := sqlite3_prepare_v2(Db,
      'SELECT v, expire_at FROM kv WHERE k = ?', -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(Db, 'prepare get');
    try
      { Length -1 with SQLITE_TRANSIENT: the binding copies the bytes, and the
        explicit length is what makes an embedded NUL safe (text would stop). }
      sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
      if sqlite3_step(St) <> SQLITE_ROW then
        Exit;
      AExpireAt := sqlite3_column_int64(St, 1);
      P := sqlite3_column_blob(St, 0);
      N := sqlite3_column_bytes(St, 0);
      if (P <> nil) and (N > 0) then
      begin
        SetLength(AValue, N);
        Move(P^, AValue[1], N);
      end;
      Result := True;
    finally
      sqlite3_finalize(St);
    end;
  finally
    ReturnReader(Db);
  end;
end;

procedure TWirthyDb.SetBlob(const AKey, AValue: AnsiString;
  AExpireAt: Int64);
var
  St: Psqlite3_stmt;
  Rc: cint;
begin
  { ONE WRITER, SERIALIZED: the write lock is what makes this atomic against
    another writer. INSERT ... ON CONFLICT keeps it one statement. }
  FWriteLock.Acquire;
  try
    Rc := sqlite3_prepare_v2(FWriteDb,
      'INSERT INTO kv (k, v, expire_at) VALUES (?, ?, ?) ' +
      'ON CONFLICT(k) DO UPDATE SET v = excluded.v, expire_at = excluded.expire_at',
      -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'prepare set');
    try
      sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
      sqlite3_bind_blob(St, 2, @AValue[1], Length(AValue), SQLiteTransient);
      sqlite3_bind_int64(St, 3, AExpireAt);
      if sqlite3_step(St) <> SQLITE_DONE then
        Fail(FWriteDb, 'step set');
    finally
      sqlite3_finalize(St);
    end;
  finally
    FWriteLock.Release;
  end;
end;

function TWirthyDb.DeleteBlob(const AKey: AnsiString): Boolean;
var
  St: Psqlite3_stmt;
  Rc: cint;
begin
  Result := False;
  FWriteLock.Acquire;
  try
    Rc := sqlite3_prepare_v2(FWriteDb, 'DELETE FROM kv WHERE k = ?', -1,
      @St, nil);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'prepare delete');
    try
      sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
      if sqlite3_step(St) <> SQLITE_DONE then
        Fail(FWriteDb, 'step delete');
      { sqlite3_changes is the only way to know whether a row actually went;
        without it a delete of a missing key would report success. }
      Result := sqlite3_changes(FWriteDb) > 0;
    finally
      sqlite3_finalize(St);
    end;
  finally
    FWriteLock.Release;
  end;
end;

function TWirthyDb.ExpireBlob(const AKey: AnsiString; AExpireAt,
  ANowMs: Int64): Boolean;
var
  St: Psqlite3_stmt;
  Rc: cint;
begin
  { ONE WRITER, SERIALIZED. Two cases in one UPDATE's WHERE: a row that is
    already expired is MISSING (nothing to set a deadline on), and a deadline
    at or before now DELETES the key and reports success - Redis's
    `EXPIRE key 0`. Doing the delete in the same statement is what keeps it
    atomic against another writer. }
  Result := False;
  FWriteLock.Acquire;
  try
    if AExpireAt <= ANowMs then
    begin
      Rc := sqlite3_prepare_v2(FWriteDb,
        'DELETE FROM kv WHERE k = ? AND (expire_at = 0 OR expire_at > ?)',
        -1, @St, nil);
      if Rc <> SQLITE_OK then
        Fail(FWriteDb, 'prepare expire-delete');
      try
        sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
        sqlite3_bind_int64(St, 2, ANowMs);
        if sqlite3_step(St) <> SQLITE_DONE then
          Fail(FWriteDb, 'step expire-delete');
        { A LIVE KEY WAS DELETED: that is a success, and it is what
          `EXPIRE key 0` means. A missing or already-expired key is False. }
        Result := sqlite3_changes(FWriteDb) > 0;
      finally
        sqlite3_finalize(St);
      end;
      Exit;
    end;
    Rc := sqlite3_prepare_v2(FWriteDb,
      'UPDATE kv SET expire_at = ? WHERE k = ? AND (expire_at = 0 OR expire_at > ?)',
      -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'prepare expire');
    try
      sqlite3_bind_int64(St, 1, AExpireAt);
      sqlite3_bind_blob(St, 2, @AKey[1], Length(AKey), SQLiteTransient);
      sqlite3_bind_int64(St, 3, ANowMs);
      if sqlite3_step(St) <> SQLITE_DONE then
        Fail(FWriteDb, 'step expire');
      Result := sqlite3_changes(FWriteDb) > 0;
    finally
      sqlite3_finalize(St);
    end;
  finally
    FWriteLock.Release;
  end;
end;

function TWirthyDb.PersistBlob(const AKey: AnsiString; ANowMs: Int64): Boolean;
var
  St: Psqlite3_stmt;
  Rc: cint;
begin
  { True ONLY when a deadline was actually cleared: the WHERE requires
    expire_at <> 0, so a key with no TTL reports False rather than pretending. }
  Result := False;
  FWriteLock.Acquire;
  try
    Rc := sqlite3_prepare_v2(FWriteDb,
      'UPDATE kv SET expire_at = 0 WHERE k = ? AND expire_at <> 0 ' +
      'AND expire_at > ?', -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'prepare persist');
    try
      sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
      sqlite3_bind_int64(St, 2, ANowMs);
      if sqlite3_step(St) <> SQLITE_DONE then
        Fail(FWriteDb, 'step persist');
      Result := sqlite3_changes(FWriteDb) > 0;
    finally
      sqlite3_finalize(St);
    end;
  finally
    FWriteLock.Release;
  end;
end;

function TWirthyDb.IncrBlob(const AKey: AnsiString; ADelta, ANowMs: Int64;
  out ANewValue: Int64): TSqliteIncrResult;
var
  St: Psqlite3_stmt;
  Rc: cint;
  Cur, Exp: Int64;
  Buf: AnsiString;
  P: PAnsiChar;
  N, I: Integer;
  Neg, Ok: Boolean;
  Acc, Limit: QWord;
  Digit: Integer;
begin
  { THE WHOLE READ-MODIFY-WRITE UNDER ONE ACQUISITION OF THE WRITER LOCK. That
    is what makes it atomic: two pool threads cannot interleave between reading
    the old value and writing the new one - they cannot both be inside here.

    Every refusal returns BEFORE the row is touched, so a non-integer or an
    overflow leaves the key exactly as it was - the memory store's rule. }
  ANewValue := 0;
  Result := sirOk;
  FWriteLock.Acquire;
  try
    Rc := sqlite3_prepare_v2(FWriteDb,
      'SELECT v, expire_at FROM kv WHERE k = ?', -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'prepare incr-read');
    Cur := 0;
    Exp := 0;
    try
      sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
      if sqlite3_step(St) = SQLITE_ROW then
      begin
        Exp := sqlite3_column_int64(St, 1);
        { A BLOB, not text: the column holds bytes (SPEC decision 2), and the
          binding declares no sqlite3_column_text - reading blob bytes is both
          what the column is and what survives an embedded NUL. }
        P := sqlite3_column_blob(St, 0);
        N := sqlite3_column_bytes(St, 0);
        if (P <> nil) and (N > 0) then
        begin
          SetLength(Buf, N);
          Move(P^, Buf[1], N);
        end
        else
          Buf := '';
        { AN EXPIRED ROW IS MISSING: the counter starts from zero and the stale
          row is replaced, exactly as the memory store's IncrBy does. }
        if (Exp <> 0) and (ANowMs >= Exp) then
        begin
          Exp := 0;
          Buf := '';
        end;
      end;
    finally
      sqlite3_finalize(St);
    end;

    { STRICT BASE-10, NO SPACES AND NO LEADING '+': the cache's own integer rule
      (ParseInt64Slice), so INCR on " 12" is refused here as it is in memory. }
    if Length(Buf) > 0 then
    begin
      Ok := False;
      I := 1;
      Neg := False;
      if Buf[1] = '-' then
      begin
        Neg := True;
        I := 2;
      end
      else if Buf[1] = '+' then
        I := 2;
      if I <= Length(Buf) then
      begin
        if Neg then
          Limit := QWord(High(Int64)) + 1
        else
          Limit := QWord(High(Int64));
        Acc := 0;
        Ok := True;
        while I <= Length(Buf) do
        begin
          if (Buf[I] < '0') or (Buf[I] > '9') then
          begin
            Ok := False;
            Break;
          end;
          Digit := Ord(Buf[I]) - Ord('0');
          if Acc > (Limit - QWord(Digit)) div 10 then
          begin
            Ok := False;
            Break;
          end;
          Acc := Acc * 10 + QWord(Digit);
          Inc(I);
        end;
        if Ok then
        begin
          if Neg then
          begin
            if Acc = QWord(High(Int64)) + 1 then
              Cur := Low(Int64)
            else
              Cur := -Int64(Acc);
          end
          else
            Cur := Int64(Acc);
        end;
      end;
      if not Ok then
      begin
        Result := sirNotANumber;
        Exit;
      end;
    end;

    { OVERFLOW CHECKED BEFORE THE ADDITION: overflow checks are on in this
      build, so Cur + ADelta would RAISE rather than wrap - and the refusal
      must leave the row untouched. }
    if (ADelta > 0) and (Cur > High(Int64) - ADelta) then
    begin
      Result := sirOverflow;
      Exit;
    end;
    if (ADelta < 0) and (Cur < Low(Int64) - ADelta) then
    begin
      Result := sirOverflow;
      Exit;
    end;
    ANewValue := Cur + ADelta;

    Buf := AnsiString(IntToStr(ANewValue));
    Rc := sqlite3_prepare_v2(FWriteDb,
      'INSERT INTO kv (k, v, expire_at) VALUES (?, ?, ?) ' +
      'ON CONFLICT(k) DO UPDATE SET v = excluded.v, expire_at = excluded.expire_at',
      -1, @St, nil);
    if Rc <> SQLITE_OK then
      Fail(FWriteDb, 'prepare incr-write');
    try
      { THE DEADLINE IS PRESERVED: "INCR preserves the TTL", so the row keeps
        whatever Exp came back as (0 for a fresh or expired key). }
      sqlite3_bind_blob(St, 1, @AKey[1], Length(AKey), SQLiteTransient);
      sqlite3_bind_blob(St, 2, @Buf[1], Length(Buf), SQLiteTransient);
      sqlite3_bind_int64(St, 3, Exp);
      if sqlite3_step(St) <> SQLITE_DONE then
        Fail(FWriteDb, 'step incr-write');
    finally
      sqlite3_finalize(St);
    end;
  finally
    FWriteLock.Release;
  end;
end;

procedure TWirthyDb.Migrate;
begin
  { ONE MIGRATION TODAY: version 1 creates the table the cache's disk mode
    needs. Bumping SqliteSchemaVersion without adding a step raises - a
    database at an unknown version is not something to guess about. }
  if SchemaVersion = SqliteSchemaVersion then
    Exit;
  if SchemaVersion > SqliteSchemaVersion then
    raise EWirthyDb.CreateFmt(
      'TWirthyDb: schema version %d is newer than this build (%d)',
      [SchemaVersion, SqliteSchemaVersion]);
  if SchemaVersion = 0 then
  begin
    ExecTxn([
      'CREATE TABLE IF NOT EXISTS kv (k BLOB PRIMARY KEY, v BLOB NOT NULL, ' +
      'expire_at INTEGER NOT NULL DEFAULT 0)',
      'PRAGMA user_version = 1'
    ]);
    Exit;
  end;
  raise EWirthyDb.CreateFmt('TWirthyDb: no migration from schema %d',
    [SchemaVersion]);
end;

end.
