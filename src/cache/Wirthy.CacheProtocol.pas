unit Wirthy.CacheProtocol;
{ The cache's wire protocol: RESP bytes in, RESP bytes out (docs/features/Cache/).

  IT OWNS NO DATA. The store is shared by every connection on the thread and
  outlives every protocol instance; this unit owns only one connection's input
  bytes, reply bytes, arena and negotiated reply version.

  NO PARSER STATE. The codec is stateless and resumable by retry (drNeedMore
  consumes nothing), so a partial frame is simply left in FInput and the whole
  buffer is re-scanned on the next call. The cost is the O(n^2) re-scan the codec
  documents, bounded by the input cap.

  EVERY REPLY GOES THROUGH RespEncode. There is no hand-written reply string
  here - the encoder is the only writer, which is what makes RESP2/RESP3 and the
  reply-injection guards one implementation rather than several. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable, Wirthy.Resp,
  Wirthy.NetProtocol, Wirthy.CacheStore, Wirthy.Version;

const
  { THE OUTPUT CAP IS NOT A CONSTANT ANY MORE: it is DERIVED from the store's
    MaxValueBytes by DefaultCacheProtocolConfig, because a single reply is at
    most MaxValueBytes + a small header. A constant would either be too small
    for a 1 MiB value (the bug this fixes) or too big for a small cap. }
  { Commands served per OnData call before the reactor is handed control back.
    Bounds a pipelining client's share of a turn. }
  CacheMaxCommandsPerTurn = 64;
  { Shell of a command: `*N`, `$len` per argument, CRLFs, the verb. A 5-argument
    SET with a max-value payload is ~= MaxValueBytes + 64 bytes. }
  CacheCommandOverhead = 1024;
  { The arena's FLOOR, for a connection that has not yet sent a big command.
    The arena is sized from the command in hand, not from the value cap: a
    connection idle at a 1 MiB cap must not hold 1 MiB of arena, which is the
    per-connection cost the SPEC warns about. }
  CacheArenaFloorBytes = 8 * 1024;
  { A buffer that is empty and above this is released at the end of the turn, so
    an idle connection does not hold the 64 KiB it once needed. }
  CacheRetainBytes = 4096;
  { Decode depth: a command nests one level (an array of strings) and 8 leaves
    room for a malformed frame to be reported as a protocol error rather than a
    depth failure. }
  CacheDecodeMaxDepth = 8;

type
  TCacheProtocolConfig = record
    { SHARED, not owned. Every connection on the thread points at the same
      store, and the store outlives every protocol. }
    Store: TCacheStore;
    { DERIVED from the store's MaxValueBytes by DefaultCacheProtocolConfig, so
      it cannot be configured too small. A field only so a test can shrink it. }
    MaxBufferedCommandBytes: PtrUInt;
    MaxOutputBytes: PtrUInt;
    RetainBytes: PtrUInt;
  end;

function DefaultCacheProtocolConfig(AStore: TCacheStore): TCacheProtocolConfig;

type
  { Why the driver decided to close. The reply text is the wire contract; this is
    what a test and a log record carry. }
  TCacheFatalKind = (
    cfNone,            { not closing }
    cfBadFrame,        { the codec returned drError }
    cfEmptyCommand,
    cfNotAString,      { a non-string-shaped argument }
    cfInputTooLarge,   { past MaxBufferedCommandBytes }
    cfArenaExhausted,  { a complete-but-unallocatable command }
    cfInternal);       { an unexpected exception - always the last resort }

  { ONE CONNECTION.

    THREADING: every method is called on the reactor thread, for this connection
    only - the seam's contract, and it is what lets the store be lock-free.

    PER-CONNECTION STATE IS THREE THINGS: the bytes not yet consumed, the reply
    bytes not yet taken, and the negotiated reply version. Nothing else lives
    here - the data belongs to the store. }
  TCacheProtocol = class(TInterfacedObject, IConnectionProtocol)
  private
    FStore: TCacheStore;
    FConfig: TCacheProtocolConfig;
    FHost: IProtocolHost;
    FSlot: Integer;
    FInput: AnsiString;
    FOut: AnsiString;
    FOutLen: PtrUInt;
    FArena: TArena;
    FVersion: TRespVersion;
    FClosed: Boolean;
    FLastFatal: TCacheFatalKind;
    FInputPeak: Integer;
    { THE PEAK OUTPUT BUFFER SIZE ASKED FOR, for a test surface. Encode sets
      SetLength(FOut, FOutLen+Cap) then trims to the written length, so after a
      reply the capacity is unobservable - and the regression this exists to
      catch (allocate the WHOLE remaining cap per reply) is a capacity bug that
      no behavioural test would see. }
    FOutPeak: Integer;
    function DecodeLimits: TDecodeLimits;
    procedure AppendBytes(const AData: Pointer; ALen: PtrUInt);
    { Make the arena big enough for the command that is about to be decoded.
      Called BETWEEN commands, right after Reset - which is the only safe place,
      because a relocation would dangle every pointer already in a value graph
      (TArena.Base says so). }
    procedure EnsureArenaFor(ANeed: PtrUInt);
    function Encode(const AReply: TSerializable): Boolean;
    function HandleCommand(const AArgv: TSerializable): TSerializable;
    function HandleHello: TSerializable;
    function InfoSection(const ASection: string): AnsiString;
    function CmdError(const AMessage: string): TSerializable;
    function ReplyBytes(const AText: AnsiString): TSerializable;
    function ReplyError(const AMessage: string): TSerializable;
    function ReplySimple(const AMessage: string): TSerializable;
    function ReplyInt(AValue: Int64): TSerializable;
    function ReplyNull: TSerializable;
    function ArgSlice(const AArgv: TSerializable; APos: Integer;
      out ASlice: TSlice): Boolean;
    function Fatal(const AMessage: string; AKind: TCacheFatalKind): TProtocolAction;
  public
    constructor Create(AStore: TCacheStore; const AConfig: TCacheProtocolConfig;
      AHost: IProtocolHost; ASlot: Integer);
    destructor Destroy; override;

    function OnData(const AIncoming: TSlice): TProtocolAction;
    function TakeOutput: TSlice;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;

    { Test surface: reachable with no socket and no reactor. }
    property ReplyVersion: TRespVersion read FVersion;
    property PendingOutput: PtrUInt read FOutLen;
    property Store: TCacheStore read FStore;
    property LastFatal: TCacheFatalKind read FLastFatal;
    function PendingInputBytes: Integer;
    { The largest output buffer Encode has asked for, in bytes. A small reply
      must NOT have asked for the whole MaxOutputBytes cap - the regression it
      guards against was a 1 MiB allocation for a 5-byte "+OK". }
    function OutputPeakBytes: Integer;
    { Bytes handed out of the per-connection arena since the last Reset. A GET
      hit must not grow it (that is what ValueBytesView is for). }
    function ArenaUsed: PtrUInt;
    { The arena's CURRENT size. An idle connection's must stay at the floor: the
      cap is a 1 MiB value and an arena that size per connection is the cost
      decision 18 says must not be paid. }
    function ArenaCapacity: PtrUInt;
  end;

  { THE FACTORY. TProtocolFactory is `of object`, so it must be a method of
    something: one maker per store, passed to the reactor as
    `Core.ProtocolFactory := Maker.MakeOne`. }
  TCacheMaker = class
  private
    FStore: TCacheStore;
    FConfig: TCacheProtocolConfig;
  public
    constructor Create(AStore: TCacheStore;
      const AConfig: TCacheProtocolConfig);
    function MakeOne(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
  end;

implementation

function DefaultCacheProtocolConfig(AStore: TCacheStore): TCacheProtocolConfig;
var
  MaxValue: PtrUInt;
begin
  Result.Store := AStore;
  { DERIVED FROM THE STORE'S VALUE CAP, both caps. Previously this was
    hard-coded to 1024 + 32 KiB whatever the store allowed, so a SET bigger than
    that was refused as "request too large" BEFORE the store ever saw it - a
    real divergence from decision 6. A 5-argument SET with a max-value payload
    is MaxValueBytes + a small shell, which is what these allow for. }
  if AStore <> nil then
    MaxValue := AStore.MaxValueBytes
  else
    MaxValue := CacheDefaultMaxValueBytes;
  Result.MaxBufferedCommandBytes := MaxValue + CacheCommandOverhead;
  Result.MaxOutputBytes := MaxValue + CacheCommandOverhead;
  Result.RetainBytes := CacheRetainBytes;
end;

constructor TCacheProtocol.Create(AStore: TCacheStore;
  const AConfig: TCacheProtocolConfig; AHost: IProtocolHost; ASlot: Integer);
begin
  inherited Create;
  FStore := AStore;
  FConfig := AConfig;
  FHost := AHost;
  FSlot := ASlot;
  FInput := '';
  FOut := '';
  FOutLen := 0;
  FOutPeak := 0;
  { THE ARENA STARTS AT A FLOOR, NOT AT THE COMMAND CAP. The cap is a 1 MiB
    value, and a per-connection arena of that size for every IDLE connection is
    the cost the SPEC's decision 18 warns about. It is grown by EnsureArenaFor
    when a command actually needs the room - between commands, where a
    relocation cannot dangle anything. }
  FArena.Init(CacheArenaFloorBytes, False);
  { A NEW CONNECTION SPEAKS RESP2: that is what a redis client assumes before
    HELLO. }
  FVersion := rv2;
  FClosed := False;
  FLastFatal := cfNone;
end;

destructor TCacheProtocol.Destroy;
begin
  FArena.Done;
  inherited;
end;

function TCacheProtocol.DecodeLimits: TDecodeLimits;
begin
  Result.MaxDepth := CacheDecodeMaxDepth;
  Result.MaxBytes := FConfig.MaxBufferedCommandBytes;
  Result.MaxItems := RespDefaultMaxItems;
end;

function TCacheProtocol.PendingInputBytes: Integer;
begin
  Result := Length(FInput);
end;

function TCacheProtocol.OutputPeakBytes: Integer;
begin
  Result := FOutPeak;
end;

function TCacheProtocol.ArenaUsed: PtrUInt;
begin
  Result := FArena.Used;
end;

function TCacheProtocol.ArenaCapacity: PtrUInt;
begin
  Result := FArena.Capacity;
end;

procedure TCacheProtocol.EnsureArenaFor(ANeed: PtrUInt);
var
  NewCap: PtrUInt;
begin
  { THE ARENA IS SIZED FOR THE COMMAND IN HAND, not for the value cap. Between
    commands the arena has just been Reset (Used = 0) and nothing points into
    it, so re-Init is safe - which is what makes a 1 MiB value affordable
    without every idle connection holding 1 MiB of arena.

    It doubles from the floor rather than jumping straight to ANeed, and the
    caller SHRINKS it back to the floor once the pending input no longer needs
    it (see the OnData loop) - a connection that sends one 100 KiB value and
    then only small commands must not sit on a grown block forever. Cap at the
    command cap. }
  if ANeed <= FArena.Capacity then
    Exit;
  NewCap := FArena.Capacity;
  while NewCap < ANeed do
    NewCap := NewCap * 2;
  if NewCap > FConfig.MaxBufferedCommandBytes + CacheCommandOverhead then
    NewCap := FConfig.MaxBufferedCommandBytes + CacheCommandOverhead;
  FArena.Done;
  FArena.Init(Int64(NewCap), False);
end;

procedure TCacheProtocol.AppendBytes(const AData: Pointer; ALen: PtrUInt);
var
  Old: Integer;
begin
  if ALen = 0 then
    Exit;
  Old := Length(FInput);
  SetLength(FInput, Old + Integer(ALen));
  Move(AData^, FInput[Old + 1], ALen);
  if Length(FInput) > FInputPeak then
    FInputPeak := Length(FInput);
end;

function TCacheProtocol.ReplySimple(const AMessage: string): TSerializable;
var
  B: AnsiString;
begin
  B := AnsiString(AMessage);
  Result := ValueKindOf(@FArena, vkSimpleString, PByte(@B[1]), PtrUInt(Length(B)));
end;

function TCacheProtocol.ReplyError(const AMessage: string): TSerializable;
var
  B: AnsiString;
begin
  B := AnsiString(AMessage);
  Result := ValueKindOf(@FArena, vkSimpleError, PByte(@B[1]), PtrUInt(Length(B)));
end;

function TCacheProtocol.ReplyInt(AValue: Int64): TSerializable;
begin
  Result := ValueInt64(AValue);
end;

function TCacheProtocol.ReplyNull: TSerializable;
begin
  Result := ValueNull;
end;

function TCacheProtocol.ArgSlice(const AArgv: TSerializable; APos: Integer;
  out ASlice: TSlice): Boolean;
var
  Item: TSerializable;
begin
  Result := ValueAt(AArgv, APos, Item);
  if Result then
  begin
    { The cache accepts vkBytes and vkSimpleString only (the codec's
      ValueIsStringKind also covers verbatim and bignum, which it refuses). }
    if not (Item.Kind in [vkBytes, vkSimpleString]) then
      Exit(False);
    ASlice := SliceOf(Item.Data, Item.DataLen);
  end;
end;

{ Sanitise client-supplied bytes before they go into an error message: truncate
  to 32 bytes and map anything outside $20..$7E to '?'. The codec writes a
  vkSimpleError as '-' + bytes + CRLF, so a verb containing CRLF would otherwise
  inject a second, forged reply into the stream. }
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

{ A strict base-10 Int64 out of an argument slice: an optional '-' then one
  or more digits and nothing else. The cache refuses " 12", "+12" and "012". }
function ParseArgInt64(const S: TSlice; out V: Int64): Boolean;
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

function TCacheProtocol.CmdError(const AMessage: string): TSerializable;
begin
  Result := ReplyError(AMessage);
end;

function TCacheProtocol.ReplyBytes(const AText: AnsiString): TSerializable;
begin
  if Length(AText) = 0 then
    Result := ValueKindOf(@FArena, vkBytes, nil, 0)
  else
    Result := ValueKindOf(@FArena, vkBytes, PByte(@AText[1]),
      PtrUInt(Length(AText)));
end;

function TCacheProtocol.HandleHello: TSerializable;
var
  M: TSerializable;

  function MkStr(const AText: string): TSerializable;
  begin
    Result := ValueString(@FArena, AText);
  end;

begin
  { A map of server/version/proto/id/mode/role/modules. Encoded in the version
    it just selected, which is the encoder's own RESP2 down-conversion. }
  M := ValueAggregate(vkMap);
  ValueAppend(@FArena, M, MkStr('server'));
  ValueAppend(@FArena, M, MkStr('wirthy'));
  ValueAppend(@FArena, M, MkStr('version'));
  ValueAppend(@FArena, M, MkStr(WirthyVersion));
  ValueAppend(@FArena, M, MkStr('proto'));
  if FVersion = rv3 then
    ValueAppend(@FArena, M, ValueInt64(3))
  else
    ValueAppend(@FArena, M, ValueInt64(2));
  ValueAppend(@FArena, M, MkStr('id'));
  ValueAppend(@FArena, M, ValueInt64(FSlot));
  ValueAppend(@FArena, M, MkStr('mode'));
  ValueAppend(@FArena, M, MkStr('standalone'));
  ValueAppend(@FArena, M, MkStr('role'));
  ValueAppend(@FArena, M, MkStr('master'));
  ValueAppend(@FArena, M, MkStr('modules'));
  ValueAppend(@FArena, M, ValueAggregate(vkArray));
  Result := M;
end;

function TCacheProtocol.InfoSection(const ASection: string): AnsiString;
var
  All: Boolean;
  S: AnsiString;

  procedure Add(const AKey, AValue: string);
  begin
    S := S + AnsiString(AKey) + ':' + AnsiString(AValue) + #13#10;
  end;

  function Want(const AName: string): Boolean;
  begin
    Result := All or (LowerCase(ASection) = AName);
  end;

begin
  S := '';
  All := ASection = '';
  if Want('server') then
  begin
    Add('wirthy_version', WirthyVersion);
    if FVersion = rv3 then
      Add('proto', '3')
    else
      Add('proto', '2');
  end;
  if Want('memory') then
  begin
    Add('used_memory_bytes', AnsiString(IntToStr(FStore.BytesUsed)));
    Add('maxmemory_bytes', AnsiString(IntToStr(FStore.MaxBytes)));
  end;
  if Want('stats') then
  begin
    Add('total_commands_processed',
      AnsiString(IntToStr(FStore.Stats.CommandsProcessed)));
    Add('keyspace_hits', AnsiString(IntToStr(FStore.Stats.KeyspaceHits)));
    Add('keyspace_misses', AnsiString(IntToStr(FStore.Stats.KeyspaceMisses)));
    Add('expired_keys', AnsiString(IntToStr(FStore.Stats.ExpiredKeys)));
    Add('evicted_keys', AnsiString(IntToStr(FStore.Stats.EvictedKeys)));
    Add('rejected_writes', AnsiString(IntToStr(FStore.Stats.RejectedWrites)));
  end;
  if Want('keyspace') then
    Add('keys', AnsiString(IntToStr(FStore.Count)));
  { An unknown section yields an EMPTY string, not an error. }
  Result := S;
end;

function TCacheProtocol.HandleCommand(const AArgv: TSerializable): TSerializable;
var
  Verb: TSlice;
  Arg, Val, Opt: TSlice;
  I, Total: Integer;
  N, Deadline: Int64;
  OnlyIfAbsent, OnlyIfPresent, HaveEx, HavePx, Syntax: Boolean;
begin
  if not ArgSlice(AArgv, 0, Verb) then
    Exit(ReplyError('ERR Protocol error: empty command'));
  Total := AArgv.Total;

  { ---- PING / ECHO / QUIT ------------------------------------------------ }
  if SliceEqNoCase(Verb, 'PING') then
  begin
    if Total = 1 then
      Exit(ReplySimple('PONG'));
    if Total = 2 then
    begin
      ArgSlice(AArgv, 1, Arg);
      Exit(ValueBytes(@FArena, Arg.P, Arg.Len));
    end;
    Exit(CmdError('ERR wrong number of arguments for ''ping'' command'));
  end;

  if SliceEqNoCase(Verb, 'ECHO') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''echo'' command'));
    ArgSlice(AArgv, 1, Arg);
    Exit(ValueBytes(@FArena, Arg.P, Arg.Len));
  end;

  if SliceEqNoCase(Verb, 'QUIT') then
  begin
    { +OK, then close: the caller sees FClosed and returns paClose, and the seam
      flushes the reply before closing (prerequisite P1). }
    FClosed := True;
    Exit(ReplySimple('OK'));
  end;

  { ---- GET / SET --------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'GET') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''get'' command'));
    ArgSlice(AArgv, 1, Arg);
    if FStore.Get(Arg, Val) then
      Exit(ValueBytesView(Val.P, Val.Len))
    else
      Exit(ReplyNull);
  end;

  if SliceEqNoCase(Verb, 'SET') then
  begin
    if (Total < 3) or (Total > 7) then
      Exit(CmdError('ERR wrong number of arguments for ''set'' command'));
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    Deadline := 0;
    OnlyIfAbsent := False;
    OnlyIfPresent := False;
    HaveEx := False;
    HavePx := False;
    Syntax := False;
    I := 3;
    while (I < Total) and (not Syntax) do
    begin
      ArgSlice(AArgv, I, Val);
      if SliceEqNoCase(Val, 'NX') then
      begin
        if OnlyIfAbsent or OnlyIfPresent then
          Syntax := True
        else
          OnlyIfAbsent := True;
        Inc(I);
      end
      else if SliceEqNoCase(Val, 'XX') then
      begin
        if OnlyIfAbsent or OnlyIfPresent then
          Syntax := True
        else
          OnlyIfPresent := True;
        Inc(I);
      end
      else if SliceEqNoCase(Val, 'EX') or SliceEqNoCase(Val, 'PX') then
      begin
        Opt := Val;
        if (HaveEx or HavePx) or (I + 1 >= Total) then
          Syntax := True
        else
        begin
          Inc(I);
          ArgSlice(AArgv, I, Val);
          if not ParseArgInt64(Val, N) then
            Exit(CmdError('ERR value is not an integer or out of range'));
          if N <= 0 then
            Exit(CmdError('ERR invalid expire time in ''set'' command'));
          if SliceEqNoCase(Opt, 'EX') then
          begin
            if N > High(Int64) div 1000 then
              Exit(CmdError('ERR invalid expire time in ''set'' command'));
            Deadline := FStore.NowMs() + N * 1000;
            HaveEx := True;
          end
          else
          begin
            if N > High(Int64) - FStore.NowMs() then
              Exit(CmdError('ERR invalid expire time in ''set'' command'));
            Deadline := FStore.NowMs() + N;
            HavePx := True;
          end;
          Inc(I);
        end;
      end
      else
        Syntax := True;
    end;
    if Syntax then
      Exit(CmdError('ERR syntax error'));

    case FStore.SetValue(Arg, Val, Deadline, OnlyIfAbsent, OnlyIfPresent) of
      srOk:            Exit(ReplySimple('OK'));
      srNotSet:        Exit(ReplyNull);
      srOutOfMemory:   Exit(CmdError('OOM command not allowed when used memory > ''maxmemory''.'));
      srValueTooLarge: Exit(CmdError('ERR string exceeds maximum allowed size'));
      srKeyTooLarge:   Exit(CmdError('ERR key exceeds maximum allowed size'));
    end;
  end;

  { ---- DEL / EXISTS / DBSIZE / FLUSHALL ---------------------------------- }
  if SliceEqNoCase(Verb, 'DEL') or SliceEqNoCase(Verb, 'EXISTS') then
  begin
    if Total < 2 then
      Exit(CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command'));
    N := 0;
    for I := 1 to Total - 1 do
    begin
      ArgSlice(AArgv, I, Arg);
      if SliceEqNoCase(Verb, 'DEL') then
      begin
        if FStore.Del(Arg) then
          Inc(N);
      end
      else if FStore.Exists(Arg) then
        Inc(N);
    end;
    Exit(ReplyInt(N));
  end;

  if SliceEqNoCase(Verb, 'DBSIZE') then
  begin
    if Total <> 1 then
      Exit(CmdError('ERR wrong number of arguments for ''dbsize'' command'));
    Exit(ReplyInt(FStore.Count));
  end;

  if SliceEqNoCase(Verb, 'FLUSHALL') then
  begin
    if Total <> 1 then
      Exit(CmdError('ERR wrong number of arguments for ''flushall'' command'));
    FStore.FlushAll;
    Exit(ReplySimple('OK'));
  end;

  { ---- counters ---------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'INCR') or SliceEqNoCase(Verb, 'DECR') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command'));
    ArgSlice(AArgv, 1, Arg);
    if SliceEqNoCase(Verb, 'INCR') then
      N := 1
    else
      N := -1;
    case FStore.IncrBy(Arg, N, Deadline) of
      irOk:          Exit(ReplyInt(Deadline));
      irNotANumber:  Exit(CmdError('ERR value is not an integer or out of range'));
      irOverflow:    Exit(CmdError('ERR increment or decrement would overflow'));
      irOutOfMemory: Exit(CmdError('OOM command not allowed when used memory > ''maxmemory''.'));
      irKeyTooLarge: Exit(CmdError('ERR key exceeds maximum allowed size'));
    end;
  end;

  if SliceEqNoCase(Verb, 'INCRBY') or SliceEqNoCase(Verb, 'DECRBY') then
  begin
    if Total <> 3 then
      Exit(CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command'));
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    if not ParseArgInt64(Val, N) then
      Exit(CmdError('ERR value is not an integer or out of range'));
    if SliceEqNoCase(Verb, 'DECRBY') then
    begin
      if N = Low(Int64) then
        Exit(CmdError('ERR increment or decrement would overflow'));
      N := -N;
    end;
    case FStore.IncrBy(Arg, N, Deadline) of
      irOk:          Exit(ReplyInt(Deadline));
      irNotANumber:  Exit(CmdError('ERR value is not an integer or out of range'));
      irOverflow:    Exit(CmdError('ERR increment or decrement would overflow'));
      irOutOfMemory: Exit(CmdError('OOM command not allowed when used memory > ''maxmemory''.'));
      irKeyTooLarge: Exit(CmdError('ERR key exceeds maximum allowed size'));
    end;
  end;

  { ---- the TTL family ---------------------------------------------------- }
  if SliceEqNoCase(Verb, 'EXPIRE') or SliceEqNoCase(Verb, 'PEXPIRE') then
  begin
    if Total <> 3 then
      Exit(CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command'));
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    if not ParseArgInt64(Val, N) then
      Exit(CmdError('ERR value is not an integer or out of range'));
    if SliceEqNoCase(Verb, 'EXPIRE') then
    begin
      if N > High(Int64) div 1000 then
        N := High(Int64)
      else
        N := N * 1000;
    end;
    if N <= 0 then
      Deadline := FStore.NowMs()
    else if N > High(Int64) - FStore.NowMs() then
      Deadline := High(Int64)
    else
      Deadline := FStore.NowMs() + N;
    if FStore.SetDeadline(Arg, Deadline) then
      Exit(ReplyInt(1))
    else
      Exit(ReplyInt(0));
  end;

  if SliceEqNoCase(Verb, 'TTL') or SliceEqNoCase(Verb, 'PTTL') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command'));
    ArgSlice(AArgv, 1, Arg);
    N := FStore.TtlMs(Arg);
    if N >= 0 then
    begin
      if SliceEqNoCase(Verb, 'TTL') then
        N := (N + 999) div 1000;
    end;
    Exit(ReplyInt(N));
  end;

  if SliceEqNoCase(Verb, 'PERSIST') then
  begin
    if Total <> 2 then
      Exit(CmdError('ERR wrong number of arguments for ''persist'' command'));
    ArgSlice(AArgv, 1, Arg);
    if FStore.Persist(Arg) then
      Exit(ReplyInt(1))
    else
      Exit(ReplyInt(0));
  end;

  { ---- HELLO / INFO ------------------------------------------------------ }
  if SliceEqNoCase(Verb, 'HELLO') then
  begin
    if Total > 2 then
      Exit(CmdError('ERR wrong number of arguments for ''hello'' command'));
    if Total = 2 then
    begin
      ArgSlice(AArgv, 1, Val);
      if not ParseArgInt64(Val, N) then
        Exit(CmdError('ERR NOPROTO unsupported protocol version'));
      if (N <> 2) and (N <> 3) then
        Exit(CmdError('ERR NOPROTO unsupported protocol version'));
      if N = 2 then
        FVersion := rv2
      else
        FVersion := rv3;
    end;
    Exit(HandleHello());
  end;

  if SliceEqNoCase(Verb, 'INFO') then
  begin
    if Total > 2 then
      Exit(CmdError('ERR wrong number of arguments for ''info'' command'));
    if Total = 2 then
    begin
      ArgSlice(AArgv, 1, Val);
      Exit(ReplyBytes(InfoSection(SliceText(Val))));
    end;
    Exit(ReplyBytes(InfoSection('')));
  end;

  Result := ReplyError('ERR unknown command ''' + Sanitise(SliceText(Verb)) + '''');
end;

function TCacheProtocol.Fatal(const AMessage: string;
  AKind: TCacheFatalKind): TProtocolAction;
begin
  { The reply goes out first - it is queued in FOut and the seam's paClose means
    "flush whatever is pending, then close". }
  if not Encode(ReplyError(AMessage)) then
    ;
  FClosed := True;
  FLastFatal := AKind;
  Result := paClose;
end;

function TCacheProtocol.Encode(const AReply: TSerializable): Boolean;
var
  Opts: TEncodeOptions;
  Written: PtrUInt;
  Err: TCodecError;
  Room, Cap: PtrUInt;
  I: Integer;
begin
  Opts := DefaultEncodeOptions;
  Opts.Version := FVersion;

  { GROW TO FIT, DO NOT ALLOCATE THE CAP. This used to SetLength(FOut,
    FOutLen + (MaxOutputBytes - FOutLen)) - the WHOLE remaining output cap, on
    every reply. That was survivable at 256 KiB only because the test that
    noticed was a single connection; once MaxOutputBytes became MaxValueBytes +
    overhead (1 MiB, decision 6) it was a megabyte allocated for a 5-byte
    "+OK", and the cache ran 4x slower under 64 concurrent connections. }
  Room := FConfig.MaxOutputBytes - FOutLen;
  if Room = 0 then
    Exit(False);

  { A TYPICAL REPLY IS A HANDFUL OF BYTES. The cap exists for the largest
    possible GET, not for the common case, so start small and double. }
  Cap := 256;
  if Cap > Room then
    Cap := Room;
  for I := 0 to 24 do
  begin
    SetLength(FOut, Integer(FOutLen + Cap));
    if Integer(FOutLen + Cap) > FOutPeak then
      FOutPeak := Integer(FOutLen + Cap);
    if RespEncode(AReply, Opts, PByte(@FOut[FOutLen + 1]), Cap, Written, Err) then
    begin
      Inc(FOutLen, Written);
      { Keep only what was written SO FAR, so the string's length reflects the
        pending reply bytes. Capacity above that is the retain question, handled
        when the output is taken. }
      SetLength(FOut, Integer(FOutLen));
      Exit(True);
    end;
    { The codec leaves the buffer untouched on failure, so retrying with a
      bigger buffer is safe. }
    if Cap >= Room then
      Break;
    Cap := Cap * 2;
    if Cap > Room then
      Cap := Room;
  end;
  Result := False;
end;

function TCacheProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Consumed: PtrUInt;
  Value: TSerializable;
  Err: TCodecError;
  Res: TDecodeResult;
  Reply: TSerializable;
  Served: Integer;
  Act: TProtocolAction;
begin
  if FClosed then
    Exit(paClose);

  { NOTHING RAISES PAST THE SEAM. The decode, dispatch and encode are wrapped;
    EArenaExhausted is caught FIRST because it is the one expected failure of a
    fixed arena, and everything else is the internal-error last resort. }
  try
    if AIncoming.Len > 0 then
    begin
      AppendBytes(AIncoming.P, AIncoming.Len);
      if PtrUInt(Length(FInput)) > FConfig.MaxBufferedCommandBytes then
        Exit(Fatal('ERR Protocol error: request too large', cfInputTooLarge));
    end;

    Act := paContinue;
    Served := 0;
    while (Served < CacheMaxCommandsPerTurn) and (Length(FInput) > 0) do
    begin
      { ONE REPLY MUST FIT THE OUTPUT CAP. If the pending reply already fills
        it, stop here: the rest of the input stays buffered and drains on the
        next turn (the seam calls OnData again after the write completes). }
      if FOutLen >= FConfig.MaxOutputBytes then
      begin
        Act := paRespond;
        Break;
      end;

      FArena.Reset;
      { SHRINK BACK. EnsureArenaFor only ever GROWS, so a connection that sent
        one big command used to hold the grown arena for the rest of its life -
        ~1 MiB per connection after a single 1 MiB SET, against a 64 MiB
        whole-cache bound and a 10,000-connection table. Once the pending input
        no longer needs more than the floor, re-Init at the floor: safe here
        because Used = 0 after Reset and nothing points into the arena. }
      if (FArena.Capacity > CacheArenaFloorBytes)
        and (PtrUInt(Length(FInput)) <= CacheArenaFloorBytes) then
      begin
        FArena.Done;
        FArena.Init(CacheArenaFloorBytes, False);
      end;
      { SIZE THE ARENA FOR THE BYTES WE ACTUALLY HAVE, not for the cap: the
        decode copies each bulk payload into the arena, so an unbuffered 1 MiB
        SET needs a 1 MiB arena - but a connection whose pending input is 32
        bytes needs only the floor. }
      EnsureArenaFor(PtrUInt(Length(FInput)));
      Res := DecodeResp3(SliceOf(PAnsiChar(FInput), PtrUInt(Length(FInput))),
        @FArena, DecodeLimits, Value, Consumed, Err);
      if Res = drNeedMore then
        Break;
      if Res = drError then
        Exit(Fatal('ERR Protocol error: ' + Sanitise(Err.Detail), cfBadFrame));
      if (Value.Kind <> vkArray) or (Value.Total = 0) then
        Exit(Fatal('ERR Protocol error: empty command', cfEmptyCommand));

      Reply := HandleCommand(Value);
      if not Encode(Reply) then
        Exit(Fatal('ERR Protocol error: command too large', cfArenaExhausted));
      if Consumed > 0 then
        Delete(FInput, 1, Consumed);
      Inc(Served);
      if FClosed then
      begin
        Act := paClose;
        Break;
      end;
      Act := paRespond;
    end;
    { THE INPUT DRAINED EMPTY: release a large buffer rather than hold it. A
      single huge command must not leave the connection holding its bytes.
      Length reflects USED bytes, not capacity, so the peak is tracked. }
    if (Length(FInput) = 0) and (FInputPeak > Integer(FConfig.RetainBytes)) then
    begin
      FInput := '';
      FInputPeak := 0;
    end;
    Result := Act;
  except
    on E: EArenaExhausted do
      Result := Fatal('ERR Protocol error: command too large', cfArenaExhausted);
    on E: Exception do
      Result := Fatal('ERR internal error', cfInternal);
  end;
end;

function TCacheProtocol.TakeOutput: TSlice;
begin
  if FOutLen = 0 then
  begin
    { AN IDLE CONNECTION MUST NOT HOLD THE 64 KiB IT ONCE NEEDED. The output is
      empty, so anything above the retain threshold goes. }
    if Length(FOut) > Integer(FConfig.RetainBytes) then
      FOut := '';
    Exit(SliceEmpty);
  end;
  Result := SliceOf(PAnsiChar(FOut), FOutLen);
  { CLEAR THE LENGTH, KEEP THE CAPACITY: the slice above stays valid until the
    next TakeOutput, which is the seam's rule. }
  FOutLen := 0;
end;

procedure TCacheProtocol.OnClosed;
begin
  FClosed := True;
end;

function TCacheProtocol.TakeUpgrade: IConnectionProtocol;
begin
  Result := nil;
end;

function TCacheProtocol.IsLongLived: Boolean;
begin
  Result := True;
end;

constructor TCacheMaker.Create(AStore: TCacheStore;
  const AConfig: TCacheProtocolConfig);
begin
  inherited Create;
  FStore := AStore;
  FConfig := AConfig;
end;

function TCacheMaker.MakeOne(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
begin
  Result := TCacheProtocol.Create(FStore, FConfig, AHost, ASlot);
end;

end.
