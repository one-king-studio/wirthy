unit Wirthy.LogCore;
{ The pure logging library: the record, the level, the sink seam, the dispatcher.

  NO CONTAINER, NO REACTOR, NO GLOBAL, NO SOCKET. Given a record it delivers it;
  given no sinks it does nothing. That is what lets this be tested with a byte
  array and reused by anything - a CLI, a test, a worker - without dragging an
  application along.

  THE ONE JOB THAT MATTERS ON THE REACTOR: Emit must not block. This project has
  measured what a blocking call costs there (docs/research/blocking-io.md): one
  write(2) on the server thread stalls UNRELATED requests, because there is one
  thread and it does not yield. So the default mode is lmAsync - Emit copies the
  record into a bounded queue and returns, and sinks are only ever called from
  Drain on a later loop turn.

  The queue is REUSED, not built: TBoundedQueue<T> already lives in src/async
  (index 0), is thread-safe, fixed-capacity, drops-oldest, and counts drops. A
  second bounded queue in this library would be a second set of the same bugs.

  RECORDS OWN THEIR TEXT. The SPEC first said fields would be TSlice to stay
  allocation-free, which is right for a synchronous sink and wrong for a queue:
  a slice points at the caller's stack, and a queued slice would dangle the
  moment Emit returned. Since fire-and-forget is the requirement, the record
  holds strings and the queue owns them. The cost is one small allocation per
  ACCEPTED record; a REJECTED call still allocates nothing, which is the case
  that runs on every request. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, SyncObjs, Wirthy.AsyncQueue;

const
  { Eight is plenty for a log line and keeps the record POD-sized and copyable.
    Fields past this are dropped and counted, never written out of bounds.

    ponytail: fields are FLAT key/value strings, not a tree. A nested structure
    would need an allocation per level on a path that must stay cheap, and the
    record must remain copyable into a bounded queue. The ceiling is a field
    whose value is itself structured - an array of ids, say - which has to be
    formatted by the caller. The upgrade path is a TSerializable overload alongside
    these, once a caller genuinely needs depth; TSerializable is arena-owned, so that
    overload will need an arena passed in, which is exactly the plumbing this
    flat shape avoids. }
  LogMaxFields = 8;

  { How much Drain will deliver in one pass. A flood must not make one reactor
    turn unbounded - whatever is left waits for the next turn. }
  DefaultMaxPerDrain = 256;

  { Queue bound in RECORDS, not bytes. At the maximum record size this is a few
    MB, which is what this is willing to hold to avoid a blocking write. }
  DefaultQueueCapacity = 4096;

type
  { Ordered, so filtering is a comparison. llOff is the GREATEST value: it is a
    configuration sentinel meaning "emit nothing", never a level a record may
    carry. Being greatest is what lets one comparison disable everything. }
  TLogLevel = (llTrace, llDebug, llInfo, llWarn, llError, llFatal, llOff);

  { HOW a record reaches a sink.

    lmAsync enqueues and returns. The reactor's mode, and the default.
    lmSync delivers on the caller's stack. Correct for a tool, and WRONG on a
      reactor: a sink that blocks there stalls every connection. }
  TLogMode = (lmAsync, lmSync);

  TLogField = record
    Key: string;
    Value: string;
  end;

  { The record. Managed (owns its strings), because the queue must be able to
    hold a copy - see the unit header. A rejected log call never creates one. }
  TLogRecord = record
    Level: TLogLevel;
    { UTC, milliseconds since the Unix epoch. Not TDateTime: no floating point
      in something that may cross a thread, and it sorts. }
    TimeUnixMs: Int64;
    Message: string;
    FieldCount: Integer;
    Fields: array[0..LogMaxFields - 1] of TLogField;
  end;

  { OPEN SEAM. Implementing this is the whole extension mechanism: there is
    nothing to register and no enum to extend. }
  ILogSink = interface
    ['{8C2A5E14-7D3B-4F90-B6A1-5E0C9D4B71F2}']
    { Records below this are never handed to Write. The dispatcher filters
      first, so this is a second gate rather than the primary one. }
    function MinLevel: TLogLevel;
    { MUST NOT raise, and should not block for an unbounded time. A raise is
      caught and counted, so one bad sink cannot stop the others. }
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  TLogStats = record
    Emitted: Int64;      { records that reached at least one sink }
    Filtered: Int64;     { records dropped by level }
    SinkFailures: Int64; { a sink raised }
    { Records lost to the bound. Non-zero means the sinks could not keep up and
      exactly this many lines are missing - the only way "silent loss" stops
      being silent. }
    Dropped: Int64;
    Pending: Integer;    { records still queued }
  end;

  ELogError = class(Exception);
  ELogSealed = class(ELogError);

  TLogDispatcher = class
  private
    FSinks: TArray<ILogSink>;
    FSinkCount: Integer;
    FSealed: Boolean;
    FLevel: TLogLevel;
    FMode: TLogMode;
    { Nil in lmSync: a synchronous tool should not reserve a queue it never
      fills. Every use is guarded. }
    FQueue: TBoundedQueue<TLogRecord>;
    FFiltered: Int64;
    FEmitted: Int64;
    FFailures: Int64;
    procedure Deliver(const ARecord: TLogRecord);
  public
    constructor Create(AMode: TLogMode = lmAsync;
      ACapacity: Integer = DefaultQueueCapacity);
    destructor Destroy; override;

    { Raises ELogSealed once sealed. }
    procedure Add(const ASink: ILogSink);
    { Freeze the sink array. Idempotent. After this Emit is safe from any
      thread, provided each sink is itself thread-safe. }
    procedure Seal;
    function Sealed: Boolean;

    { THE FAST PATH. False means the caller must not build a message or fields.
      Allocation-free, and asserted so by measurement. }
    function Enabled(ALevel: TLogLevel): Boolean;

    { Filter once, then deliver (lmSync) or enqueue (lmAsync). Never raises. }
    procedure Emit(const ARecord: TLogRecord);

    { Move up to AMax records from the queue to the sinks. Returns how many were
      delivered. No-op in lmSync. Called once per reactor turn. }
    function Drain(AMax: Integer = DefaultMaxPerDrain): Integer;

    { Drain what remains, then flush the sinks. Call after the loop has stopped,
      never on a live reactor: a sink flush there is the blocking call this
      design exists to remove. }
    procedure Flush;

    function Stats: TLogStats;

    property Level: TLogLevel read FLevel write FLevel;
    property Mode: TLogMode read FMode;
  end;

function LogLevelName(ALevel: TLogLevel): string;
function ParseLogLevel(const AText: string; out ALevel: TLogLevel): Boolean;

{ UTC milliseconds since the epoch. }
function NowUnixMs: Int64;

function LogField(const AKey, AValue: string): TLogField;

{ Build a record with the fields copied in, truncated at LogMaxFields. The
  facade uses this so no caller assembles a TLogRecord by hand. }
function MakeLogRecord(ALevel: TLogLevel; const AMessage: string;
  const AFields: array of TLogField): TLogRecord;

{ ---- line formatting, shared by every text sink ----

  EXPOSED because escaping is the security property here, and a security
  property that can only be tested by capturing stderr is one that will not be
  tested. Every sink that writes text goes through these, so there is one
  implementation and one test. }

{ Escapes CR, LF and TAB so attacker-influenced text cannot forge a second log
  line. A record that interpolates a header or a URL is the normal case, not the
  exotic one. Returns the input unchanged when it needs no escaping, so the
  common path does not allocate twice. }
function EscapeLogText(const S: string): string;

{ UTC, fixed width: 2026-12-14T20:57:32.123Z. Fixed width so the message column
  does not shift and lines sort lexicographically. }
function FormatLogTime(AMs: Int64): string;

{ One record as a single line, WITHOUT a trailing line ending.

  Shape: `TIME LEVEL message key=value key=value`. The level is padded to five
  characters so the message starts in the same column on every line. }
function FormatLogLine(const ARecord: TLogRecord): string;

type
  { Discards everything. For tests and for a deliberately silent configuration. }
  TNullLogSink = class(TInterfacedObject, ILogSink)
  private
    FMin: TLogLevel;
  public
    constructor Create(AMinLevel: TLogLevel = llTrace);
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  { Writes one line to stderr per record.

    stderr, not stdout, because a log must not corrupt a program's real output.
    Flushed every line: a buffered log that vanishes on a crash is not a log.

    ponytail: this sink BLOCKS. A full stderr pipe stalls the writer, and on the
    reactor thread that is the head-of-line blocking docs/research/blocking-io.md
    measured. It is safe here only because the dispatcher never calls a sink from
    the reactor's stack in lmAsync - Drain runs on a later turn, and the queue is
    bounded so a stalled sink drops rather than grows. The upgrade path, if a
    blocked drain ever shows up in a profile, is a bounded ring buffer drained by
    a dedicated thread started AFTER fork. Not built because it has not been
    measured to matter, and a thread is a large thing to add on suspicion. }
  TConsoleLogSink = class(TInterfacedObject, ILogSink)
  private
    FMin: TLogLevel;
  public
    constructor Create(AMinLevel: TLogLevel = llTrace);
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
  end;

  { Appends lines to a file. The descriptor is opened at construction, so a bad
    path fails the BOOT rather than the first log line.

    THREADING: guarded by a critical section, because in lmAsync the drain runs
    on a loop thread while a worker may still hold the object.

    FORK NOTE: in a cluster the sink is constructed in the parent and inherited,
    so every worker shares one descriptor and one file offset. Interleaved lines
    are the operator's configuration choice; use one file per worker, or a
    single-process deployment, if that matters. }
  TFileLogSink = class(TInterfacedObject, ILogSink)
  private
    FMin: TLogLevel;
    FPath: string;
    FStream: TFileStream;
    FLock: TCriticalSection;
  public
    constructor Create(const APath: string; AMinLevel: TLogLevel = llTrace);
    destructor Destroy; override;
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
    property Path: string read FPath;
  end;

  { Keeps every line in memory, for tests: "did it log?" becomes an assertion
    rather than a grep of process output.

    COPIES the text. It never retains a record or a reference into one, because
    the dispatcher recycles records - the exact mistake this class exists to make
    convenient and safe. }
  TCaptureLogSink = class(TInterfacedObject, ILogSink)
  private
    FMin: TLogLevel;
    FLines: TStringList;
    FLock: TCriticalSection;
  public
    constructor Create(AMinLevel: TLogLevel = llTrace);
    destructor Destroy; override;
    function MinLevel: TLogLevel;
    procedure Write(const ARecord: TLogRecord);
    procedure Flush;
    procedure Clear;
    property Lines: TStringList read FLines;
    function Count: Integer;
  end;

implementation

const
  { Days between the Delphi TDateTime epoch (1899-12-30) and the Unix epoch
    (1970-01-01). 25569 is the standard constant; deriving it from a date
    library would add a dependency to save nothing. }
  UnixEpochDays = 25569.0;
  MsPerDay = 86400000.0;

function NowUnixMs: Int64;
var
  D: TDateTime;
begin
  { UTC, so a log from two machines in different zones still sorts. The value
    lands around 1.7e12, far inside a double's exact-integer range, so the
    conversion is lossless at millisecond resolution. }
  D := LocalTimeToUniversal(Now);
  Result := Round((D - UnixEpochDays) * MsPerDay);
end;

function LogLevelName(ALevel: TLogLevel): string;
begin
  { Initialise first, then a case with NO else: every enum value is covered, so
    an else would be unreachable - which -Sew treats as an error. }
  Result := 'unknown';
  case ALevel of
    llTrace: Result := 'trace';
    llDebug: Result := 'debug';
    llInfo:  Result := 'info';
    llWarn:  Result := 'warn';
    llError: Result := 'error';
    llFatal: Result := 'fatal';
    llOff:   Result := 'off';
  end;
end;

function ParseLogLevel(const AText: string; out ALevel: TLogLevel): Boolean;
var
  S: string;
begin
  { Lowercased, because an operator writing --log-level WARN in a systemd unit
    should not be told their configuration is invalid. An UNKNOWN token is still
    rejected: silently defaulting would let a typo like "wran" run at the wrong
    verbosity, which is worse than refusing to start. }
  ALevel := llInfo;
  S := LowerCase(Trim(AText));
  Result := True;
  if S = 'trace' then ALevel := llTrace
  else if S = 'debug' then ALevel := llDebug
  else if S = 'info' then ALevel := llInfo
  else if S = 'warn' then ALevel := llWarn
  else if S = 'error' then ALevel := llError
  else if S = 'fatal' then ALevel := llFatal
  else if S = 'off' then ALevel := llOff
  else Result := False;
end;

function LogField(const AKey, AValue: string): TLogField;
begin
  Result.Key := AKey;
  Result.Value := AValue;
end;

function MakeLogRecord(ALevel: TLogLevel; const AMessage: string;
  const AFields: array of TLogField): TLogRecord;
var
  I, N: Integer;
begin
  Result := Default(TLogRecord);
  Result.Level := ALevel;
  Result.TimeUnixMs := NowUnixMs;
  Result.Message := AMessage;
  N := Length(AFields);
  if N > LogMaxFields then
    N := LogMaxFields;
  Result.FieldCount := N;
  for I := 0 to N - 1 do
    Result.Fields[I] := AFields[I];
end;

{ TLogDispatcher }

constructor TLogDispatcher.Create(AMode: TLogMode;
  ACapacity: Integer);
begin
  inherited Create;
  FMode := AMode;
  FLevel := llWarn;
  FSealed := False;
  FSinkCount := 0;
  FSinks := nil;
  FFiltered := 0;
  FEmitted := 0;
  FFailures := 0;
  if AMode = lmAsync then
    FQueue := TBoundedQueue<TLogRecord>.Create(ACapacity)
  else
    FQueue := nil;
end;

destructor TLogDispatcher.Destroy;
begin
  { Dropping the queue releases any queued record's strings; without this the
    text of everything still pending would leak. Clear is explicit so it does
    not depend on the destructor's ordering. }
  if FQueue <> nil then
  begin
    FQueue.Clear;
    FQueue.Free;
  end;
  FSinks := nil;
  inherited;
end;

procedure TLogDispatcher.Add(const ASink: ILogSink);
var
  NewArr: TArray<ILogSink>;
  I: Integer;
begin
  if FSealed then
    raise ELogSealed.Create('LogCore: a sink cannot be added after Seal');
  if ASink = nil then
    Exit;
  { Grow one at a time. There are a handful of sinks and this runs at boot.

    ASSIGNED IN A LOOP, not Move'd: an interface array is managed, and a raw
    Move copies the pointers without incrementing refcounts, so the sinks would
    be freed while the dispatcher still pointed at them. }
  SetLength(NewArr, FSinkCount + 1);
  for I := 0 to FSinkCount - 1 do
    NewArr[I] := FSinks[I];
  NewArr[FSinkCount] := ASink;
  FSinks := NewArr;
  Inc(FSinkCount);
end;

procedure TLogDispatcher.Seal;
begin
  FSealed := True;
end;

function TLogDispatcher.Sealed: Boolean;
begin
  Result := FSealed;
end;

function TLogDispatcher.Enabled(ALevel: TLogLevel): Boolean;
begin
  { The three-part test, and all three parts earn their place:
      - llOff is never emittable, because it is a sentinel;
      - a level at or above the threshold is admitted;
      - a threshold of llOff admits nothing, which the comparison alone would
        get wrong since llOff >= llOff. }
  Result := (ALevel <> llOff) and (FLevel <> llOff) and (ALevel >= FLevel);
end;

procedure TLogDispatcher.Emit(const ARecord: TLogRecord);
begin
  if not Enabled(ARecord.Level) then
  begin
    Inc(FFiltered);
    Exit;
  end;
  case FMode of
    lmAsync:
      { Fire and forget. Push never blocks: when the queue is full it drops the
        OLDEST and counts it, which is the honest trade - a recent window plus a
        loss counter beats an unbounded heap or a stalled reactor. }
      FQueue.Push(ARecord);
    lmSync:
      Deliver(ARecord);
  end;
end;

function TLogDispatcher.Drain(AMax: Integer): Integer;
var
  R: TLogRecord;
begin
  Result := 0;
  if FQueue = nil then
    Exit;
  if AMax <= 0 then
    AMax := DefaultMaxPerDrain;
  { Bounded on purpose: draining to empty would let a log flood extend one
    reactor turn without limit, which is the same stall in a different shape. }
  while Result < AMax do
  begin
    if not FQueue.TryPop(R) then
      Break;
    Deliver(R);
    Inc(Result);
  end;
end;

procedure TLogDispatcher.Deliver(const ARecord: TLogRecord);
var
  I: Integer;
  Sink: ILogSink;
begin
  Inc(FEmitted);
  for I := 0 to FSinkCount - 1 do
  begin
    Sink := FSinks[I];
    if Sink = nil then
      Continue;
    { The sink's own threshold is a SECOND gate. Usually equal to the
      dispatcher's, but a sink may legitimately want only errors. }
    if ARecord.Level < Sink.MinLevel then
      Continue;
    try
      Sink.Write(ARecord);
    except
      { One bad sink must not stop the others, and must never reach the
        reactor. Counted rather than swallowed silently. }
      Inc(FFailures);
    end;
  end;
end;

procedure TLogDispatcher.Flush;
var
  R: TLogRecord;
  I: Integer;
  Sink: ILogSink;
begin
  if FQueue <> nil then
  begin
    { Unbounded on purpose HERE: this runs after the loop has stopped, so
      leaving records queued would lose accepted lines at shutdown. }
    while FQueue.TryPop(R) do
      Deliver(R);
  end;
  for I := 0 to FSinkCount - 1 do
  begin
    Sink := FSinks[I];
    if Sink = nil then
      Continue;
    try
      Sink.Flush;
    except
      Inc(FFailures);
    end;
  end;
end;

function TLogDispatcher.Stats: TLogStats;
begin
  Result := Default(TLogStats);
  Result.Emitted := FEmitted;
  Result.Filtered := FFiltered;
  Result.SinkFailures := FFailures;
  Result.Dropped := 0;
  Result.Pending := 0;
  if FQueue <> nil then
  begin
    Result.Dropped := FQueue.Dropped;
    Result.Pending := FQueue.Count;
  end;
end;

{ ---- line formatting, shared by every text sink ---- }

function EscapeLogText(const S: string): string;
var
  I: Integer;
  Needs: Boolean;
begin
  { Scan first, build only if needed. The overwhelmingly common case is a clean
    message, and that case must not allocate a second string. }
  Needs := False;
  for I := 1 to Length(S) do
    if (S[I] = #13) or (S[I] = #10) or (S[I] = #9) then
    begin
      Needs := True;
      Break;
    end;
  if not Needs then
    Exit(S);

  Result := '';
  for I := 1 to Length(S) do
    case S[I] of
      #13: Result := Result + '\r';
      #10: Result := Result + '\n';
      #9:  Result := Result + '\t';
    else
      Result := Result + S[I];
    end;
end;

function FormatLogTime(AMs: Int64): string;
var
  D: TDateTime;
  Y, M, Dy, H, Mi, S, Ms: Word;
begin
  { Rebuilt from the epoch rather than trusting a locale, so two machines
    produce identical text. DecodeDate/DecodeTime are in SysUtils, so no
    DateUtils dependency for one conversion. }
  D := (AMs / MsPerDay) + UnixEpochDays;
  DecodeDate(D, Y, M, Dy);
  DecodeTime(D, H, Mi, S, Ms);
  Result := Format('%.4d-%.2d-%.2dT%.2d:%.2d:%.2d.%.3dZ',
    [Y, M, Dy, H, Mi, S, Ms]);
end;

function FormatLogLine(const ARecord: TLogRecord): string;
var
  I: Integer;
  Level: string;
begin
  { Level padded to 5 so the message column never shifts; a log that reflows
    when an error appears is harder to scan than one that does not. }
  Level := LogLevelName(ARecord.Level);
  while Length(Level) < 5 do
    Level := Level + ' ';

  Result := FormatLogTime(ARecord.TimeUnixMs) + ' ' + Level + ' '
    + EscapeLogText(ARecord.Message);

  { Fields are escaped in BOTH halves: a value built from a header is the usual
    source of an injected line break. }
  for I := 0 to ARecord.FieldCount - 1 do
    Result := Result + ' ' + EscapeLogText(ARecord.Fields[I].Key) + '='
      + EscapeLogText(ARecord.Fields[I].Value);
end;

{ TNullLogSink }

constructor TNullLogSink.Create(AMinLevel: TLogLevel);
begin
  inherited Create;
  FMin := AMinLevel;
end;

function TNullLogSink.MinLevel: TLogLevel;
begin
  Result := FMin;
end;

procedure TNullLogSink.Write(const ARecord: TLogRecord);
begin
  { Deliberately empty. }
end;

procedure TNullLogSink.Flush;
begin
end;

{ TConsoleLogSink }

constructor TConsoleLogSink.Create(AMinLevel: TLogLevel);
begin
  inherited Create;
  FMin := AMinLevel;
end;

function TConsoleLogSink.MinLevel: TLogLevel;
begin
  Result := FMin;
end;

procedure TConsoleLogSink.Write(const ARecord: TLogRecord);
begin
  WriteLn(StdErr, FormatLogLine(ARecord));
end;

procedure TConsoleLogSink.Flush;
begin
  { WriteLn to a terminal or a pipe is unbuffered by the RTL, so there is
    nothing to flush. Kept as a no-op rather than removed, so a caller that
    flushes is correct without knowing the sink. }
end;

{ TFileLogSink }

constructor TFileLogSink.Create(const APath: string; AMinLevel: TLogLevel);
begin
  inherited Create;
  FMin := AMinLevel;
  FPath := APath;
  if Trim(APath) = '' then
    raise ELogError.Create('LogCore: a file sink needs a path');
  FLock := TCriticalSection.Create;
  try
    { APPEND, not truncate. fmCreate would wipe the previous run's log every
      restart, which is the opposite of what a log file is for - and an operator
      diagnosing a crash loop would lose exactly the evidence they need. }
    if FileExists(APath) then
      FStream := TFileStream.Create(APath, fmOpenWrite or fmShareDenyWrite)
    else
      FStream := TFileStream.Create(APath, fmCreate or fmShareDenyWrite);
    FStream.Seek(0, soEnd);
  except
    FLock.Free;
    raise;
  end;
end;

destructor TFileLogSink.Destroy;
begin
  FStream.Free;
  FLock.Free;
  inherited;
end;

function TFileLogSink.MinLevel: TLogLevel;
begin
  Result := FMin;
end;

procedure TFileLogSink.Write(const ARecord: TLogRecord);
var
  Line: string;
begin
  { Assembled outside the lock: formatting is the expensive half and needs no
    shared state. Only the write is serialised. }
  Line := FormatLogLine(ARecord) + LineEnding;
  FLock.Acquire;
  try
    if FStream <> nil then
      FStream.WriteBuffer(Line[1], Length(Line));
  finally
    FLock.Release;
  end;
end;

procedure TFileLogSink.Flush;
begin
  FLock.Acquire;
  try
    { TFileStream is unbuffered at this level, so there is nothing to push. The
      lock keeps a future change that adds buffering from splitting a line. }
  finally
    FLock.Release;
  end;
end;

{ TCaptureLogSink }

constructor TCaptureLogSink.Create(AMinLevel: TLogLevel);
begin
  inherited Create;
  FMin := AMinLevel;
  FLines := TStringList.Create;
  FLock := TCriticalSection.Create;
end;

destructor TCaptureLogSink.Destroy;
begin
  FLines.Free;
  FLock.Free;
  inherited;
end;

function TCaptureLogSink.MinLevel: TLogLevel;
begin
  Result := FMin;
end;

procedure TCaptureLogSink.Write(const ARecord: TLogRecord);
var
  Line: string;
begin
  { FormatLogLine returns a NEW string, so storing it copies by construction -
    the sink cannot accidentally retain a reference into a recycled record. }
  Line := FormatLogLine(ARecord);
  FLock.Acquire;
  try
    FLines.Add(Line);
  finally
    FLock.Release;
  end;
end;

procedure TCaptureLogSink.Flush;
begin
end;

procedure TCaptureLogSink.Clear;
begin
  FLock.Acquire;
  try
    FLines.Clear;
  finally
    FLock.Release;
  end;
end;

function TCaptureLogSink.Count: Integer;
begin
  FLock.Acquire;
  try
    Result := FLines.Count;
  finally
    FLock.Release;
  end;
end;

end.
