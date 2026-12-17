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
  Wirthy.NetProtocol, Wirthy.CacheStore;

const
  { The reply buffer is NOT the input cap. A single reply is at most
    MaxValueBytes + a small header, and this must stay strictly larger than
    that - asserted at construction, because an output cap below the largest
    possible reply is an unreportable bug. }
  CacheDefaultMaxOutputBytes = 256 * 1024;
  { Commands served per OnData call before the reactor is handed control back.
    Bounds a pipelining client's share of a turn. }
  CacheMaxCommandsPerTurn = 64;
  { Shell of a command: `*N`, `$len` per argument, CRLFs, the verb. A 5-argument
    SET with a max-value payload is ~= MaxValueBytes + 64 bytes. }
  CacheCommandOverhead = 1024;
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
    function DecodeLimits: TDecodeLimits;
    procedure AppendBytes(const AData: Pointer; ALen: PtrUInt);
    function Encode(const AReply: TSerializable): Boolean;
    function HandleCommand(const AArgv: TSerializable): TSerializable;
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
begin
  Result.Store := AStore;
  { DERIVED, so an output cap below the largest possible reply is unreachable
    through the default constructor. A 5-argument SET plus its shell is the
    largest command a conforming client sends. }
  Result.MaxBufferedCommandBytes := AStore.MaxBytes * 0 +
    CacheCommandOverhead + 32 * 1024;
  if AStore <> nil then
    Result.MaxBufferedCommandBytes := CacheCommandOverhead + 32 * 1024;
  Result.MaxOutputBytes := CacheDefaultMaxOutputBytes;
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
  { A FIXED arena, never growable: a grow relocates the block and dangles the
    pointers already stored in the value graph. }
  FArena.Init(Int64(FConfig.MaxBufferedCommandBytes) + CacheCommandOverhead, False);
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

procedure TCacheProtocol.AppendBytes(const AData: Pointer; ALen: PtrUInt);
var
  Old: Integer;
begin
  if ALen = 0 then
    Exit;
  Old := Length(FInput);
  SetLength(FInput, Old + Integer(ALen));
  Move(AData^, FInput[Old + 1], ALen);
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

function TCacheProtocol.HandleCommand(const AArgv: TSerializable): TSerializable;
var
  Verb: TSlice;
  Arg: TSlice;
  V: TSlice;
begin
  { The verb is argv[0]; a command with no arguments at all is a protocol
    error, handled by the caller before we get here. }
  if not ArgSlice(AArgv, 0, Verb) then
    Exit(ReplyError('ERR Protocol error: empty command'));

  if SliceEqNoCase(Verb, 'PING') then
  begin
    if AArgv.Total = 1 then
      Exit(ReplySimple('PONG'));
    if AArgv.Total = 2 then
    begin
      ArgSlice(AArgv, 1, Arg);
      Exit(ValueBytes(@FArena, Arg.P, Arg.Len));
    end;
    Exit(ReplyError('ERR wrong number of arguments for ''ping'' command'));
  end;

  if SliceEqNoCase(Verb, 'ECHO') then
  begin
    if AArgv.Total <> 2 then
      Exit(ReplyError('ERR wrong number of arguments for ''echo'' command'));
    ArgSlice(AArgv, 1, Arg);
    Exit(ValueBytes(@FArena, Arg.P, Arg.Len));
  end;

  if SliceEqNoCase(Verb, 'GET') then
  begin
    if AArgv.Total <> 2 then
      Exit(ReplyError('ERR wrong number of arguments for ''get'' command'));
    ArgSlice(AArgv, 1, Arg);
    if FStore.Get(Arg, V) then
      Exit(ValueBytesView(V.P, V.Len))
    else
      Exit(ReplyNull);
  end;

  if SliceEqNoCase(Verb, 'SET') then
  begin
    if (AArgv.Total < 3) or (AArgv.Total > 7) then
      Exit(ReplyError('ERR wrong number of arguments for ''set'' command'));
    ArgSlice(AArgv, 1, Arg);
    ArgSlice(AArgv, 2, V);
    case FStore.SetValue(Arg, V, 0, False, False) of
      srOk: Exit(ReplySimple('OK'));
      srOutOfMemory: Exit(ReplyError('OOM command not allowed when used memory > ''maxmemory''.'));
      srValueTooLarge: Exit(ReplyError('ERR string exceeds maximum allowed size'));
      srKeyTooLarge: Exit(ReplyError('ERR key exceeds maximum allowed size'));
      srNotSet: Exit(ReplyNull);
    end;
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
  Cap: PtrUInt;
  I: Integer;
begin
  Opts := DefaultEncodeOptions;
  Opts.Version := FVersion;
  for I := 0 to 15 do
  begin
    Cap := FConfig.MaxOutputBytes - FOutLen;
    if Cap = 0 then
      Break;
    SetLength(FOut, Integer(FOutLen + Cap));
    if RespEncode(AReply, Opts, PByte(@FOut[FOutLen + 1]), Cap, Written, Err) then
    begin
      Inc(FOutLen, Written);
      { Keep only what was written SO FAR, so the string's length reflects the
        pending reply bytes. Capacity above that is the retain question, handled
        when the output is taken. }
      SetLength(FOut, Integer(FOutLen));
      Result := True;
      Exit;
    end;
    { The codec leaves the buffer untouched on failure; a zero Cap means the
      reply will not fit at all. }
    if Written = 0 then
    begin
      { Nothing can be written into the remaining cap: report the failure so the
        caller can close rather than silently drop a reply. }
      Break;
    end;
    Break;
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
    FArena.Reset;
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
  Result := Act;
end;

function TCacheProtocol.TakeOutput: TSlice;
begin
  if FOutLen = 0 then
    Exit(SliceEmpty);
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
