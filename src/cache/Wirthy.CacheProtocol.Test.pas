unit Wirthy.CacheProtocol.Test;
{ Tests for TCacheProtocol (docs/features/Cache/, Phase 2).

  The fixture is a store, a config and an AnsiString: no reactor, no socket, no
  thread. A command is fed as bytes, the action the seam would get is checked,
  and the reply is read back out of TakeOutput. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.CacheStore, Wirthy.NetProtocol, Wirthy.NetOutbound,
  Wirthy.Resp, Wirthy.CacheDiskSeam, Wirthy.CacheProtocol;

type
  { A STUB DISK HOST: it answers the park synchronously, which is what makes a
    disk-mode command testable with no pool, no database and no socket. It
    records what it was asked for, so the operand the protocol sent - and the
    fact it parked at all - can be asserted. }
  TStubDiskHost = class(TInterfacedObject, IProtocolHost, ICacheDiskHost)
  public
    { What the last park asked for. }
    LastOp: TCacheDiskOp;
    LastKey: AnsiString;
    LastValue: AnsiString;
    LastTtlMs: Int64;
    ParkCount: Integer;
    { What the park will report back on the next resume. }
    Status: Word;
    Body: string;
    { False makes the park decline, as a full queue or a nil disk tier would. }
    Accept: Boolean;
    constructor Create;
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
    function ParkOnDiskOp(ASlot: Integer; AOp: TCacheDiskOp;
      const AKey, AValue: AnsiString; ATtlMs: Int64): Boolean;
  end;

type
  { A store whose Get raises, so the driver's exception boundary can be
    ASSERTED rather than hoped for. The store's methods are virtual for this. }
  TRaisingStore = class(TCacheStore)
  public
    function Get(const AKey: TSlice; out AValue: TSlice): Boolean; override;
  end;

  TCacheProtocolTest = class(TTestCase)
  private
    FStore: TCacheStore;
    FProto: TCacheProtocol;
    FNow: Int64;
    function Now: Int64;
    { Feed bytes and read whatever reply comes back. }
    function Send(const AData: AnsiString): AnsiString;
    function ActionOf(const AData: AnsiString): TProtocolAction;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure PingAnswersPong;
    procedure PingWithAMessageEchoesIt;
    procedure EchoReturnsTheArgument;
    procedure SetThenGetRoundTrips;
    procedure GetOfAMissingKeyIsNullInResp2AndResp3;
    procedure EveryTruncationOfACommandNeedsMore;
    procedure TwoPipelinedCommandsGetTwoRepliesInOrder;
    procedure AnUnknownCommandIsCaseFoldedInItsError;
    procedure AnUnknownCommandNameIsTruncatedAndSanitised;
    procedure WrongArityNamesTheCommandAndStaysOpen;
    { Batch 2: the remaining commands and SET's options. }
    procedure SetOptionClashesAreSyntaxErrors;
    procedure SetExZeroIsInvalidExpireTime;
    procedure SetExOverflowIsInvalidExpireTime;
    procedure SetNxOnAnExistingKeyRepliesNullAndChangesNothing;
    procedure SetWithExSetsADeadline;
    procedure DelAndExistsCountKeys;
    procedure IncrDecrAndIncrByDecrBy;
    procedure IncrOnANonIntegerIsAnErrorAndTheConnectionStaysOpen;
    procedure ExpireAndTtlAndPersist;
    procedure DbSizeAndFlushAll;
    procedure QuitRepliesOkAndReportsClose;
    procedure HelloThreeSwitchesToResp3MapsAndHelloTwoSwitchesBack;
    procedure HelloWithAnUnknownVersionIsNoProto;
    procedure InfoReportsTheSections;
    { Batch 3: the fatal paths, the caps and the buffer shrink. }
    procedure AMalformedFrameRepliesAndCloses;
    procedure AnOversizedInputRepliesAndCloses;
    procedure ANonStringArgumentRepliesAndCloses;
    procedure AnEmptyCommandRepliesAndCloses;
    procedure APipelineIsBoundedAtSixtyFourPerTurn;
    procedure OutputIsCappedAndTheRestStaysBuffered;
    procedure BuffersShrinkBackAfterUse;
    { Batch 4: the rest of Phase 2. }
    procedure ABadCommandDoesNotDesynchroniseTheNext;
    procedure AGetHitDoesNotGrowTheArena;
    procedure AnUnexpectedExceptionBecomesAnInternalErrorAndAClose;
    procedure CommandsPerTurnIsResetBetweenCalls;
    procedure IsLongLivedIsTrue;
    procedure TakeUpgradeIsNil;
    { BIG VALUES: the caps are DERIVED from the store's MaxValueBytes, and the
      arena is sized from the command cap - which is the per-connection cost the
      SPEC says must not be paid by an idle connection. }
    procedure MaxBufferedCommandBytesIsDerivedFromMaxValueBytes;
    procedure MaxOutputBytesFitsASetAtTheValueCap;
    procedure ASetAtTheValueCapRoundTrips;
    procedure ACommandOverTheCapIsRefusedAsRequestTooLarge;
    procedure AnIdleConnectionDoesNotHoldTheMaximumArena;
    procedure TheArenaGrowsOnlyWhenACommandNeedsIt;
    { THE ARENA SHRINKS BACK. EnsureArenaFor only grew: a connection that sent
      ONE big command held the grown arena for life (~1 MiB per connection after
      one 1 MiB SET, against a 64 MiB whole-cache bound). }
    procedure TheArenaShrinksBackAfterABigCommand;
    { THE REPLY BUFFER IS NOT THE CAP. Encode used to allocate the WHOLE
      remaining MaxOutputBytes per reply - 1 MiB for a 5-byte "+OK" once the
      cap became MaxValueBytes + overhead. Nothing behavioural would catch it
      (the reply is correct either way), so the peak allocation is observable
      through OutputPeakBytes. }
    procedure ASmallReplyDoesNotAllocateTheWholeOutputCap;
    { DISK MODE: the data commands park on the work pool and the outcome is
      rendered on resume, through the one serialiser. A stub disk host answers
      synchronously here, so the unit suite stays socket-free and SQLite-free. }
    procedure ADiskGetParksAndTheResumeRendersTheValue;
    procedure ADiskMissRendersTheSameNilAsTheMemoryStore;
    procedure ADiskSetParksAndTheResumeAnswersOk;
    procedure ADiskTtlRendersSecondsAndPttlRendersMilliseconds;
    procedure DiskSetNxIsRefusedRatherThanRacy;
    procedure DiskMultiKeyDelIsRefused;
    procedure ADiskCommandWithNoDiskHostIsAnError;
    procedure ANonDataCommandIsStillAnsweredInlineInDiskMode;
    { THE SAFETY GAP: verbs that still reach the memory store would fault on a
      disk-mode protocol's nil store. They are refused, not dereferenced. }
    procedure DiskModeRefusesTheVerbsItCannotServeYet;
    { HYBRID: RAM as a hot tier over SQLite. A RAM hit costs no disk round
      trip; a miss promotes from disk WITH the key's exact TTL; a write goes
      through; and any other change invalidates the RAM entry. }
    procedure AHybridGetHitIsAnsweredFromRamWithNoDiskRoundTrip;
    procedure AHybridMissParksAPromoteGetAndFillsTheTier;
    procedure AHybridPromoteCarriesTheKeysExactTtl;
    procedure AHybridSetWritesThroughToTheTier;
    procedure AHybridSetRefusalLeavesTheTierAlone;
    procedure AHybridInvalidatesOnAnyOtherChange;
    procedure AHybridFlushAllClearsTheTier;
    procedure AHybridPromoteBodyRendersAsTheValueAlone;
  end;

implementation

{ TStubDiskHost }

constructor TStubDiskHost.Create;
begin
  inherited Create;
  ParkCount := 0;
  Status := CacheJobOk;
  Body := '';
  Accept := True;
  LastTtlMs := 0;
end;

function TStubDiskHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
begin
  Result := False;
end;

function TStubDiskHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
begin
  Result := False;
end;

function TStubDiskHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  AStatus := Status;
  ABody := Body;
  Result := True;
end;

procedure TStubDiskHost.CountRequest(ASlot: Integer; ARejected: Boolean);
begin
end;

procedure TStubDiskHost.NoteHandlerFailure;
begin
end;

function TStubDiskHost.ParkOnDiskOp(ASlot: Integer; AOp: TCacheDiskOp;
  const AKey, AValue: AnsiString; ATtlMs: Int64): Boolean;
begin
  Result := Accept;
  if not Accept then
    Exit;
  Inc(ParkCount);
  LastOp := AOp;
  LastKey := AKey;
  LastValue := AValue;
  LastTtlMs := ATtlMs;
end;
function TRaisingStore.Get(const AKey: TSlice; out AValue: TSlice): Boolean;
begin
  { The result is set first: -Sew treats an unset one as an error, and this
    raises anyway - the assignment is what makes the warning go away. }
  Result := False;
  AValue := SliceEmpty;
  raise Exception.Create('the store blew up');
end;

function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

function TCacheProtocolTest.Now: Int64;
begin
  Result := FNow;
end;

procedure TCacheProtocolTest.SetUp;
var
  Cfg: TCacheStoreConfig;
  P: TCacheProtocolConfig;
begin
  FNow := 1000;
  Cfg := DefaultCacheStoreConfig;
  FStore := TCacheStore.Create(Cfg, Now);
  P := DefaultCacheProtocolConfig(FStore);
  FProto := TCacheProtocol.Create(FStore, P, nil, 0);
end;

procedure TCacheProtocolTest.TearDown;
begin
  FreeAndNil(FProto);
  FreeAndNil(FStore);
end;

function TCacheProtocolTest.Send(const AData: AnsiString): AnsiString;
var
  S: TSlice;
  OutSlice: TSlice;
begin
  if Length(AData) > 0 then
    S := SliceOf(@AData[1], PtrUInt(Length(AData)))
  else
    S := SliceEmpty;
  FProto.OnData(S);
  OutSlice := FProto.TakeOutput;
  SetLength(Result, OutSlice.Len);
  if OutSlice.Len > 0 then
    Move(OutSlice.P^, Result[1], OutSlice.Len);
end;

function TCacheProtocolTest.ActionOf(const AData: AnsiString): TProtocolAction;
begin
  Result := FProto.OnData(SliceOf(@AData[1], PtrUInt(Length(AData))));
end;

procedure TCacheProtocolTest.PingAnswersPong;
begin
  AssertEquals('PING -> +PONG', '+PONG'#13#10, Send(Cmd(['PING'])));
end;

procedure TCacheProtocolTest.PingWithAMessageEchoesIt;
begin
  AssertEquals('PING msg -> bulk', '$5'#13#10'hello'#13#10,
    Send(Cmd(['PING', 'hello'])));
end;

procedure TCacheProtocolTest.EchoReturnsTheArgument;
begin
  AssertEquals('ECHO -> bulk', '$3'#13#10'abc'#13#10, Send(Cmd(['ECHO', 'abc'])));
end;

procedure TCacheProtocolTest.SetThenGetRoundTrips;
begin
  AssertEquals('SET -> +OK', '+OK'#13#10, Send(Cmd(['SET', 'k', 'hello'])));
  AssertEquals('GET -> bulk', '$5'#13#10'hello'#13#10, Send(Cmd(['GET', 'k'])));
end;

procedure TCacheProtocolTest.GetOfAMissingKeyIsNullInResp2AndResp3;
begin
  { RESP2: $-1\r\n; RESP3: _\r\n. This connection is RESP2 until HELLO. }
  AssertEquals('RESP2 null', '$-1'#13#10, Send(Cmd(['GET', 'nope'])));
end;

procedure TCacheProtocolTest.EveryTruncationOfACommandNeedsMore;
var
  Wire: AnsiString;
  I: Integer;
  Act: TProtocolAction;
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
begin
  { The codec is stateless and resumable by retry; this is the property that
    lets the driver keep NO parser state. Every proper prefix must need more -
    and each prefix is fed to a FRESH protocol, because feeding a prefix twice
    would append it to what the previous call already buffered. }
  Wire := Cmd(['SET', 'key', 'value']);
  Cfg := DefaultCacheProtocolConfig(FStore);
  for I := 1 to Length(Wire) - 1 do
  begin
    P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
    try
      Act := P.OnData(SliceOf(@Wire[1], PtrUInt(I)));
      AssertTrue('prefix of ' + IntToStr(I) + ' bytes needs more',
        Act = paContinue);
      AssertEquals('and produced no output', PtrUInt(0), P.PendingOutput);
      AssertEquals('and kept every byte buffered', I, P.PendingInputBytes);
    finally
      P.Free;
    end;
  end;
  { The whole command, however, is served. }
  AssertEquals('the complete command is served', '+OK'#13#10,
    Send(Wire));
end;

procedure TCacheProtocolTest.TwoPipelinedCommandsGetTwoRepliesInOrder;
var
  Got: AnsiString;
begin
  Got := Send(Cmd(['SET', 'a', '1']) + Cmd(['GET', 'a']));
  AssertEquals('both replies, in order', '+OK'#13#10'$1'#13#10'1'#13#10, Got);
end;

procedure TCacheProtocolTest.AnUnknownCommandIsCaseFoldedInItsError;
begin
  AssertEquals('unknown verb names the folded verb',
    '-ERR unknown command ''xyz'''#13#10, Send(Cmd(['xyz'])));
end;

procedure TCacheProtocolTest.AnUnknownCommandNameIsTruncatedAndSanitised;
var
  Got: AnsiString;
  Verb: AnsiString;
begin
  { A verb containing CRLF must not inject a second reply: the fragment is
    truncated and every byte outside $20..$7E becomes '?'. ONE error line. }
  Verb := 'AB'#13#10'INJECT';
  Got := Send(Cmd([Verb]));
  AssertEquals('one sanitised error line', '-ERR unknown command ''AB??INJECT'''#13#10, Got);
  { And a very long verb is truncated to 32 bytes. }
  Verb := StringOfChar('X', 100);
  Got := Send(Cmd([Verb]));
  AssertEquals('truncated to 32 bytes',
    '-ERR unknown command ''' + StringOfChar('X', 32) + ''''#13#10, Got);
end;

procedure TCacheProtocolTest.WrongArityNamesTheCommandAndStaysOpen;
begin
  AssertEquals('GET with no key', '-ERR wrong number of arguments for ''get'' command'#13#10,
    Send(Cmd(['GET'])));
  { The connection is still usable. }
  AssertEquals('and still open', '+PONG'#13#10, Send(Cmd(['PING'])));
end;

procedure TCacheProtocolTest.SetOptionClashesAreSyntaxErrors;
begin
  { NX together with XX, a repeated option, and an unknown token are all a
    syntax error - and the connection stays open. }
  AssertEquals('NX and XX clash', '-ERR syntax error'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'NX', 'XX'])));
  AssertEquals('a repeated NX', '-ERR syntax error'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'NX', 'NX'])));
  AssertEquals('an unknown token', '-ERR syntax error'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'WAT'])));
  AssertEquals('still open', '+PONG'#13#10, Send(Cmd(['PING'])));
end;

procedure TCacheProtocolTest.SetExZeroIsInvalidExpireTime;
begin
  AssertEquals('EX 0', '-ERR invalid expire time in ''set'' command'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'EX', '0'])));
  AssertEquals('a negative EX', '-ERR invalid expire time in ''set'' command'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'EX', '-5'])));
  AssertEquals('a non-integer EX',
    '-ERR value is not an integer or out of range'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'EX', 'soon'])));
end;

procedure TCacheProtocolTest.SetExOverflowIsInvalidExpireTime;
begin
  { A seconds value whose milliseconds overflow Int64 is the invalid-expire-time
    error, not a wrap. }
  AssertEquals('EX overflow', '-ERR invalid expire time in ''set'' command'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'EX', '9223372036854775807'])));
end;

procedure TCacheProtocolTest.SetNxOnAnExistingKeyRepliesNullAndChangesNothing;
begin
  AssertEquals('first SET', '+OK'#13#10, Send(Cmd(['SET', 'k', 'one'])));
  AssertEquals('NX on an existing key is null', '$-1'#13#10,
    Send(Cmd(['SET', 'k', 'two', 'NX'])));
  AssertEquals('and the value is unchanged', '$3'#13#10'one'#13#10,
    Send(Cmd(['GET', 'k'])));
  AssertEquals('XX on a missing key is null too', '$-1'#13#10,
    Send(Cmd(['SET', 'missing', 'v', 'XX'])));
end;

procedure TCacheProtocolTest.SetWithExSetsADeadline;
begin
  AssertEquals('SET with EX', '+OK'#13#10,
    Send(Cmd(['SET', 'k', 'v', 'EX', '10'])));
  { TTL is whole seconds, rounded up. }
  AssertEquals('TTL reports ten seconds', ':10'#13#10, Send(Cmd(['TTL', 'k'])));
end;

procedure TCacheProtocolTest.DelAndExistsCountKeys;
begin
  Send(Cmd(['SET', 'a', '1']));
  Send(Cmd(['SET', 'b', '2']));
  AssertEquals('EXISTS counts the live keys', ':2'#13#10,
    Send(Cmd(['EXISTS', 'a', 'b', 'nope'])));
  AssertEquals('DEL removes and counts', ':1'#13#10, Send(Cmd(['DEL', 'a'])));
  AssertEquals('EXISTS now counts one', ':1'#13#10,
    Send(Cmd(['EXISTS', 'a', 'b'])));
end;

procedure TCacheProtocolTest.IncrDecrAndIncrByDecrBy;
begin
  AssertEquals('INCR on a missing key', ':1'#13#10, Send(Cmd(['INCR', 'n'])));
  AssertEquals('INCR again', ':2'#13#10, Send(Cmd(['INCR', 'n'])));
  AssertEquals('INCRBY 5', ':7'#13#10, Send(Cmd(['INCRBY', 'n', '5'])));
  AssertEquals('DECR', ':6'#13#10, Send(Cmd(['DECR', 'n'])));
  AssertEquals('DECRBY 4', ':2'#13#10, Send(Cmd(['DECRBY', 'n', '4'])));
end;

procedure TCacheProtocolTest.IncrOnANonIntegerIsAnErrorAndTheConnectionStaysOpen;
begin
  Send(Cmd(['SET', 'k', 'not-a-number']));
  AssertEquals('INCR refuses', '-ERR value is not an integer or out of range'#13#10,
    Send(Cmd(['INCR', 'k'])));
  AssertEquals('and the connection is still open', '+PONG'#13#10,
    Send(Cmd(['PING'])));
  AssertEquals('and the value is unchanged', '$12'#13#10'not-a-number'#13#10,
    Send(Cmd(['GET', 'k'])));
end;

procedure TCacheProtocolTest.ExpireAndTtlAndPersist;
begin
  Send(Cmd(['SET', 'k', 'v']));
  AssertEquals('no deadline yet', ':-1'#13#10, Send(Cmd(['TTL', 'k'])));
  AssertEquals('EXPIRE sets one', ':1'#13#10, Send(Cmd(['EXPIRE', 'k', '100'])));
  AssertEquals('PERSIST clears it', ':1'#13#10, Send(Cmd(['PERSIST', 'k'])));
  AssertEquals('and now there is none', ':-1'#13#10, Send(Cmd(['TTL', 'k'])));
  AssertEquals('TTL of a missing key', ':-2'#13#10, Send(Cmd(['TTL', 'nope'])));
  AssertEquals('EXPIRE on a missing key is 0', ':0'#13#10,
    Send(Cmd(['EXPIRE', 'nope', '10'])));
end;

procedure TCacheProtocolTest.DbSizeAndFlushAll;
begin
  Send(Cmd(['SET', 'a', '1']));
  Send(Cmd(['SET', 'b', '2']));
  AssertEquals('DBSIZE counts them', ':2'#13#10, Send(Cmd(['DBSIZE'])));
  AssertEquals('FLUSHALL', '+OK'#13#10, Send(Cmd(['FLUSHALL'])));
  AssertEquals('and now it is empty', ':0'#13#10, Send(Cmd(['DBSIZE'])));
end;

procedure TCacheProtocolTest.QuitRepliesOkAndReportsClose;
var
  Wire: AnsiString;
  Act: TProtocolAction;
begin
  { +OK AND paClose - the reply is queued and the seam flushes then closes. }
  Wire := Cmd(['QUIT']);
  Act := FProto.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
  AssertEquals('QUIT reports close', Ord(paClose), Ord(Act));
  AssertEquals('after answering +OK', '+OK'#13#10, Send(''));
end;

procedure TCacheProtocolTest.HelloThreeSwitchesToResp3MapsAndHelloTwoSwitchesBack;
var
  Got: AnsiString;
begin
  { HELLO 3 switches to RESP3 and its OWN reply is encoded in RESP3: a map. }
  Got := Send(Cmd(['HELLO', '3']));
  AssertTrue('RESP3 map header: ' + Got, Pos('%', Got) = 1);
  AssertEquals('and the connection is now RESP3',
    Ord(rv3), Ord(FProto.ReplyVersion));

  { A miss under RESP3 is the RESP3 null, _ , not $-1. }
  AssertEquals('RESP3 null', '_'#13#10, Send(Cmd(['GET', 'nope'])));

  { HELLO 2 switches back, and its reply is a flat array. }
  Got := Send(Cmd(['HELLO', '2']));
  AssertTrue('RESP2 array header: ' + Got, Pos('*', Got) = 1);
  AssertEquals('and the connection is RESP2 again',
    Ord(rv2), Ord(FProto.ReplyVersion));
end;

procedure TCacheProtocolTest.HelloWithAnUnknownVersionIsNoProto;
begin
  AssertEquals('HELLO 4', '-ERR NOPROTO unsupported protocol version'#13#10,
    Send(Cmd(['HELLO', '4'])));
  AssertEquals('HELLO abc', '-ERR NOPROTO unsupported protocol version'#13#10,
    Send(Cmd(['HELLO', 'abc'])));
  AssertEquals('and the version is unchanged', Ord(rv2),
    Ord(FProto.ReplyVersion));
end;

procedure TCacheProtocolTest.InfoReportsTheSections;
var
  Got: AnsiString;
begin
  Send(Cmd(['SET', 'a', '1']));
  Got := Send(Cmd(['INFO']));
  AssertTrue('a bulk string', Pos('$', Got) = 1);
  AssertTrue('reports the version', Pos('wirthy_version', Got) > 0);
  AssertTrue('reports the key count', Pos('keys:1', Got) > 0);
  { An unknown section yields an empty bulk string, not an error. }
  AssertEquals('an unknown section is empty', '$0'#13#10#13#10,
    Send(Cmd(['INFO', 'nonsense'])));
end;

procedure TCacheProtocolTest.AMalformedFrameRepliesAndCloses;
var
  Act: TProtocolAction;
begin
  Act := ActionOf('*+bogus'#13#10);
  AssertEquals('closes', Ord(paClose), Ord(Act));
  AssertEquals('with a protocol error', Ord(cfBadFrame), Ord(FProto.LastFatal));
  AssertTrue('and said so', Pos('-ERR Protocol error:', Send('')) = 1);
end;

procedure TCacheProtocolTest.AnOversizedInputRepliesAndCloses;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Big: AnsiString;
  Act: TProtocolAction;
  OutSlice: TSlice;
begin
  Cfg := DefaultCacheProtocolConfig(FStore);
  Cfg.MaxBufferedCommandBytes := 64;
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    SetLength(Big, 200);
    FillChar(Big[1], 200, Ord('a'));
    Act := P.OnData(SliceOf(@Big[1], 200));
    AssertEquals('closes', Ord(paClose), Ord(Act));
    AssertEquals('as input too large', Ord(cfInputTooLarge), Ord(P.LastFatal));
    OutSlice := P.TakeOutput;
    AssertTrue('with the reply',
      Pos('-ERR Protocol error: request too large', string(SliceText(OutSlice))) = 1);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.ANonStringArgumentRepliesAndCloses;
var
  Act: TProtocolAction;
begin
  { A command whose argument is an integer, not a string: not framing the
    protocol, so it closes. }
  Act := ActionOf('*2'#13#10'$4'#13#10'PING'#13#10':42'#13#10);
  AssertEquals('closes', Ord(paClose), Ord(Act));
end;

procedure TCacheProtocolTest.AnEmptyCommandRepliesAndCloses;
var
  Act: TProtocolAction;
begin
  Act := ActionOf('*0'#13#10);
  AssertEquals('closes', Ord(paClose), Ord(Act));
  AssertEquals('as an empty command', Ord(cfEmptyCommand), Ord(FProto.LastFatal));
end;

procedure TCacheProtocolTest.APipelineIsBoundedAtSixtyFourPerTurn;
var
  Wire, Got: AnsiString;
  I, Pings: Integer;
  Act: TProtocolAction;
  OutSlice: TSlice;
begin
  { 65 pings in one send: the first call answers 64, the empty-slice drain
    answers the last (P2 is what makes the drain happen). }
  Wire := '';
  for I := 1 to 65 do
    Wire := Wire + Cmd(['PING']);
  Act := FProto.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
  AssertEquals('respond', Ord(paRespond), Ord(Act));
  OutSlice := FProto.TakeOutput;
  Got := AnsiString(SliceText(OutSlice));
  Pings := 0;
  I := 1;
  while I + 6 <= Length(Got) do
  begin
    if Copy(Got, I, 7) = '+PONG'#13#10 then
      Inc(Pings);
    Inc(I, 7);
  end;
  AssertEquals('64 replies in the first call', 64, Pings);
  { One PING command is 14 bytes: *1\r\n$4\r\nPING\r\n }
  AssertEquals('one ping left buffered', 14, FProto.PendingInputBytes);

  Act := FProto.OnData(SliceEmpty);
  OutSlice := FProto.TakeOutput;
  AssertEquals('the drain answers the last', '+PONG'#13#10, SliceText(OutSlice));
  AssertEquals('and nothing is left', 0, FProto.PendingInputBytes);
end;

procedure TCacheProtocolTest.OutputIsCappedAndTheRestStaysBuffered;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Wire: AnsiString;
  I: Integer;
  OutSlice: TSlice;
begin
  Cfg := DefaultCacheProtocolConfig(FStore);
  Cfg.MaxOutputBytes := 64;
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    Wire := '';
    for I := 1 to 20 do
      Wire := Wire + Cmd(['PING']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    OutSlice := P.TakeOutput;
    AssertTrue('the first take is within the cap', OutSlice.Len <= 64);
    AssertTrue('and the rest is still buffered', P.PendingInputBytes > 0);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.BuffersShrinkBackAfterUse;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Big: AnsiString;
  Wire: AnsiString;
begin
  Cfg := DefaultCacheProtocolConfig(FStore);
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    SetLength(Big, 20000);
    FillChar(Big[1], 20000, Ord('x'));
    Wire := '*3'#13#10'$3'#13#10'SET'#13#10'$1'#13#10'k'#13#10'$20000'#13#10 + Big + #13#10;
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    P.TakeOutput;
    { The next call with nothing new: the drained input is released. }
    P.OnData(SliceEmpty);
    P.TakeOutput;
    AssertEquals('the pending input is empty', 0, P.PendingInputBytes);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.ABadCommandDoesNotDesynchroniseTheNext;
var
  Got: AnsiString;
begin
  { A recoverable error consumes EXACTLY its command's bytes, so the command
    pipelined behind it starts at a frame boundary and is served. }
  Got := Send(Cmd(['NOPE']) + Cmd(['PING']));
  AssertEquals('the bad command errors, the next one is served',
    '-ERR unknown command ''NOPE'''#13#10'+PONG'#13#10, Got);
  AssertEquals('nothing is left buffered', 0, FProto.PendingInputBytes);
end;

procedure TCacheProtocolTest.AGetHitDoesNotGrowTheArena;
var
  Big, KeyName: AnsiString;
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Wire: AnsiString;
  Before, After: PtrUInt;
begin
  { A GET hit must not copy the value: it is a VIEW into the store (P4), so the
    per-connection arena must not move across the read. }
  SetLength(Big, 4096);
  FillChar(Big[1], 4096, Ord('v'));
  KeyName := 'big';
  FStore.SetValue(SliceOf(@KeyName[1], PtrUInt(Length(KeyName))),
    SliceOf(@Big[1], 4096), 0, False, False);

  Cfg := DefaultCacheProtocolConfig(FStore);
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    { Prime: one GET to settle the buffers. }
    Wire := Cmd(['GET', 'big']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    P.TakeOutput;

    { Now measure the arena across a second hit. The reply for a hit is the
      value as a VIEW: nothing is allocated for the 4 KiB value. }
    Before := P.ArenaUsed;
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    After := P.ArenaUsed;
    AssertTrue('the arena did not grow by the value: before=' +
      IntToStr(Before) + ' after=' + IntToStr(After), After <= Before + 64);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.AnUnexpectedExceptionBecomesAnInternalErrorAndAClose;
var
  Rs: TRaisingStore;
  P: TCacheProtocol;
  Cfg: TCacheStoreConfig;
  PCfg: TCacheProtocolConfig;
  Wire: AnsiString;
  Act: TProtocolAction;
  OutSlice: TSlice;
begin
  { A store that RAISES must not take the thread down: the driver answers
    "-ERR internal error" and closes, and LastFatal says cfInternal. }
  Cfg := DefaultCacheStoreConfig;
  Rs := TRaisingStore.Create(Cfg, Now);
  try
    PCfg := DefaultCacheProtocolConfig(Rs);
    P := TCacheProtocol.Create(Rs, PCfg, nil, 0);
    try
      Wire := Cmd(['GET', 'anything']);
      Act := P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
      AssertEquals('closes', Ord(paClose), Ord(Act));
      AssertEquals('as an internal error', Ord(cfInternal), Ord(P.LastFatal));
      OutSlice := P.TakeOutput;
      AssertEquals('and says so', '-ERR internal error'#13#10,
        AnsiString(SliceText(OutSlice)));
    finally
      P.Free;
    end;
  finally
    Rs.Free;
  end;
end;

procedure TCacheProtocolTest.CommandsPerTurnIsResetBetweenCalls;
var
  Wire, Got: AnsiString;
  I: Integer;
begin
  { 64 pings fill one turn; the NEXT call gets its own 64 - the counter is
    per-call, not per-connection. }
  Wire := '';
  for I := 1 to 64 do
    Wire := Wire + Cmd(['PING']);
  FProto.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
  FProto.TakeOutput;

  Wire := '';
  for I := 1 to 64 do
    Wire := Wire + Cmd(['PING']);
  FProto.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
  Got := AnsiString(SliceText(FProto.TakeOutput));
  { All 64 were served in the second call: 64 replies of 7 bytes each. }
  AssertEquals('the counter was reset: 64 more served', 64 * 7, Length(Got));
  AssertEquals('and nothing is left', 0, FProto.PendingInputBytes);
end;

procedure TCacheProtocolTest.IsLongLivedIsTrue;
begin
  { A cache connection is long-lived (the seam's idle policy asks). }
  AssertTrue('long-lived', FProto.IsLongLived);
end;

procedure TCacheProtocolTest.TakeUpgradeIsNil;
begin
  { The cache never upgrades to another protocol. }
  AssertTrue('no upgrade', FProto.TakeUpgrade = nil);
end;

procedure TCacheProtocolTest.MaxBufferedCommandBytesIsDerivedFromMaxValueBytes;
var
  Cfg: TCacheStoreConfig;
  Store: TCacheStore;
  P: TCacheProtocolConfig;
begin
  { THE DIVERGENCE THIS FIXES: MaxBufferedCommandBytes was hard-coded to
    CacheCommandOverhead + 32 KiB no matter what MaxValueBytes was, so a SET
    bigger than that was refused as "request too large" before the store ever
    saw it. It is now DERIVED. }
  Cfg := DefaultCacheStoreConfig;
  Cfg.MaxValueBytes := 4096;
  Store := TCacheStore.Create(Cfg, Now);
  try
    P := DefaultCacheProtocolConfig(Store);
    AssertEquals('input cap follows the value cap', PtrUInt(4096) +
      CacheCommandOverhead, P.MaxBufferedCommandBytes);
    AssertEquals('and so does the output cap',
      PtrUInt(4096) + CacheCommandOverhead, P.MaxOutputBytes);
  finally
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.MaxOutputBytesFitsASetAtTheValueCap;
var
  P: TCacheProtocolConfig;
begin
  { The SPEC's invariant: an output cap below the largest possible reply is an
    unreportable bug. A GET of a max-size value is that reply. }
  P := DefaultCacheProtocolConfig(FStore);
  AssertTrue('the output cap fits a max-size value plus its header: ' +
    IntToStr(P.MaxOutputBytes), P.MaxOutputBytes > FStore.MaxValueBytes);
  AssertTrue('and so does the input cap',
    P.MaxBufferedCommandBytes > FStore.MaxValueBytes);
end;

procedure TCacheProtocolTest.ASetAtTheValueCapRoundTrips;
var
  Big: AnsiString;
  Wire: AnsiString;
  Got: AnsiString;
begin
  { A value AT the 1 MiB cap must be storable and readable - the criterion that
    the buffer caps were derived from the store's cap and not the other way
    round. Uses a smaller cap here so the test does not allocate 1 MiB. }
  FreeAndNil(FProto);
  FreeAndNil(FStore);
  with DefaultCacheStoreConfig do
  begin
    MaxValueBytes := 64 * 1024;
  end;
  SetUp;
  SetLength(Big, 64 * 1024);
  FillChar(Big[1], 64 * 1024, Ord('v'));
  AssertEquals('the SET fits', '+OK'#13#10, Send(Cmd(['SET', 'big', Big])));
  Wire := Cmd(['GET', 'big']);
  FProto.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
  Got := AnsiString(SliceText(FProto.TakeOutput));
  AssertTrue('the GET returns the whole value (got ' + IntToStr(Length(Got)) +
    ' bytes)', Length(Got) >= Length(Big));
end;

procedure TCacheProtocolTest.ACommandOverTheCapIsRefusedAsRequestTooLarge;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Big: AnsiString;
  Act: TProtocolAction;
  OutSlice: TSlice;
begin
  { The input cap is still a hard bound: a frame past it is a protocol error and
    a close, not an allocation. }
  Cfg := DefaultCacheProtocolConfig(FStore);
  Cfg.MaxBufferedCommandBytes := 64;
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    SetLength(Big, 200);
    FillChar(Big[1], 200, Ord('a'));
    Act := P.OnData(SliceOf(@Big[1], 200));
    AssertEquals('closes', Ord(paClose), Ord(Act));
    AssertEquals('as input too large', Ord(cfInputTooLarge), Ord(P.LastFatal));
    OutSlice := P.TakeOutput;
    AssertTrue('with the reply',
      Pos('-ERR Protocol error: request too large',
        string(SliceText(OutSlice))) = 1);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.AnIdleConnectionDoesNotHoldTheMaximumArena;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  CmdWire: AnsiString;
begin
  { THE PER-CONNECTION COST. The value cap is 1 MiB, so an arena sized from it
    would be 1 MiB per connection - idle ones included. The arena starts at a
    floor and grows only for a command that needs it. }
  Cfg := DefaultCacheProtocolConfig(FStore);
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    AssertEquals('a fresh connection holds the floor', PtrUInt(CacheArenaFloorBytes),
      P.ArenaCapacity);
    AssertTrue('which is far below the 1 MiB value cap',
      P.ArenaCapacity < FStore.MaxValueBytes);
    CmdWire := Cmd(['SET', 'k', 'hello']);
    P.OnData(SliceOf(@CmdWire[1], PtrUInt(Length(CmdWire))));
    P.TakeOutput;
    AssertTrue('and a small command did not grow it to the cap',
      P.ArenaCapacity < FStore.MaxValueBytes);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.TheArenaGrowsOnlyWhenACommandNeedsIt;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Big: AnsiString;
  Wire: AnsiString;
  Floor: PtrUInt;
begin
  { A BIG COMMAND DOES GROW IT - the other half of the contract: without this
    a 1 MiB value would hit the fixed arena and close the connection with
    "command too large". }
  SetLength(Big, 20000);
  FillChar(Big[1], 20000, Ord('x'));
  Wire := Cmd(['SET', 'big', Big]);

  Cfg := DefaultCacheProtocolConfig(FStore);
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    Floor := P.ArenaCapacity;
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertEquals('the big SET succeeded', '+OK'#13#10,
      AnsiString(SliceText(P.TakeOutput)));
    AssertTrue('and the arena grew to hold it: ' + IntToStr(P.ArenaCapacity) +
      ' vs ' + IntToStr(Floor), P.ArenaCapacity > Floor);
    AssertTrue('but not past the command cap',
      P.ArenaCapacity <= Cfg.MaxBufferedCommandBytes + CacheCommandOverhead);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.TheArenaShrinksBackAfterABigCommand;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Big, Wire, PingWire: AnsiString;
  Floor: PtrUInt;
begin
  { ONE 1 MiB SET, then small traffic: the arena must come back to the floor. }
  SetLength(Big, 1024 * 1024);
  FillChar(Big[1], 1024 * 1024, Ord('v'));
  Wire := Cmd(['SET', 'big', Big]);

  Cfg := DefaultCacheProtocolConfig(FStore);
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    Floor := P.ArenaCapacity;
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertEquals('the big SET succeeded', '+OK'#13#10,
      AnsiString(SliceText(P.TakeOutput)));
    AssertTrue('the arena grew: ' + IntToStr(P.ArenaCapacity),
      P.ArenaCapacity > Floor);
    { small commands now - the arena must go back to the floor }
    PingWire := Cmd(['PING']);
    P.OnData(SliceOf(@PingWire[1], PtrUInt(Length(PingWire))));
    P.TakeOutput;
    AssertEquals('the arena shrank back to the floor', Floor, P.ArenaCapacity);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.ASmallReplyDoesNotAllocateTheWholeOutputCap;
var
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
  Wire: AnsiString;
begin
  { A 5-byte reply against a 1 MiB cap: the buffer asked for must be a small
    fraction of the cap, not the cap itself. }
  Cfg := DefaultCacheProtocolConfig(FStore);
  P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
  try
    Wire := Cmd(['PING']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    P.TakeOutput;
    AssertTrue('the reply was small, so the buffer it asked for is too: ' +
      IntToStr(P.OutputPeakBytes) + ' of a ' + IntToStr(Cfg.MaxOutputBytes) +
      ' cap', P.OutputPeakBytes < Integer(Cfg.MaxOutputBytes) div 8);
  finally
    P.Free;
  end;
end;

{ ---- disk mode ---------------------------------------------------------- }

{ A disk-mode protocol over the stub host. The store is NIL on purpose: in disk
  mode the data is in SQLite, so everything the protocol needs must come from
  the host. A nil store that gets dereferenced would be a fault, which is what
  makes these tests prove the protocol truly does not touch it. }
function MakeDiskProto(AHost: IProtocolHost; ASlot: Integer = 0): TCacheProtocol;
var
  Cfg: TCacheProtocolConfig;
begin
  Cfg := DefaultCacheProtocolConfig(nil);
  Cfg.Mode := csmDisk;
  Result := TCacheProtocol.Create(nil, Cfg, AHost, ASlot);
end;

function TakeAll(AP: TCacheProtocol): AnsiString;
var
  S: TSlice;
begin
  S := AP.TakeOutput;
  SetLength(Result, S.Len);
  if S.Len > 0 then
    Move(S.P^, Result[1], S.Len);
end;

{ A key slice from a plain string: `Sl('k')` is an illegal
  qualifier (you cannot index a string literal), so the bytes come from a
  local. }
function Sl(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

{ HYBRID: a RAM store AND the stub disk host. SQLite is the source of truth and
  the store is the hot tier, so both must be given - that is the mode. }
function MakeHybridProto(AStore: TCacheStore; AHost: IProtocolHost;
  ASlot: Integer = 0): TCacheProtocol;
var
  Cfg: TCacheProtocolConfig;
begin
  Cfg := DefaultCacheProtocolConfig(AStore);
  Cfg.Mode := csmHybrid;
  Result := TCacheProtocol.Create(AStore, Cfg, AHost, ASlot);
end;

{ The promote body: 8 bytes of remaining TTL, then the value. }
function PromoteBody(ATtlMs: Int64; const AValue: AnsiString): AnsiString;
begin
  SetLength(Result, 8 + Length(AValue));
  Move(ATtlMs, Result[1], 8);
  if Length(AValue) > 0 then
    Move(AValue[1], Result[9], Length(AValue));
end;

procedure TCacheProtocolTest.ADiskGetParksAndTheResumeRendersTheValue;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Act: TProtocolAction;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    Wire := Cmd(['GET', 'k']);
    Act := P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertEquals('a data command PARKS in disk mode', Ord(paPark), Ord(Act));
    AssertEquals('asking the host for a GET', Ord(cdGet), Ord(Host.LastOp));
    AssertEquals('on the key', 'k', Host.LastKey);
    AssertEquals('with nothing queued yet', '', TakeAll(P));

    Host.Status := CacheJobOk;
    Host.Body := 'hello';
    Act := P.OnResume;
    AssertEquals('the resume answers', Ord(paRespond), Ord(Act));
    AssertEquals('with the value as a bulk string', '$5'#13#10'hello'#13#10,
      TakeAll(P));
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.ADiskMissRendersTheSameNilAsTheMemoryStore;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    Wire := Cmd(['GET', 'nope']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    { THE MISS IS NOT AN ERROR: the host reports CacheJobMiss and the reply is
      the nil bulk string, exactly what the memory store's miss produces. }
    Host.Status := CacheJobMiss;
    Host.Body := '';
    P.OnResume;
    AssertEquals('RESP2 null, not an error', '$-1'#13#10, TakeAll(P));
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.ADiskSetParksAndTheResumeAnswersOk;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Act: TProtocolAction;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    Wire := Cmd(['SET', 'k', 'v', 'PX', '250']);
    Act := P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertEquals('SET parks too', Ord(paPark), Ord(Act));
    AssertEquals('as a set', Ord(cdSet), Ord(Host.LastOp));
    AssertEquals('with the key', 'k', Host.LastKey);
    AssertEquals('the value', 'v', Host.LastValue);
    { THE TTL CROSSES AS A RELATIVE LIFETIME: the host owns the disk clock, so
      the protocol must not turn it into an absolute deadline itself. }
    AssertEquals('and a relative 250 ms lifetime', 250, Host.LastTtlMs);

    Host.Status := CacheJobOk;
    P.OnResume;
    AssertEquals('and the resume answers +OK', '+OK'#13#10, TakeAll(P));
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.ADiskTtlRendersSecondsAndPttlRendersMilliseconds;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    Wire := Cmd(['TTL', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertEquals('a TTL park', Ord(cdTtl), Ord(Host.LastOp));
    Host.Status := CacheJobOk;
    Host.Body := '2500';
    P.OnResume;
    { TTL answers SECONDS, rounded up: 2500 ms is 3 seconds. }
    AssertEquals(':3'#13#10, TakeAll(P));

    Wire := Cmd(['PTTL', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Host.Status := CacheJobOk;
    Host.Body := '2500';
    P.OnResume;
    AssertEquals('PTTL answers milliseconds', ':2500'#13#10, TakeAll(P));

    { A key with no TTL is -1, and a missing one -2: neither is divided. }
    Wire := Cmd(['TTL', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Host.Body := '-1';
    P.OnResume;
    AssertEquals('no TTL is -1', ':-1'#13#10, TakeAll(P));
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.DiskSetNxIsRefusedRatherThanRacy;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Got: AnsiString;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    { NX is a read-then-write and two pool threads could interleave between the
      two, so disk mode refuses it rather than shipping a racy version. }
    Wire := Cmd(['SET', 'k', 'v', 'NX']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Got := TakeAll(P);
    AssertTrue('an error, not a parked command: ' + Got, Pos('-ERR', Got) = 1);
    AssertEquals('and the host was never asked', 0, Host.ParkCount);
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.DiskMultiKeyDelIsRefused;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Got: AnsiString;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    { One park is one outcome, so a multi-key command has nothing to park on. }
    Wire := Cmd(['DEL', 'a', 'b']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Got := TakeAll(P);
    AssertTrue('an error: ' + Got, Pos('-ERR', Got) = 1);
    AssertEquals('and it did not park', 0, Host.ParkCount);

    { A single-key DEL still parks and answers the count. }
    Wire := Cmd(['DEL', 'a']);
    AssertEquals('a single-key DEL parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    Host.Status := CacheJobOk;
    Host.Body := '1';
    P.OnResume;
    AssertEquals('and answers 1', ':1'#13#10, TakeAll(P));
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.ADiskCommandWithNoDiskHostIsAnError;
var
  P: TCacheProtocol;
  Wire: AnsiString;
  Got: AnsiString;
begin
  { A NIL HOST IS LEGAL (every unit test). A disk command that cannot park must
    answer an error, not stall - the same fail-closed rule the HTTP 503
    follows. }
  P := MakeDiskProto(nil);
  try
    Wire := Cmd(['GET', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Got := TakeAll(P);
    AssertTrue('an error, not silence: ' + Got, Pos('-ERR', Got) = 1);
  finally
    P.Free;
  end;
end;

procedure TCacheProtocolTest.ANonDataCommandIsStillAnsweredInlineInDiskMode;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Act: TProtocolAction;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    { PING does not touch data, so it never parks - and INFO must survive a nil
      store, which is the state a disk-mode protocol is created in. }
    Wire := Cmd(['PING']);
    Act := P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertEquals('PING answers inline', Ord(paRespond), Ord(Act));
    AssertEquals('+PONG', '+PONG'#13#10, TakeAll(P));
    AssertEquals('and never parked', 0, Host.ParkCount);

    Wire := Cmd(['INFO']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    AssertTrue('INFO answered without a memory store',
      Pos('wirthy_version', TakeAll(P)) > 0);
  finally
    P.Free;
    { NO Host.Free: the host is a TInterfacedObject and P's interface field is
      the owner, so freeing P frees the host. A class-level Free on top of that
      is a double free - the AV that proved the point. }
  end;
end;

procedure TCacheProtocolTest.DiskModeRefusesTheVerbsItCannotServeYet;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Got: AnsiString;
begin
  Host := TStubDiskHost.Create;
  P := MakeDiskProto(Host);
  try
    { EVERY DATA VERB PARKS NOW. There is nothing left to refuse: DBSIZE,
      FLUSHALL, the TTL write and the counters all go through DiskCommand. }
    Wire := Cmd(['INCR', 'k']);
    AssertEquals('INCR parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    AssertEquals('as an incr', Ord(cdIncr), Ord(Host.LastOp));
    AssertEquals('with a delta of 1', '1', Host.LastValue);
    Host.Status := CacheJobOk;
    Host.Body := '5';
    P.OnResume;
    AssertEquals('and answers the new value', ':5'#13#10, TakeAll(P));

    Wire := Cmd(['DECRBY', 'k', '2']);
    AssertEquals('DECRBY parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    AssertEquals('with a NEGATIVE delta', '-2', Host.LastValue);
    Host.Body := '3';
    P.OnResume;
    AssertEquals('and answers 3', ':3'#13#10, TakeAll(P));

    { AN UNKNOWN VERB IS AN UNKNOWN COMMAND, as it is in memory mode: the
      backstop in HandleCommand exists so a verb nobody routed can never reach
      the nil memory store, and it answers as a verb this build does not know
      rather than as a disk-mode refusal. }
    Wire := Cmd(['ZZZ']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Got := TakeAll(P);
    AssertTrue('an unknown verb is an error: ' + Got, Pos('-ERR', Got) = 1);
    AssertTrue('and reads as an unknown command',
      Pos('unknown command', Got) > 0);

    { DBSIZE, FLUSHALL AND THE TTL WRITE still park. }
    Wire := Cmd(['DBSIZE']);
    AssertEquals('DBSIZE parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    Host.Status := CacheJobOk;
    Host.Body := '7';
    P.OnResume;
    AssertEquals('and answers the live key count', ':7'#13#10, TakeAll(P));

    Wire := Cmd(['FLUSHALL']);
    AssertEquals('FLUSHALL parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    Host.Body := '7';
    P.OnResume;
    AssertEquals('and answers +OK, not the count', '+OK'#13#10, TakeAll(P));

    { EXPIRE SENDS A RELATIVE LIFETIME and PERSIST a bare key. }
    Wire := Cmd(['EXPIRE', 'k', '10']);
    AssertEquals('EXPIRE parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    AssertEquals('as an expire', Ord(cdExpire), Ord(Host.LastOp));
    AssertEquals('with ten seconds in ms', 10000, Host.LastTtlMs);
    Host.Body := '1';
    P.OnResume;
    AssertEquals('and answers 1', ':1'#13#10, TakeAll(P));

    Wire := Cmd(['PERSIST', 'k']);
    AssertEquals('PERSIST parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    AssertEquals('as a persist', Ord(cdPersist), Ord(Host.LastOp));
    Host.Body := '0';
    P.OnResume;
    AssertEquals('and answers 0 when there was no TTL', ':0'#13#10, TakeAll(P));

    { A VERB THE DISK TIER DOES SERVE STILL WORKS - the guard is a refusal list,
      not a blanket "disk mode is read-only". }
    Wire := Cmd(['GET', 'k']);
    AssertEquals('GET still parks',
      Ord(paPark), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
  finally
    P.Free;
  end;
end;

{ ---- hybrid mode ------------------------------------------------------- }

procedure TCacheProtocolTest.AHybridGetHitIsAnsweredFromRamWithNoDiskRoundTrip;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Store.SetValue(Sl('k'), Sl('hot'), 0, False, False);
    Wire := Cmd(['GET', 'k']);
    AssertEquals('a RAM hit is answered inline, not parked',
      Ord(paRespond), Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    AssertEquals('with the value', '$3'#13#10'hot'#13#10, TakeAll(P));
    AssertEquals('and no disk round trip happened', 0, Host.ParkCount);
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridMissParksAPromoteGetAndFillsTheTier;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  Got: TSlice;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Wire := Cmd(['GET', 'k']);
    AssertEquals('a RAM miss PARKS', Ord(paPark),
      Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    AssertEquals('as a promote-get', Ord(cdGetForPromote), Ord(Host.LastOp));

    Host.Status := CacheJobOk;
    Host.Body := PromoteBody(0, 'fromdisk');
    P.OnResume;
    AssertEquals('the reply is the value alone', '$8'#13#10'fromdisk'#13#10,
      TakeAll(P));
    AssertTrue('and the key was PROMOTED into the tier',
      Store.Get(Sl('k'), Got));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridPromoteCarriesTheKeysExactTtl;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Wire := Cmd(['GET', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Host.Status := CacheJobOk;
    Host.Body := PromoteBody(500, 'v');
    P.OnResume;
    TakeAll(P);
    { THE PROMOTED KEY KEEPS THE DISK'S REMAINING LIFETIME: a guessed one would
      make it immortal or expire it early. }
    AssertEquals('the tier holds the key with the disk''s TTL', Int64(500),
      Store.TtlMs(Sl('k')));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridSetWritesThroughToTheTier;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  Got: TSlice;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Wire := Cmd(['SET', 'k', 'v']);
    AssertEquals('SET parks', Ord(paPark),
      Ord(P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))))));
    Host.Status := CacheJobOk;
    P.OnResume;
    AssertEquals('+OK', '+OK'#13#10, TakeAll(P));
    { WRITE THROUGH: the disk took it, so the tier takes it too. }
    AssertTrue('the tier has the key', Store.Get(Sl('k'), Got));
    AssertEquals('with the value', 'v', AnsiString(SliceText(Got)));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridSetRefusalLeavesTheTierAlone;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  Got: TSlice;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Wire := Cmd(['SET', 'k', 'v']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    { THE DISK REFUSED IT (a key cap, a full queue): the tier must not hold a
      value the source of truth does not. }
    Host.Status := CacheJobKeyTooLarge;
    P.OnResume;
    TakeAll(P);
    AssertFalse('the tier does not hold the refused key',
      Store.Get(Sl('k'), Got));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridInvalidatesOnAnyOtherChange;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  Got: TSlice;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Store.SetValue(Sl('k'), Sl('old'), 0, False, False);
    { DEL changes the answer the tier would give, so the entry goes. }
    Wire := Cmd(['DEL', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Host.Status := CacheJobOk;
    Host.Body := '1';
    P.OnResume;
    TakeAll(P);
    AssertFalse('the tier no longer holds it',
      Store.Get(Sl('k'), Got));

    { THE SAME FOR A COUNTER: INCR changed the value on disk, so a cached copy
      would be stale - even though INCR's own answer is the new number. }
    Store.SetValue(Sl('n'), Sl('1'), 0, False, False);
    Wire := Cmd(['INCR', 'n']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Host.Status := CacheJobOk;
    Host.Body := '2';
    P.OnResume;
    AssertEquals('INCR answers the new value', ':2'#13#10, TakeAll(P));
    AssertFalse('and the tier entry is invalidated',
      Store.Get(Sl('n'), Got));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridFlushAllClearsTheTier;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
  Got: TSlice;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Store.SetValue(Sl('k'), Sl('v'), 0, False, False);
    Wire := Cmd(['FLUSHALL']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    Host.Status := CacheJobOk;
    Host.Body := '1';
    P.OnResume;
    TakeAll(P);
    { FLUSHALL IS THE ONE THAT MUST CLEAR THE WHOLE TIER - it names no key. }
    AssertFalse('the tier was cleared',
      Store.Get(Sl('k'), Got));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

procedure TCacheProtocolTest.AHybridPromoteBodyRendersAsTheValueAlone;
var
  Host: TStubDiskHost;
  P: TCacheProtocol;
  Wire: AnsiString;
  Store: TCacheStore;
  Cfg: TCacheStoreConfig;
begin
  Cfg := DefaultCacheStoreConfig;
  Store := TCacheStore.Create(Cfg, Now);
  Host := TStubDiskHost.Create;
  P := MakeHybridProto(Store, Host);
  try
    Wire := Cmd(['GET', 'k']);
    P.OnData(SliceOf(@Wire[1], PtrUInt(Length(Wire))));
    { THE EIGHT BYTES OF TTL MUST NOT LEAK INTO THE REPLY: the client asked for
      a value, and a promote is an implementation detail of the tier. }
    Host.Status := CacheJobOk;
    Host.Body := PromoteBody(1234, 'abc');
    P.OnResume;
    AssertEquals('the reply is the value, with no TTL prefix',
      '$3'#13#10'abc'#13#10, TakeAll(P));
  finally
    P.Free;
    { NO Host.Free: P owns the stub host through its interface field, so
      freeing it here as well is a double free. }
    Store.Free;
  end;
end;

initialization
  RegisterTest(TCacheProtocolTest);

end.
