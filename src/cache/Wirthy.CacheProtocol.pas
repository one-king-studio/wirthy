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
  Wirthy.NetProtocol, Wirthy.CacheStore, Wirthy.CacheDiskSeam, Wirthy.Version;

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
      store, and the store outlives every protocol. NIL IN DISK MODE: the data
      is in SQLite, so there is no memory store to point at - and INFO must
      therefore not dereference it (see InfoSection). }
    Store: TCacheStore;
    { DERIVED from the store's MaxValueBytes by DefaultCacheProtocolConfig, so
      it cannot be configured too small. A field only so a test can shrink it. }
    MaxBufferedCommandBytes: PtrUInt;
    MaxOutputBytes: PtrUInt;
    RetainBytes: PtrUInt;
    { WHICH TIER THE DATA COMMANDS GO TO. Memory is the default. In disk mode
      each data command PARKS on the work pool through ICacheDiskHost - the
      reactor never calls SQLite. A disk-mode protocol with no disk host (or a
      nil Store) answers its own error rather than parking on nothing. }
    Mode: TCacheStorageMode;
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
  TCacheProtocol = class(TInterfacedObject, IConnectionProtocol,
    IResumableProtocol)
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
    { THE PARKED DISK COMMAND. FParked is True between returning paPark and
      OnResume rendering the outcome; FParkedOp is what the protocol must turn
      the outcome INTO and FParkedTtlOp is whether the operator asked for TTL
      (seconds) rather than PTTL (ms) - the one rendering difference between
      two verbs that park the same operation. }
    FParkedOp: TCacheDiskOp;
    FParked: Boolean;
    FParkedTtlSeconds: Boolean;
    { HYBRID MODE IS A RAM HOT TIER OVER SQLITE: the disk is the source of
      truth and FStore is the cache. On resume the tier has to be brought in
      line with what the disk just did - a promoted GET goes IN with its TTL, a
      SET writes through, and a counter or a TTL change INVALIDATES because the
      RAM entry would otherwise answer with a value the disk no longer holds.
      These two fields carry what the invalidation/promotion needs: the key, and
      the relative lifetime the SET asked for. }
    FParkedKey: AnsiString;
    FParkedValue: AnsiString;
    FParkedSetTtlMs: Int64;
    { The lifetime a promoted key brings back from the disk (0 = none), carried
      from the decoded promote body into MaintainRam. }
    FPromoteTtlMs: Int64;
    { THE PEAK OUTPUT BUFFER SIZE ASKED FOR, for a test surface. Encode sets
      SetLength(FOut, FOutLen+Cap) then trims to the written length, so after a
      reply the capacity is unobservable - and the regression this exists to
      catch (allocate the WHOLE remaining cap per reply) is a capacity bug that
      no behavioural test would see. }
    FOutPeak: Integer;
    { Bring the RAM tier in line with a completed disk operation. No-op in
      memory and disk modes. }
    procedure MaintainRam(AStatus: Word; const ABody: string);
    { RUN ONE DATA COMMAND AGAINST THE DISK TIER, or report that the verb is
      not a disk-routed one. True means the command was CONSUMED - the action
      is then paPark (waiting for the outcome), or paRespond when the protocol
      answered for itself (a refusal it can decide without the database, or a
      syntax error). }
    function DiskCommand(const AArgv: TSerializable; out AAct: TProtocolAction;
      out AReply: TSerializable): Boolean;
    { Park one operation. False when there is no disk host to park on - the
      caller then answers its own error rather than a stall. }
    function ParkDisk(AOp: TCacheDiskOp; const AKey, AValue: AnsiString;
      ATtlMs: Int64): Boolean;
    { Render the stowed outcome as the reply this op owes, through the ONE
      serialiser. }
    function RenderDiskOutcome(AStatus: Word; const ABody: string): TSerializable;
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

    { IResumableProtocol: a parked disk command's outcome is rendered here, so
      the reply is framed by the ONE serialiser and by nothing else. }
    function OnResume: TProtocolAction;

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
  { MEMORY IS THE DEFAULT. A disk deployment sets it explicitly: a mode that
    defaulted to disk would put every existing test and the isolation gate on a
    database they never asked for. }
  Result.Mode := csmMemory;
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
  FParked := False;
  FParkedOp := cdGet;
  FParkedTtlSeconds := False;
  FParkedKey := '';
  FParkedValue := '';
  FParkedSetTtlMs := 0;
  FPromoteTtlMs := 0;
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
  { NIL IN DISK MODE: there is no memory store, so the memory and stats sections
    have nothing to report. Reporting zeros would be a lie an operator reads as
    "an empty but working cache"; the honest answer is the sections that exist. }
  if FStore <> nil then
  begin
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
  end;
  { An unknown section yields an EMPTY string, not an error. }
  Result := S;
