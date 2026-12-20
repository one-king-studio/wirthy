unit Wirthy.SqliteJob;
{ A SQLite operation as a TWorkJob: the bridge between TWirthyDb and the work
  pool (Cache_v1.SPEC § Storage modes: SQLite is a NON-BLOCKING service).

  THE POINT. A sqlite3 call is synchronous wherever it runs. It must not run on
  the reactor thread, so it runs on a pool thread and the reactor parks on the
  outcome. This unit is the job that does the first half: give it a database and
  what to do, and the pool runs it off the reactor and reports a status and a
  body back as a TWorkOutcome.

  THE READ/WRITE SPLIT IS THE DATABASE'S, NOT THIS UNIT'S: TWirthyDb already
  serializes every write on one writer connection and pools readers. A job just
  calls the method it was given.

  WHAT A JOB IS. The SQL text and the kind of operation, fixed at construction;
  the result is on Status/Body after Run. It owns its inputs (the SQL is a
  string copy) so nothing it holds points into a connection buffer that dies
  when the handler returns. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.SqliteDb, Wirthy.WorkPool;

type
  { What the job does. One per TWirthyDb operation the server actually needs -
    an enum rather than a closure so the job is a plain object the pool owns. }
  TSqliteJobKind = (
    sjWrite,        { Exec: one writing statement, serialized }
    sjWriteTxn,     { ExecTxn: several statements, ONE atomic transaction }
    sjReadText,     { ReadText: the first column of the first row as text }
    sjReadInt64,    { ReadInt64: the first column of the first row as an Int64 }
    sjExecRead);    { ExecRead: a statement that returns nothing }

  { ONE SQLite operation, runnable on a pool thread.

    Status: 200 when the operation succeeded, 500 when it raised. Body: the
    text result (for the read kinds) - empty otherwise. A failure reports the
    engine's message, never a generic one. }
  TSqliteJob = class(TWorkJob)
  private
    FDb: TWirthyDb;
    FKind: TSqliteJobKind;
    FSql: string;
    FStatements: array of string;
    FResult: string;
  public
    { A single-statement job. FDb is NOT owned: the database outlives the job
      (the worker holds one). }
    constructor Create(ADb: TWirthyDb; AKind: TSqliteJobKind;
      const ASql: string);
    { A write transaction: several statements, one atomic unit. }
    constructor CreateTxn(ADb: TWirthyDb; const AStatements: array of string);
    procedure Run; override;
    { The text result (a read's value, or ''). }
    property Result: string read FResult;
  end;

implementation

constructor TSqliteJob.Create(ADb: TWirthyDb; AKind: TSqliteJobKind;
  const ASql: string);
begin
  inherited Create;
  FDb := ADb;
  FKind := AKind;
  FSql := ASql;
  FResult := '';
  Status := 200;
  Body := '';
end;

constructor TSqliteJob.CreateTxn(ADb: TWirthyDb;
  const AStatements: array of string);
var
  I: Integer;
begin
  inherited Create;
  FDb := ADb;
  FKind := sjWriteTxn;
  FSql := '';
  SetLength(FStatements, Length(AStatements));
  for I := 0 to High(AStatements) do
    FStatements[I] := AStatements[I];
  FResult := '';
  Status := 200;
  Body := '';
end;

procedure TSqliteJob.Run;
begin
  { ON A POOL THREAD. Blocking here is the point. A raise becomes a 500 with
    the engine's own message (the item's exception boundary would turn it into
    one anyway, but stating it here keeps the message exact). }
  try
    case FKind of
      sjWrite:     FDb.Exec(FSql);
      sjWriteTxn:  FDb.ExecTxn(FStatements);
      sjExecRead:  FDb.ExecRead(FSql);
      sjReadText:  FResult := FDb.ReadText(FSql);
      sjReadInt64: FResult := IntToStr(FDb.ReadInt64(FSql));
    end;
    Status := 200;
    Body := FResult;
  except
    on E: Exception do
    begin
      Status := 500;
      Body := E.Message;
    end;
  end;
end;

end.
