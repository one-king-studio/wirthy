unit Wirthy.QueueDriver;
{ The queue's wire protocol: RESP bytes in, RESP bytes out
  (docs/features/Queue/Queue_v1.DONE.md Phase 2).

  IT OWNS NO DATA. The store is shared by every connection on the thread and
  outlives every protocol instance; this unit owns only one connection's input
  bytes, reply bytes and arena.

  EVERY STORE OPERATION PARKS. docs/research/blocking-io.md is the rule: the
  reactor never blocks. A SQLite call is synchronous wherever it runs, so the
  driver asks the host to run it on a work-pool thread
  (`IQueueHost.ParkOnQueueOp`) and returns paPark. The reactor unwatches the
  socket, the outcome arrives on the pool's wake fd, and OnResume renders the
  reply through the ONE serialiser.

  THE BLOCKING POP IS THE SAME MECHANISM, WITH A LONGER WAIT: `BPOP` parks the
  connection and the HOST holds it until a job is ready or the timeout passes.
  That is the operation a cache does not have and the reason a queue is not "a
  few more cache commands" - but the metal is the seam the cache already built.

  THE REPLY SHAPE. RESP as the cache speaks it (the same codec), so a client
  can use the same library:
    PUSH  -> :<id>
    POP   -> *3 [:$id, :$attempts, $payload]   (or *-1 for nothing)
    BPOP  -> the same, or *-1 on timeout
    ACK   -> :1 / :0
    NACK  -> :1 / :0, or :2 when the job went dead
    QLEN  -> :n
    QUIT  -> +OK, then close

  NO PARSER STATE. The codec is stateless and resumable by retry (drNeedMore
  consumes nothing), the same property the cache's driver relies on. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Resp,
  Wirthy.NetProtocol, Wirthy.QueueSeam, Wirthy.Version;

const
  { Commands served per OnData call before the reactor is handed control back. }
  QueueMaxCommandsPerTurn = 64;
  QueueCommandOverhead = 1024;
  { The arena floor and the retain threshold, the same shape the cache uses: an
    idle connection must not hold the command cap. }
  QueueArenaFloorBytes = 8 * 1024;
  QueueRetainBytes = 4096;
  QueueDecodeMaxDepth = 8;
  { A payload bigger than this is refused before the store sees it. 1 MiB, the
    same cap the cache's values have - a job is a unit of work, not a file. }
  QueueDefaultMaxPayloadBytes = 1024 * 1024;

type
  TQueueDriverConfig = record
    MaxBufferedCommandBytes: PtrUInt;
    MaxOutputBytes: PtrUInt;
    RetainBytes: PtrUInt;
  end;

  { Why the driver decided to close. }
  TQueueFatalKind = (
    qfNone,
    qfBadFrame,
    qfEmptyCommand,
    qfInputTooLarge,
    qfArenaExhausted,
    qfInternal);

  { ONE CONNECTION. THREADING: every method is called on the reactor thread,
    for this connection only - the seam's contract. }
  TQueueDriver = class(TInterfacedObject, IConnectionProtocol, IResumableProtocol)
  private
    FConfig: TQueueDriverConfig;
    FHost: IProtocolHost;
    FSlot: Integer;
    FInput: AnsiString;
    FOut: AnsiString;
    FOutLen: PtrUInt;
    FArena: TArena;
    FClosed: Boolean;
    FLastFatal: TQueueFatalKind;
    FInputPeak: Integer;
    { THE PARKED OPERATION. FOp is what the outcome must be rendered INTO -
      OnResume has only a status and a body, not the verb that asked. }
    FOp: TQueueOpKind;
    FParked: Boolean;
    function DecodeLimits: TDecodeLimits;
    procedure AppendBytes(const AData: Pointer; ALen: PtrUInt);
    procedure EnsureArenaFor(ANeed: PtrUInt);
    function Encode(const AReply: TSerializable): Boolean;
    function ReplyBytes(const AText: AnsiString): TSerializable;
    function ReplyError(const AMessage: string): TSerializable;
    { A command error: sets the reply and answers False, so `Exit(CmdError(..))`
      both assigns AReply and reports "not consumed". }
    function CmdError(const AMessage: string;
      out AReply: TSerializable): Boolean;
    function ReplySimple(const AMessage: string): TSerializable;
    function ReplyInt(AValue: Int64): TSerializable;
    function ReplyNull: TSerializable;
    function ArgSlice(const AArgv: TSerializable; APos: Integer;
      out ASlice: TSlice): Boolean;
    function Fatal(const AMessage: string; AKind: TQueueFatalKind): TProtocolAction;
    function Park(const AOp: TQueueOp): Boolean;
    { THE SYNCHRONOUS PATH - every op except a waiting BPOP. }
    function TryNow(const AOp: TQueueOp; out AReply: TSerializable): Boolean;
    { BPOP's short-circuit: a plain pop inline; AEmpty says to park. }
    function TryNowPop(const AOp: TQueueOp; out AReply: TSerializable;
      out AEmpty: Boolean): Boolean;
    { Dispatch one decoded command. Returns the action and, when it did not
      park, the reply to encode. }
    function HandleCommand(const AArgv: TSerializable;
      out AAct: TProtocolAction; out AReply: TSerializable): Boolean;
    function RenderOutcome(AStatus: Word; const ABody: string): TSerializable;
  public
    constructor Create(const AConfig: TQueueDriverConfig;
      AHost: IProtocolHost; ASlot: Integer);
    destructor Destroy; override;

    function OnData(const AIncoming: TSlice): TProtocolAction;
    function OnResume: TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;

    property LastFatal: TQueueFatalKind read FLastFatal;
    function PendingInputBytes: Integer;
  end;

  { THE FACTORY: one driver per connection, for `Core.ProtocolFactory`. }
  TQueueMaker = class
  private
    FConfig: TQueueDriverConfig;
  public
    constructor Create(const AConfig: TQueueDriverConfig);
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

function DefaultQueueDriverConfig: TQueueDriverConfig;

implementation

const
  { The blocking-pop outcome's body: an 8-byte id, an 8-byte attempts count,
    then the payload bytes. Fixed-size prefix, so the driver needs no
    separator and a payload may contain anything. }
  QueueJobPrefixBytes = 16;

function DefaultQueueDriverConfig: TQueueDriverConfig;
begin
  Result.MaxBufferedCommandBytes :=
    QueueDefaultMaxPayloadBytes + QueueCommandOverhead;
  Result.MaxOutputBytes := QueueDefaultMaxPayloadBytes + QueueCommandOverhead;
  Result.RetainBytes := QueueRetainBytes;
end;

{ A BYTE COPY of a slice: a park request must not hold a pointer into this
  connection's arena, which dies at the next command. }
function SliceBytesOf(const S: TSlice): AnsiString;
begin
  SetLength(Result, S.Len);
  if S.Len > 0 then
    Move(S.P^, Result[1], S.Len);
end;

{ A strict base-10 Int64: optional '-' then digits. The same rule the cache
  uses for its arguments. }
function ParseInt64Arg(const S: TSlice; out V: Int64): Boolean;
var
  I: PtrUInt;
  Neg: Boolean;
  Acc, Limit: QWord;
  D: Integer;
begin
  Result := False;
  V := 0;
  if S.Len = 0 then
    Exit;
  I := 0;
  Neg := False;
  if S.P[0] = Ord('-') then
  begin
    Neg := True;
    I := 1;
  end;
  if I >= S.Len then
    Exit;
  if Neg then
    Limit := QWord(High(Int64)) + 1
  else
    Limit := QWord(High(Int64));
  Acc := 0;
  while I < S.Len do
  begin
    if (S.P[I] < Ord('0')) or (S.P[I] > Ord('9')) then
      Exit;
    D := S.P[I] - Ord('0');
    if Acc > (Limit - QWord(D)) div 10 then
      Exit;
    Acc := Acc * 10 + QWord(D);
    Inc(I);
  end;
  if Neg then
  begin
    if Acc = QWord(High(Int64)) + 1 then
      V := Low(Int64)
    else
      V := -Int64(Acc);
  end
  else
    V := Int64(Acc);
  Result := True;
end;

{ Sanitise client bytes before they go into an error: truncate and filter to
  $20..$7E. The encoder writes '-' + text + CRLF, so a verb with a CRLF in it
  would otherwise forge a second reply. }
function Sanitise(const AText: string): string;
var
  I, N: Integer;
  C: Char;
begin
  Result := '';
  N := Length(AText);
  if N > 32 then
    N := 32;
  for I := 1 to N do
  begin
    C := AText[I];
    if (C >= #$20) and (C <= #$7E) then
      Result := Result + C
    else
      Result := Result + '?';
  end;
end;

constructor TQueueDriver.Create(const AConfig: TQueueDriverConfig;
  AHost: IProtocolHost; ASlot: Integer);
begin
  inherited Create;
  FConfig := AConfig;
  FHost := AHost;
  FSlot := ASlot;
  FInput := '';
  FOut := '';
  FOutLen := 0;
  FClosed := False;
  FLastFatal := qfNone;
  FInputPeak := 0;
  FParked := False;
  FOp := qoPush;
  FArena.Init(QueueArenaFloorBytes, False);
end;

destructor TQueueDriver.Destroy;
begin
  FArena.Done;
  inherited;
end;

function TQueueDriver.DecodeLimits: TDecodeLimits;
begin
  Result.MaxDepth := QueueDecodeMaxDepth;
  Result.MaxBytes := FConfig.MaxBufferedCommandBytes;
  Result.MaxItems := RespDefaultMaxItems;
end;

function TQueueDriver.PendingInputBytes: Integer;
begin
  Result := Length(FInput);
end;

procedure TQueueDriver.AppendBytes(const AData: Pointer; ALen: PtrUInt);
var
  N: Integer;
begin
  if ALen = 0 then
    Exit;
  N := Length(FInput);
  SetLength(FInput, N + Integer(ALen));
  Move(AData^, FInput[N + 1], ALen);
  if Length(FInput) > FInputPeak then
    FInputPeak := Length(FInput);
end;

procedure TQueueDriver.EnsureArenaFor(ANeed: PtrUInt);
var
  NewCap: PtrUInt;
begin
  if ANeed <= FArena.Capacity then
    Exit;
  NewCap := FArena.Capacity;
  if NewCap < QueueArenaFloorBytes then
    NewCap := QueueArenaFloorBytes;
  while NewCap < ANeed do
    NewCap := NewCap * 2;
  if NewCap > FConfig.MaxBufferedCommandBytes then
    NewCap := FConfig.MaxBufferedCommandBytes;
  FArena.Done;
  FArena.Init(NewCap, False);
end;

function TQueueDriver.ReplyBytes(const AText: AnsiString): TSerializable;
begin
  if Length(AText) = 0 then
    Result := ValueKindOf(@FArena, vkBytes, nil, 0)
  else
    Result := ValueKindOf(@FArena, vkBytes, PByte(@AText[1]),
      PtrUInt(Length(AText)));
end;

function TQueueDriver.ReplyError(const AMessage: string): TSerializable;
var
  B: AnsiString;
begin
  B := AnsiString(AMessage);
  Result := ValueKindOf(@FArena, vkSimpleError, PByte(@B[1]),
    PtrUInt(Length(B)));
end;

function TQueueDriver.CmdError(const AMessage: string;
  out AReply: TSerializable): Boolean;
begin
  { Answers False so `Exit(CmdError(..))` reads as "the command is done and its
    error reply is AReply". }
  AReply := ReplyError(AMessage);
  Result := False;
end;

function TQueueDriver.ReplySimple(const AMessage: string): TSerializable;
var
  B: AnsiString;
begin
  B := AnsiString(AMessage);
  Result := ValueKindOf(@FArena, vkSimpleString, PByte(@B[1]),
    PtrUInt(Length(B)));
end;

function TQueueDriver.ReplyInt(AValue: Int64): TSerializable;
begin
  Result := ValueInt64(AValue);
end;

function TQueueDriver.ReplyNull: TSerializable;
begin
  Result := ValueNull;
end;

function TQueueDriver.ArgSlice(const AArgv: TSerializable; APos: Integer;
  out ASlice: TSlice): Boolean;
var
  Item: TSerializable;
begin
  Result := ValueAt(AArgv, APos, Item);
  if Result then
  begin
    if not (Item.Kind in [vkBytes, vkSimpleString]) then
      Exit(False);
    ASlice := SliceOf(Item.Data, Item.DataLen);
  end;
end;

function TQueueDriver.Encode(const AReply: TSerializable): Boolean;
var
  Opts: TEncodeOptions;
  Written: PtrUInt;
  Err: TCodecError;
  Room, Cap: PtrUInt;
  I: Integer;
begin
  Opts := DefaultEncodeOptions;
  Opts.Version := rv2;

  { GROW TO FIT, DO NOT ALLOCATE THE CAP: the same lesson the cache's Encode
    documents - a megabyte allocated for a 5-byte "+OK" is a 4x slowdown under
    concurrent connections. }
  Room := FConfig.MaxOutputBytes - FOutLen;
  if Room = 0 then
    Exit(False);
  Cap := 256;
  if Cap > Room then
    Cap := Room;
  for I := 0 to 24 do
  begin
    SetLength(FOut, Integer(FOutLen + Cap));
    if RespEncode(AReply, Opts, PByte(@FOut[FOutLen + 1]), Cap, Written,
      Err) then
    begin
      Inc(FOutLen, Written);
      SetLength(FOut, Integer(FOutLen));
      Exit(True);
    end;
    if Cap >= Room then
      Break;
    Cap := Cap * 2;
    if Cap > Room then
      Cap := Room;
  end;
  Result := False;
end;

function TQueueDriver.Park(const AOp: TQueueOp): Boolean;
var
  QHost: IQueueHost;
begin
  Result := False;
  if FHost = nil then
    Exit;
  if not Supports(FHost, IQueueHost, QHost) then
    Exit;
  Result := QHost.ParkOnQueueOp(FSlot, AOp);
end;

function TQueueDriver.TryNow(const AOp: TQueueOp;
  out AReply: TSerializable): Boolean;
var
  QHost: IQueueHost;
  Status: Word;
  Body: string;
begin
  { THE SYNCHRONOUS PATH. Every op except a WAITING BPOP runs here, on the
    reactor thread, and answers inline - no pool job, no drain, no resume.
    With synchronous=NORMAL a store operation is ~30 us on a real disk, and
    the two thread hand-offs a park cost were the whole gap between 53k/s
    in-process and 8.6k/s over a socket.

    A HOST THAT CANNOT RUN SYNCHRONOUSLY (a stub, a worker with no store) is
    not an error: the caller then parks, which is what it did before this path
    existed. TryNow only reports "answered inline". }
  Result := False;
  if FHost = nil then
    Exit;
  if not Supports(FHost, IQueueHost, QHost) then
    Exit;
  if not QHost.RunQueueOpNow(AOp, Status, Body) then
    Exit;
  { RenderOutcome reads FOp, so it is set before the render - the same field
    the parked path would have set. }
  FOp := AOp.Kind;
  AReply := RenderOutcome(Status, Body);
  Result := True;
end;

function TQueueDriver.TryNowPop(const AOp: TQueueOp; out AReply: TSerializable;
  out AEmpty: Boolean): Boolean;
var
  QHost: IQueueHost;
  Status: Word;
  Body: string;
begin
  { THE BPOP SHORT-CIRCUIT: try a PLAIN pop inline, and only park when there
    is really nothing to take. A job already waiting is answered here with no
    waiter registered and no pool thread involved.

    AEmpty means "the queue is empty, go and park"; True with AEmpty False
    means answered inline; False means the host cannot run synchronously, so
    the caller parks as the fallback. }
  Result := False;
  AEmpty := False;
  if FHost = nil then
    Exit;
  if not Supports(FHost, IQueueHost, QHost) then
    Exit;
  if not QHost.RunQueueOpNow(AOp, Status, Body) then
    Exit;
  if Status = QueueOpEmpty then
  begin
    AEmpty := True;
    Exit(True);
  end;
  FOp := AOp.Kind;
  AReply := RenderOutcome(Status, Body);
  Result := True;
end;

function TQueueDriver.Fatal(const AMessage: string;
  AKind: TQueueFatalKind): TProtocolAction;
begin
  if not Encode(ReplyError(AMessage)) then
    ;
  FClosed := True;
  FLastFatal := AKind;
  Result := paClose;
end;

function TQueueDriver.HandleCommand(const AArgv: TSerializable;
  out AAct: TProtocolAction; out AReply: TSerializable): Boolean;
var
  Verb, Arg, Val: TSlice;
  Total: Integer;
  Op: TQueueOp;
  N: Int64;
  Empty: Boolean;
begin
  { A CONSUMED COMMAND: True means the caller must not encode AReply when the
    action is paPark. }
  Result := True;
  AAct := paRespond;
  AReply := ValueNull;
  if not ArgSlice(AArgv, 0, Verb) then
  begin
    AReply := ReplyError('ERR Protocol error: empty command');
    Exit;
  end;
  Total := AArgv.Total;

  { ---- QUIT -------------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'QUIT') then
  begin
    FClosed := True;
    AReply := ReplySimple('OK');
    AAct := paClose;
    Exit;
  end;

  { ---- PUSH queue payload [due_in_ms] ------------------------------------ }
  if SliceEqNoCase(Verb, 'PUSH') then
  begin
    if (Total < 3) or (Total > 4) then
      Exit(CmdError('ERR wrong number of arguments for ''push'' command',
        AReply));
    Op := Default(TQueueOp);
    Op.Kind := qoPush;
    ArgSlice(AArgv, 1, Arg);
    Op.Queue := string(SliceBytesOf(Arg));
    ArgSlice(AArgv, 2, Val);
    Op.Payload := SliceBytesOf(Val);
    if PtrUInt(Length(Op.Payload)) > QueueDefaultMaxPayloadBytes then
    begin
      AReply := ReplyError('ERR payload exceeds maximum allowed size');
      Exit;
    end;
    Op.Headers := '';
    if Total = 4 then
    begin
      ArgSlice(AArgv, 3, Val);
      if not ParseInt64Arg(Val, N) then
        Exit(CmdError('ERR value is not an integer or out of range', AReply));
      if N < 0 then
        Exit(CmdError('ERR invalid due time', AReply));
      { RELATIVE IN, ABSOLUTE STORED. The host owns the store's clock, so the
        driver must not compute the deadline itself. }
      Op.DueAtMs := N;
    end;
    if TryNow(Op, AReply) then
      Exit;
    { NO SYNCHRONOUS PATH (a host with no store): park, as before. }
    if Park(Op) then
    begin
      FOp := Op.Kind;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := ReplyError('ERR queue unavailable');
    Exit;
  end;

  { ---- POP queue [visibility_ms] ------------------------------------------ }
  if SliceEqNoCase(Verb, 'POP') then
  begin
    if (Total < 2) or (Total > 3) then
      Exit(CmdError('ERR wrong number of arguments for ''pop'' command',
        AReply));
    Op := Default(TQueueOp);
    Op.Kind := qoPop;
    ArgSlice(AArgv, 1, Arg);
    Op.Queue := string(SliceBytesOf(Arg));
    if Total = 3 then
    begin
      ArgSlice(AArgv, 2, Val);
      if not ParseInt64Arg(Val, N) then
        Exit(CmdError('ERR value is not an integer or out of range', AReply));
      if N < 0 then
        Exit(CmdError('ERR invalid visibility', AReply));
      Op.VisibilityMs := N;
    end;
    if TryNow(Op, AReply) then
      Exit;
    { NO SYNCHRONOUS PATH (a host with no store): park, as before. }
    if Park(Op) then
    begin
      FOp := Op.Kind;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := ReplyError('ERR queue unavailable');
    Exit;
  end;

  { ---- BPOP queue [timeout_ms] ------------------------------------------- }
  if SliceEqNoCase(Verb, 'BPOP') then
  begin
    if (Total < 2) or (Total > 3) then
      Exit(CmdError('ERR wrong number of arguments for ''bpop'' command',
        AReply));
    Op := Default(TQueueOp);
    Op.Kind := qoBlockPop;
    ArgSlice(AArgv, 1, Arg);
    Op.Queue := string(SliceBytesOf(Arg));
    if Total = 3 then
    begin
      ArgSlice(AArgv, 2, Val);
      if not ParseInt64Arg(Val, N) then
        Exit(CmdError('ERR value is not an integer or out of range', AReply));
      if N < 0 then
        Exit(CmdError('ERR invalid timeout', AReply));
      Op.TimeoutMs := N;
    end;
    { THE SHORT-CIRCUIT: try a plain pop inline first. A job already waiting is
      answered HERE - no waiter registered, no pool thread, no park. Only when
      the queue really is empty does this park for the wait; a host that cannot
      run synchronously falls through to the park as well. }
    if TryNowPop(Op, AReply, Empty) and (not Empty) then
      Exit;
    if Park(Op) then
    begin
      FOp := qoBlockPop;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := ReplyError('ERR queue unavailable');
    Exit;
  end;

  { ---- ACK id ------------------------------------------------------------ }
  if SliceEqNoCase(Verb, 'ACK') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''ack'' command',
        AReply));
    ArgSlice(AArgv, 1, Val);
    if not ParseInt64Arg(Val, N) then
      Exit(CmdError('ERR value is not an integer or out of range', AReply));
    Op := Default(TQueueOp);
    Op.Kind := qoAck;
    Op.Id := N;
    if TryNow(Op, AReply) then
      Exit;
    { NO SYNCHRONOUS PATH (a host with no store): park, as before. }
    if Park(Op) then
    begin
      FOp := Op.Kind;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := ReplyError('ERR queue unavailable');
    Exit;
  end;

  { ---- NACK id [retry_in_ms] --------------------------------------------- }
  if SliceEqNoCase(Verb, 'NACK') then
  begin
    if (Total < 2) or (Total > 3) then
      Exit(CmdError('ERR wrong number of arguments for ''nack'' command',
        AReply));
    ArgSlice(AArgv, 1, Val);
    if not ParseInt64Arg(Val, N) then
      Exit(CmdError('ERR value is not an integer or out of range', AReply));
    Op := Default(TQueueOp);
    Op.Kind := qoNack;
    Op.Id := N;
    if Total = 3 then
    begin
      ArgSlice(AArgv, 2, Val);
      if not ParseInt64Arg(Val, N) then
        Exit(CmdError('ERR value is not an integer or out of range', AReply));
      if N < 0 then
        Exit(CmdError('ERR invalid retry time', AReply));
      Op.RetryAtMs := N;
    end;
    if TryNow(Op, AReply) then
      Exit;
    { NO SYNCHRONOUS PATH (a host with no store): park, as before. }
    if Park(Op) then
    begin
      FOp := Op.Kind;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := ReplyError('ERR queue unavailable');
    Exit;
  end;

  { ---- QLEN queue -------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'QLEN') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''qlen'' command',
        AReply));
    Op := Default(TQueueOp);
    Op.Kind := qoCount;
    ArgSlice(AArgv, 1, Arg);
    Op.Queue := string(SliceBytesOf(Arg));
    if TryNow(Op, AReply) then
      Exit;
    { NO SYNCHRONOUS PATH (a host with no store): park, as before. }
    if Park(Op) then
    begin
      FOp := Op.Kind;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := ReplyError('ERR queue unavailable');
    Exit;
  end;

  { ---- INFO -------------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'INFO') then
  begin
    AReply := ReplyBytes(AnsiString('wirthy_version:' + WirthyVersion + #13#10 +
      'role:queue'#13#10));
    Exit;
  end;

  AReply := ReplyError('ERR unknown command ''' +
    Sanitise(string(SliceText(Verb))) + '''');
end;

function TQueueDriver.RenderOutcome(AStatus: Word;
  const ABody: string): TSerializable;
var
  Job: TSerializable;
  Id, Attempts: Int64;
  Payload: AnsiString;
begin
  case AStatus of
    QueueOpEmpty:
      { NOTHING TO POP IS NOT AN ERROR: a nil array, which is what a client
        reads as "no job". }
      Exit(ReplyNull);
    QueueOpFull:
      Exit(ReplyError('ERR queue full'));
    QueueOpDead:
      Exit(ReplyInt(2));
    QueueOpError:
      Exit(ReplyError('ERR ' + Sanitise(ABody)));
  end;
  { QueueOpOk: the reply depends on WHICH operation parked. }
  case FOp of
    qoPush, qoCount:
      Exit(ReplyInt(StrToInt64Def(ABody, 0)));
    qoAck, qoNack:
      if ABody = '1' then
        Exit(ReplyInt(1))
      else
        Exit(ReplyInt(0));
    qoPop, qoBlockPop:
      begin
        { THE JOB: id, attempts, payload. An empty body means nothing was
          ready - which the host may legitimately answer after a timeout. }
        if Length(ABody) < QueueJobPrefixBytes then
          Exit(ReplyNull);
        Move(ABody[1], Id, 8);
        Move(ABody[9], Attempts, 8);
        Payload := Copy(ABody, QueueJobPrefixBytes + 1,
          Length(ABody) - QueueJobPrefixBytes);
        Job := ValueAggregate(vkArray);
        ValueAppend(@FArena, Job, ValueInt64(Id));
        ValueAppend(@FArena, Job, ValueInt64(Attempts));
        ValueAppend(@FArena, Job, ReplyBytes(Payload));
        Exit(Job);
      end;
  else
    Result := ReplyNull;
  end;
end;

function TQueueDriver.OnResume: TProtocolAction;
var
  Status: Word;
  Body: string;
  Reply: TSerializable;
begin
  Result := paContinue;
  if not FParked then
    Exit(paContinue);
  FParked := False;
  Status := 0;
  Body := '';
  if (FHost = nil) or (not FHost.TakeParked(FSlot, Status, Body)) then
  begin
    if not Encode(ReplyError('ERR queue operation lost')) then
      Exit(Fatal('ERR internal error', qfInternal));
    Exit(paRespond);
  end;
  Reply := RenderOutcome(Status, Body);
  if not Encode(Reply) then
    Exit(Fatal('ERR Protocol error: command too large', qfArenaExhausted));
  Result := paRespond;
end;

function TQueueDriver.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Consumed: PtrUInt;
  Value: TSerializable;
  Err: TCodecError;
  Res: TDecodeResult;
  Reply: TSerializable;
  Served: Integer;
  Act, CmdAct: TProtocolAction;
begin
  if FClosed then
    Exit(paClose);
  try
    if AIncoming.Len > 0 then
    begin
      AppendBytes(AIncoming.P, AIncoming.Len);
      if PtrUInt(Length(FInput)) > FConfig.MaxBufferedCommandBytes then
        Exit(Fatal('ERR Protocol error: request too large', qfInputTooLarge));
    end;

    Act := paContinue;
    Served := 0;
    while (Served < QueueMaxCommandsPerTurn) and (Length(FInput) > 0) do
    begin
      if FOutLen >= FConfig.MaxOutputBytes then
      begin
        Act := paRespond;
        Break;
      end;

      FArena.Reset;
      if (FArena.Capacity > QueueArenaFloorBytes)
        and (PtrUInt(Length(FInput)) <= QueueArenaFloorBytes) then
      begin
        FArena.Done;
        FArena.Init(QueueArenaFloorBytes, False);
      end;
      EnsureArenaFor(PtrUInt(Length(FInput)));
      Res := DecodeResp3(SliceOf(PAnsiChar(FInput), PtrUInt(Length(FInput))),
        @FArena, DecodeLimits, Value, Consumed, Err);
      if Res = drNeedMore then
        Break;
      if Res = drError then
        Exit(Fatal('ERR Protocol error: ' + Sanitise(Err.Detail), qfBadFrame));
      if (Value.Kind <> vkArray) or (Value.Total = 0) then
        Exit(Fatal('ERR Protocol error: empty command', qfEmptyCommand));

      CmdAct := paRespond;
      Reply := ValueNull;
      HandleCommand(Value, CmdAct, Reply);
      if Consumed > 0 then
        Delete(FInput, 1, Consumed);
      if CmdAct = paPark then
      begin
        { THE COMMAND IS CONSUMED AND THE CONNECTION PARKS. Any bytes still
          buffered stay there and drain after the resumed reply flushes. }
        Result := paPark;
        Exit;
      end;
      if not Encode(Reply) then
        Exit(Fatal('ERR Protocol error: command too large', qfArenaExhausted));
      Inc(Served);
      if CmdAct = paClose then
      begin
        Act := paClose;
        Break;
      end;
      Act := paRespond;
    end;
    if (Length(FInput) = 0) and (FInputPeak > Integer(FConfig.RetainBytes)) then
    begin
      FInput := '';
      FInputPeak := 0;
    end;
    Result := Act;
  except
    on E: Exception do
      Result := Fatal('ERR internal error', qfInternal);
  end;
end;

function TQueueDriver.TakeOutput: TSlice;
begin
  if FOutLen = 0 then
  begin
    if Length(FOut) > Integer(FConfig.RetainBytes) then
      FOut := '';
    Exit(SliceEmpty);
  end;
  Result := SliceOf(PAnsiChar(FOut), FOutLen);
  FOutLen := 0;
end;

procedure TQueueDriver.OnClosed;
begin
  FClosed := True;
end;

function TQueueDriver.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TQueueDriver.IsLongLived: Boolean;
begin
  Result := True;
end;

constructor TQueueMaker.Create(const AConfig: TQueueDriverConfig);
begin
  inherited Create;
  FConfig := AConfig;
end;

function TQueueMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  Result := TQueueDriver.Create(FConfig, AHost, ASlot);
end;

end.