end;

{ A BYTE COPY of a slice, for crossing into a work job: the job must not hold a
  pointer into this connection's arena, which dies at the next command. }
function SliceBytesOf(const S: TSlice): AnsiString;
begin
  SetLength(Result, S.Len);
  if S.Len > 0 then
    Move(S.P^, Result[1], S.Len);
end;

function TCacheProtocol.ParkDisk(AOp: TCacheDiskOp; const AKey, AValue: AnsiString;
  ATtlMs: Int64): Boolean;
var
  DiskHost: ICacheDiskHost;
begin
  { THE HOST IS ASKED FOR THE DISK INTERFACE, not assumed to have it: a
    memory-only host (a test stub, the HTTP reactor) does not. }
  Result := False;
  if FHost = nil then
    Exit;
  if not Supports(FHost, ICacheDiskHost, DiskHost) then
    Exit;
  Result := DiskHost.ParkOnDiskOp(FSlot, AOp, AKey, AValue, ATtlMs);
  if Result then
  begin
    { WHAT THE RAM TIER WILL NEED WHEN THE OUTCOME COMES BACK. Recorded at park
      time because OnResume has only the status and body - not the key the
      command named, and not the lifetime the SET asked for. }
    FParkedKey := AKey;
    FParkedValue := AValue;
    FParkedSetTtlMs := ATtlMs;
  end;
end;

{ ---- the disk-routed commands -------------------------------------------

  The disk tier answers FIVE verbs today: GET, SET, DEL, EXISTS, TTL/PTTL.
  Everything else either does not touch data (PING, ECHO, QUIT, HELLO, INFO) or
  is not implemented for the disk yet (HandleCommand refuses it in disk mode).

  EVERY DISK-REROUTED COMMAND PARKS THE CONNECTION. That is the shape the SPEC
  fixes: a sqlite call is synchronous wherever it runs, so it must run on a
  pool thread and the connection must wait for the outcome - the reactor never
  calls SQLite. The action is paPark, and OnResume renders the reply. }

function TCacheProtocol.DiskCommand(const AArgv: TSerializable;
  out AAct: TProtocolAction; out AReply: TSerializable): Boolean;
var
  Verb, Arg, Val, Opt: TSlice;
  Total, I: Integer;
  N, TtlMs: Int64;
  HaveEx, HavePx, Syntax, NxXx: Boolean;
  AOp: TCacheDiskOp;
begin
  { NOT A DISK-REROUTED VERB: say so and let the caller use the normal path. }
  Result := False;
  AAct := paContinue;
  AReply := ValueNull;

  if not ArgSlice(AArgv, 0, Verb) then
  begin
    AReply := ReplyError('ERR Protocol error: empty command');
    AAct := paRespond;
    Result := True;
    Exit;
  end;
  Total := AArgv.Total;

  { ---- GET ---------------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'GET') then
  begin
    Result := True;
    if Total <> 2 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''get'' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    { HYBRID: RAM FIRST. A hit is answered inline with no disk round trip at
      all, which is the whole point of the hot tier. Only a miss parks. }
    if (FConfig.Mode = csmHybrid) and (FStore <> nil) then
      if FStore.Get(Arg, Val) then
      begin
        AReply := ValueBytesView(Val.P, Val.Len);
        AAct := paRespond;
        Exit;
      end;
    { HYBRID PARKS A PROMOTE-GET, which reports the deadline too so the tier can
      be given the key's exact TTL; plain disk mode parks the ordinary GET. }
    if FConfig.Mode = csmHybrid then
      AOp := cdGetForPromote
    else
      AOp := cdGet;
    if ParkDisk(AOp, SliceBytesOf(Arg), '', 0) then
    begin
      FParkedOp := AOp;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  { ---- SET ---------------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'SET') then
  begin
    Result := True;
    if (Total < 3) or (Total > 7) then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''set'' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    TtlMs := 0;
    HaveEx := False;
    HavePx := False;
    Syntax := False;
    NxXx := False;
    I := 3;
    while (I < Total) and (not Syntax) do
    begin
      ArgSlice(AArgv, I, Opt);
      if SliceEqNoCase(Opt, 'NX') or SliceEqNoCase(Opt, 'XX') then
      begin
        { REFUSED, NOT IGNORED. NX/XX is a read-then-write, and two pool
          threads could interleave between the two - the memory store is
          single-threaded and gets it for free, the disk tier does not. An
          honest error beats a racy version of the same command. }
        NxXx := True;
        Inc(I);
      end
      else if SliceEqNoCase(Opt, 'EX') or SliceEqNoCase(Opt, 'PX') then
      begin
        if (HaveEx or HavePx) or (I + 1 >= Total) then
          Syntax := True
        else
        begin
          Inc(I);
          ArgSlice(AArgv, I, Val);
          if not ParseArgInt64(Val, N) then
          begin
            AReply := CmdError('ERR value is not an integer or out of range');
            AAct := paRespond;
            Exit;
          end;
          if N <= 0 then
          begin
            AReply := CmdError('ERR invalid expire time in ''set'' command');
            AAct := paRespond;
            Exit;
          end;
          if SliceEqNoCase(Opt, 'EX') then
          begin
            if N > High(Int64) div 1000 then
            begin
              AReply := CmdError('ERR invalid expire time in ''set'' command');
              AAct := paRespond;
              Exit;
            end;
            TtlMs := N * 1000;
            HaveEx := True;
          end
          else
          begin
            TtlMs := N;
            HavePx := True;
          end;
          Inc(I);
        end;
      end
      else
        Syntax := True;
    end;
    if NxXx then
    begin
      AReply := CmdError(
        'ERR NX and XX are not supported in disk mode');
      AAct := paRespond;
      Exit;
    end;
    if Syntax then
    begin
      AReply := CmdError('ERR syntax error');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    if ParkDisk(cdSet, SliceBytesOf(Arg), SliceBytesOf(Val), TtlMs) then
    begin
      FParkedOp := cdSet;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  { ---- DEL / EXISTS ------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'DEL') or SliceEqNoCase(Verb, 'EXISTS') then
  begin
    Result := True;
    if Total < 2 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command');
      AAct := paRespond;
      Exit;
    end;
    if Total > 2 then
    begin
      { ponytail: ONE KEY PER PARK. A multi-key DEL would need several
        operations on one connection, and a park is one outcome. Upgrade path:
        a job that takes an array of keys and returns a count. }
      AReply := CmdError('ERR multiple keys are not supported in disk mode');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    if SliceEqNoCase(Verb, 'DEL') then
    begin
      if ParkDisk(cdDel, SliceBytesOf(Arg), '', 0) then
      begin
        FParkedOp := cdDel;
        FParkedTtlSeconds := False;
        FParked := True;
        AAct := paPark;
        Exit;
      end;
    end
    else
    begin
      if ParkDisk(cdExists, SliceBytesOf(Arg), '', 0) then
      begin
        FParkedOp := cdExists;
        FParkedTtlSeconds := False;
        FParked := True;
        AAct := paPark;
        Exit;
      end;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  { ---- TTL / PTTL --------------------------------------------------------- }
  if SliceEqNoCase(Verb, 'TTL') or SliceEqNoCase(Verb, 'PTTL') then
  begin
    Result := True;
    if Total <> 2 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    if ParkDisk(cdTtl, SliceBytesOf(Arg), '', 0) then
    begin
      FParkedOp := cdTtl;
      FParkedTtlSeconds := SliceEqNoCase(Verb, 'TTL');
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  { ---- DBSIZE / FLUSHALL -------------------------------------------------- }
  if SliceEqNoCase(Verb, 'DBSIZE') then
  begin
    Result := True;
    if Total <> 1 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''dbsize'' command');
      AAct := paRespond;
      Exit;
    end;
    if ParkDisk(cdCount, '', '', 0) then
    begin
      FParkedOp := cdCount;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  if SliceEqNoCase(Verb, 'FLUSHALL') then
  begin
    Result := True;
    if Total <> 1 then
    begin
      AReply := CmdError(
        'ERR wrong number of arguments for ''flushall'' command');
      AAct := paRespond;
      Exit;
    end;
    if ParkDisk(cdFlush, '', '', 0) then
    begin
      FParkedOp := cdFlush;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  { ---- EXPIRE / PEXPIRE / PERSIST ---------------------------------------- }
  if SliceEqNoCase(Verb, 'EXPIRE') or SliceEqNoCase(Verb, 'PEXPIRE') then
  begin
    Result := True;
    if Total <> 3 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    if not ParseArgInt64(Val, N) then
    begin
      AReply := CmdError('ERR value is not an integer or out of range');
      AAct := paRespond;
      Exit;
    end;
    TtlMs := N;
    if SliceEqNoCase(Verb, 'EXPIRE') then
    begin
      if N > High(Int64) div 1000 then
        TtlMs := High(Int64)
      else
        TtlMs := N * 1000;
    end;
    { A LIFETIME OF ZERO OR LESS MEANS "DELETE NOW". The seam's TtlMs of 0 is
      "no deadline", so the two must not be confused - the host turns a
      negative lifetime into a deadline of 0 against the clock, which the disk
      store's ExpireBlob deletes on. Passing 0 would have meant PERSIST. }
    if TtlMs <= 0 then
      TtlMs := -1;
    if ParkDisk(cdExpire, SliceBytesOf(Arg), '', TtlMs) then
    begin
      FParkedOp := cdExpire;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  if SliceEqNoCase(Verb, 'PERSIST') then
  begin
    Result := True;
    if Total <> 2 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''persist'' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    if ParkDisk(cdPersist, SliceBytesOf(Arg), '', 0) then
    begin
      FParkedOp := cdPersist;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  { ---- INCR / DECR / INCRBY / DECRBY -------------------------------------- }
  if SliceEqNoCase(Verb, 'INCR') or SliceEqNoCase(Verb, 'DECR') then
  begin
    Result := True;
    if Total <> 2 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    if SliceEqNoCase(Verb, 'INCR') then
      N := 1
    else
      N := -1;
    if ParkDisk(cdIncr, SliceBytesOf(Arg), AnsiString(IntToStr(N)), 0) then
    begin
      FParkedOp := cdIncr;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;

  if SliceEqNoCase(Verb, 'INCRBY') or SliceEqNoCase(Verb, 'DECRBY') then
  begin
    Result := True;
    if Total <> 3 then
    begin
      AReply := CmdError('ERR wrong number of arguments for ''' +
        LowerCase(SliceText(Verb)) + ''' command');
      AAct := paRespond;
      Exit;
    end;
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, Val);
    if not ParseArgInt64(Val, N) then
    begin
      AReply := CmdError('ERR value is not an integer or out of range');
      AAct := paRespond;
      Exit;
    end;
    if SliceEqNoCase(Verb, 'DECRBY') then
    begin
      if N = Low(Int64) then
      begin
        AReply := CmdError('ERR increment or decrement would overflow');
        AAct := paRespond;
        Exit;
      end;
      N := -N;
    end;
    if ParkDisk(cdIncr, SliceBytesOf(Arg), AnsiString(IntToStr(N)), 0) then
    begin
      FParkedOp := cdIncr;
      FParkedTtlSeconds := False;
      FParked := True;
      AAct := paPark;
      Exit;
    end;
    AReply := CmdError('ERR disk tier unavailable');
    AAct := paRespond;
    Exit;
  end;
end;

function TCacheProtocol.RenderDiskOutcome(AStatus: Word;
  const ABody: string): TSerializable;
var
  Ttl: Int64;
begin
  { THE STATUS CARRIES THE ANSWER (see the CacheJob* codes): a miss is not an
    error, and must render as the same nil bulk string the memory store gives. }
  case AStatus of
    CacheJobMiss:
      Exit(ReplyNull);
    CacheJobKeyTooLarge:
      Exit(CmdError('ERR key exceeds maximum allowed size'));
    CacheJobNotANumber:
      Exit(CmdError('ERR value is not an integer or out of range'));
    CacheJobOverflow:
      Exit(CmdError('ERR increment or decrement would overflow'));
    CacheJobError:
      Exit(CmdError('ERR ' + Sanitise(ABody)));
  end;
  { CacheJobOk and anything else: the operation completed. }
  case FParkedOp of
    cdGet:
      { A VIEW, NOT A COPY: the body is this call's own string, and the caller
        encodes it inside the same OnResume - the same lifetime rule the memory
        store's GET relies on, and the reason a 1 MiB value does not grow the
        arena. }
      if Length(ABody) = 0 then
        Result := ValueBytesView(nil, 0)
      else
        Result := ValueBytesView(PByte(@ABody[1]), PtrUInt(Length(ABody)));
    cdGetForPromote:
      { THE FIRST 8 BYTES ARE THE REMAINING LIFETIME, not part of the value:
        the reply is the value alone, exactly as a GET must be. }
      if Length(ABody) <= 8 then
        Result := ValueBytesView(nil, 0)
      else
        Result := ValueBytesView(PByte(@ABody[9]), PtrUInt(Length(ABody) - 8));
    cdSet:
      Result := ReplySimple('OK');
    cdDel, cdExists, cdCount, cdExpire, cdPersist:
      if FParkedOp = cdCount then
        Result := ReplyInt(StrToInt64Def(ABody, 0))
      else if ABody = '1' then
        Result := ReplyInt(1)
      else
        Result := ReplyInt(0);
    cdFlush:
      { FLUSHALL ANSWERS +OK, not a count: that is the wire contract, and the
        count the disk store returns is kept for logging, not for the client. }
      Result := ReplySimple('OK');
    cdTtl:
      begin
        Ttl := StrToInt64Def(ABody, -2);
        if FParkedTtlSeconds and (Ttl >= 0) then
          Ttl := (Ttl + 999) div 1000;
        Result := ReplyInt(Ttl);
      end;
    cdIncr:
      { THE NEW VALUE, as an integer. The refused cases never reach here: they
        came back as CacheJobNotANumber / CacheJobOverflow and the status case
        above answered them. }
      Result := ReplyInt(StrToInt64Def(ABody, 0));
  end;
end;

function TCacheProtocol.OnResume: TProtocolAction;
var
  Status: Word;
  Body: string;
  Reply: TSerializable;
begin
  { THE PARKED DISK COMMAND HAS AN OUTCOME. Render it through the ONE
    serialiser, so a resumed reply is framed exactly as an inline one would
    have been - the reactor never builds a reply itself. }
  Result := paContinue;
  if not FParked then
    Exit(paContinue);
  FParked := False;
  Status := 0;
  Body := '';
  if (FHost = nil) or (not FHost.TakeParked(FSlot, Status, Body)) then
  begin
    { Nothing to take: an outcome that was lost, or a stub host. Answer an
      error rather than a silent stall. }
    if not Encode(CmdError('ERR disk operation lost')) then
      Exit(Fatal('ERR internal error', cfInternal));
    Exit(paRespond);
  end;
  Reply := RenderDiskOutcome(Status, Body);
  { BRING THE RAM TIER IN LINE before the reply goes out, so a client that
    reads back what it just wrote cannot see the stale tier. }
  MaintainRam(Status, Body);
  if not Encode(Reply) then
    Exit(Fatal('ERR Protocol error: command too large', cfArenaExhausted));
  Result := paRespond;
end;

procedure TCacheProtocol.MaintainRam(AStatus: Word; const ABody: string);
var
  Key: TSlice;
  Deadline: Int64;
begin
  { HYBRID ONLY. SQLite is the source of truth, FStore is the hot tier, and
    every completed disk operation tells it what to do next:

      GET hit   -> PROMOTE: put the key in RAM with the lifetime the disk
                   reported, so the next read misses nowhere.
      SET       -> WRITE THROUGH: the disk took it, so the tier takes it too.
      DEL       -> DROP it.
      FLUSHALL  -> drop everything.
      everything else (EXISTS, TTL, EXPIRE, PERSIST, INCR, DBSIZE) ->
                   INVALIDATE the key, because the RAM entry would otherwise
                   answer with a value or a TTL the disk no longer holds.

    INVALIDATE IS ALWAYS SAFE AND NEVER WRONG: a dropped RAM entry costs one
    disk round trip on the next read, where a stale one costs a wrong answer. }
  if FConfig.Mode <> csmHybrid then
    Exit;
  if FStore = nil then
    Exit;
  if Length(FParkedKey) = 0 then
  begin
    { FLUSHALL has no key - and it is the one that has to clear the whole
      tier. DBSIZE carries no key either, and changes nothing. }
    if (FParkedOp = cdFlush) and (AStatus = CacheJobOk) then
      FStore.FlushAll;
    Exit;
  end;
  Key := SliceOf(PAnsiChar(FParkedKey), PtrUInt(Length(FParkedKey)));
  case FParkedOp of
    cdGetForPromote:
      if AStatus = CacheJobOk then
      begin
        { PROMOTE. The value and its lifetime both come back from the disk: 8
          bytes of remaining ms, then the value bytes. The REMAINDER, not an
          absolute tick - the RAM tier has its own clock, and an absolute
          deadline from the disk store's would be a different epoch. }
        if Length(ABody) >= 8 then
        begin
          Move(ABody[1], FPromoteTtlMs, 8);
          FParkedValue := Copy(ABody, 9, Length(ABody));
          if FPromoteTtlMs > 0 then
            Deadline := FStore.NowMs() + FPromoteTtlMs
          else
            Deadline := 0;
          FStore.SetValue(Key, SliceOf(PAnsiChar(FParkedValue),
            PtrUInt(Length(FParkedValue))), Deadline, False, False);
        end;
      end;
    cdSet:
      { WRITE THROUGH. The disk took it, so the tier takes it too - with the
        lifetime the command asked for. A refusal is no change on either side. }
      if AStatus = CacheJobOk then
      begin
        if FParkedSetTtlMs > 0 then
          Deadline := FStore.NowMs() + FParkedSetTtlMs
        else
          Deadline := 0;
        FStore.SetValue(Key, SliceOf(PAnsiChar(FParkedValue),
          PtrUInt(Length(FParkedValue))), Deadline, False, False);
      end;
  else
    { INVALIDATE EVERYTHING ELSE. DEL really deleted it; EXISTS, TTL, EXPIRE,
      PERSIST, INCR and any refusal changed the disk's answer in ways this tier
      would otherwise contradict. A dropped entry costs one disk round trip on
      the next read; a stale one costs a wrong answer. }
    FStore.Del(Key);
  end;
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

  { THE DISK-MODE BACKSTOP. Everything below this point touches the MEMORY
    store, which a disk-mode protocol is created with as NIL - dereferencing it
    would fault the connection and take the process with it.

    Every data verb (GET, SET, DEL, EXISTS, TTL/PTTL, DBSIZE, FLUSHALL,
    EXPIRE/PEXPIRE, PERSIST, INCR/DECR/INCRBY/DECRBY) is routed to the disk tier
    by DiskCommand BEFORE this function is reached, so the only verbs that may
    arrive here are the inline-safe ones - PING, ECHO, QUIT, HELLO, INFO - which
    touch no store at all. Anything else is a verb this build does not know, so
    it answers as one: the same 'unknown command' the memory path gives. That
    is also the backstop for the next command somebody adds and forgets to
    route. }
  if FConfig.Mode <> csmMemory then
  begin
    if not (SliceEqNoCase(Verb, 'PING') or SliceEqNoCase(Verb, 'ECHO') or
            SliceEqNoCase(Verb, 'QUIT') or SliceEqNoCase(Verb, 'HELLO') or
            SliceEqNoCase(Verb, 'INFO')) then
      Exit(ReplyError('ERR unknown command ''' +
        Sanitise(SliceText(Verb)) + ''''));
  end;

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
  DiskAct: TProtocolAction;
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

      { IN DISK MODE THE DATA COMMANDS PARK. The protocol asks the disk host to
        run the operation on a pool thread and returns paPark - the reactor
        unwatches the socket until the outcome arrives and OnResume renders it.
        A command the disk tier does not route (PING, INFO, HELLO...) falls
        through to HandleCommand and answers inline as it always did. }
      if FConfig.Mode <> csmMemory then
      begin
        if DiskCommand(Value, DiskAct, Reply) then
        begin
          if Consumed > 0 then
            Delete(FInput, 1, Consumed);
          if DiskAct = paPark then
          begin
            { THE COMMAND IS CONSUMED AND THE CONNECTION PARKS. Any bytes still
              buffered in FInput stay there: the core unwatches the socket
              until the outcome arrives, and after the resumed reply flushes
              the drain loop calls OnData(SliceEmpty), which re-enters here and
              serves the rest - in order, with no re-dispatch of this one. }
            Result := paPark;
            Exit;
          end;
          if not Encode(Reply) then
            Exit(Fatal('ERR Protocol error: command too large', cfArenaExhausted));
          Inc(Served);
          if FClosed then
          begin
            Act := paClose;
            Break;
          end;
          Act := paRespond;
          Continue;
        end;
      end;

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
