unit Wirthy.SqliteDb.Test;
{ Tests for TWirthyDb — the reader pool and the ONE serialized writer
  (Cache_v1.SPEC § Storage modes, 2026-12-19).

  REAL SQLITE ON A TEMP FILE: the point of this unit is the layout, and the
  layout is only true if the engine agrees - WAL really on, a write transaction
  really atomic, readers really concurrent. A fake would test nothing.

  NO REACTOR, NO SOCKET: every call here is synchronous, which is the unit's
  contract (the reactor bridge is a separate concern). }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  {$ifdef unix}BaseUnix,{$endif} Wirthy.SqliteDb;

type
  TWirthyDbTest = class(TTestCase)
  private
    FPath: string;
    function NewDb(AReaders: Integer = 4): TWirthyDb;
  protected
    procedure TearDown; override;
  published
    procedure OpeningCreatesTheFileAndAppliesWal;
    procedure SchemaIsMigratedToTheCurrentVersion;
    procedure ReopeningKeepsTheDataAndTheVersion;
    procedure ExecAndReadInt64RoundTrip;
    procedure ExecTxnIsAtomicOnFailure;
    procedure ExecTxnCommitsAllStatements;
    procedure AReaderSeesACommittedWrite;
    procedure ReadersArePooledAndReturned;
    procedure TheFileIsOwnerOnly;
  end;

implementation

procedure TWirthyDbTest.TearDown;
begin
  if FPath <> '' then
    DeleteFile(FPath);
  FPath := '';
end;

function TWirthyDbTest.NewDb(AReaders: Integer): TWirthyDb;
begin
  FPath := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'wirthy-sqlitedb-' + IntToStr(GetProcessID) + '-' +
    IntToStr(Random(1000000)) + '.db';
  Result := TWirthyDb.Create(FPath, AReaders);
end;

procedure TWirthyDbTest.OpeningCreatesTheFileAndAppliesWal;
var
  Db: TWirthyDb;
begin
  Db := NewDb;
  try
    { READ BACK, do not assume: SQLite silently refuses WAL if it cannot (e.g.
      inside a transaction), and "we asked for WAL" is not the same as "WAL". }
    AssertEquals('journal_mode is wal', 'wal', LowerCase(Db.JournalMode));
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.SchemaIsMigratedToTheCurrentVersion;
var
  Db: TWirthyDb;
begin
  Db := NewDb;
  try
    AssertEquals('at the current schema version', Int64(SqliteSchemaVersion),
      Db.SchemaVersion);
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.ReopeningKeepsTheDataAndTheVersion;
var
  Db: TWirthyDb;
begin
  Db := NewDb;
  try
    Db.Exec('INSERT INTO kv (k, v) VALUES (''k1'', ''v1'')');
  finally
    Db.Free;
  end;
  Db := TWirthyDb.Create(FPath, 2);
  try
    AssertEquals('the row survived the reopen', 'v1',
      Db.ReadText('SELECT v FROM kv WHERE k = ''k1'''));
    AssertEquals('and the schema version is still current',
      Int64(SqliteSchemaVersion), Db.SchemaVersion);
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.ExecAndReadInt64RoundTrip;
var
  Db: TWirthyDb;
begin
  Db := NewDb;
  try
    Db.Exec('INSERT INTO kv (k, v, expire_at) VALUES (''n'', ''x'', 42)');
    AssertEquals('the integer column reads back', Int64(42),
      Db.ReadInt64('SELECT expire_at FROM kv WHERE k = ''n'''));
    AssertEquals('a missing row yields the default', Int64(-1),
      Db.ReadInt64('SELECT expire_at FROM kv WHERE k = ''nope''', -1));
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.ExecTxnIsAtomicOnFailure;
var
  Db: TWirthyDb;
  Raised: Boolean;
begin
  Db := NewDb;
  try
    { The second statement is invalid, so the whole transaction must roll back
      - the first INSERT must NOT be visible. }
    Raised := False;
    try
      Db.ExecTxn([
        'INSERT INTO kv (k, v) VALUES (''a'', ''1'')',
        'INSERT INTO nope (x) VALUES (1)'
      ]);
    except
      on E: EWirthyDb do
        Raised := True;
    end;
    AssertTrue('a failing statement raises', Raised);
    AssertEquals('and the first statement was rolled back', '', 
      Db.ReadText('SELECT v FROM kv WHERE k = ''a''', ''));
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.ExecTxnCommitsAllStatements;
var
  Db: TWirthyDb;
begin
  Db := NewDb;
  try
    Db.ExecTxn([
      'INSERT INTO kv (k, v) VALUES (''a'', ''1'')',
      'INSERT INTO kv (k, v) VALUES (''b'', ''2'')'
    ]);
    AssertEquals('row a', '1', Db.ReadText('SELECT v FROM kv WHERE k = ''a'''));
    AssertEquals('row b', '2', Db.ReadText('SELECT v FROM kv WHERE k = ''b'''));
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.AReaderSeesACommittedWrite;
var
  Db: TWirthyDb;
  Before: Int64;
begin
  Db := NewDb;
  try
    Db.Exec('INSERT INTO kv (k, v) VALUES (''k'', ''v'')');
    Before := Db.ReadInt64('SELECT count(*) FROM kv');
    AssertEquals('one row committed', Int64(1), Before);
    Db.Exec('DELETE FROM kv');
    AssertEquals('the reader sees the delete', Int64(0),
      Db.ReadInt64('SELECT count(*) FROM kv'));
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.ReadersArePooledAndReturned;
var
  Db: TWirthyDb;
  I: Integer;
begin
  Db := NewDb(4);
  try
    AssertEquals('all four readers are free at rest', 4, Db.ReaderCount);
    { Each of these takes and returns a reader; the pool must be intact. }
    for I := 1 to 20 do
      Db.ReadInt64('SELECT 1');
    AssertEquals('after 20 reads the pool is whole again', 4, Db.ReaderCount);
  finally
    Db.Free;
  end;
end;

procedure TWirthyDbTest.TheFileIsOwnerOnly;
var
  Db: TWirthyDb;
  St: TStat;
  Rc: Integer;
begin
  Db := NewDb;
  try
    {$ifdef unix}
    Rc := fpStat(PChar(FPath), St);
    AssertEquals('stat succeeds', 0, Rc);
    AssertEquals('mode is 0600 (no group/other bits)', 0, St.st_mode and &077);
    {$endif}
  finally
    Db.Free;
  end;
end;

initialization
  RegisterTest(TWirthyDbTest);

end.
