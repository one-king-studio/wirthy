unit Wirthy.PgProtocol.Test;
{ The Postgres wire protocol's framing, tested with byte arrays and nothing else.

  No socket, no server, no reactor: every rule here is a pure function of bytes,
  which is what makes the framing - the part a hostile or broken peer controls -
  a unit test rather than an integration test.

  THE TESTS THAT MATTER MOST are the refusals, not the round trips. A parser
  that reads a well-formed message and accepts a declared length of 2 GiB, or
  treats a negative length as "wait for more", fails in the way that parks a
  connection forever. So each rejection is asserted separately and by its own
  outcome. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.PgProtocol;

type
  TPgProtocolTest = class(TTestCase)
  private
    function Parse(const ARaw: AnsiString; out AMsg: TPgMessage;
      out AErr: string): TPgParseOutcome;
  published
    { ---- framing ---- }
    procedure ParsesTypeLengthPayload;
    procedure AnEmptyPayloadMessageParses;
    procedure TwoMessagesBackToBackParseInOrder;
    procedure ThePayloadIsAViewIntoTheCallersBuffer;

    { ---- resumability: need more consumes nothing ---- }
    procedure ATruncatedMessageNeedsMoreAtEveryOffset;
    procedure APartialMessageIsRetainedAndResumedAsBytesArrive;
    procedure AnEmptyBufferNeedsMore;

    { ---- refused claims, never believed ---- }
    procedure ALengthBelowFourIsRefused;
    procedure ANegativeLengthIsRefused;
    procedure AnOversizeLengthIsRefusedBeforeWaitingForIt;

    { ---- encoders, byte for byte ---- }
    procedure MessageEncoderEmitsTypeLengthAndPayload;
    procedure AnEmptyPayloadEncodesToJustTheHeader;
    procedure SslRequestIsTheEightDocumentedBytes;
    procedure StartupMessageEncodesVersionAndPairs;
    procedure StartupMessageWithNoParamsStillTerminatesTheList;

    { ---- a startup parameter that cannot be encoded is refused, not truncated ---- }
    procedure AStartupParameterWithANulIsRefused;
    procedure AnEmptyStartupParameterNameIsRefused;
    procedure AnOddParameterCountIsRefused;

    { ---- fuzz ---- }
    procedure RandomBytesNeverCrash;
  end;

implementation

function TPgProtocolTest.Parse(const ARaw: AnsiString; out AMsg: TPgMessage;
  out AErr: string): TPgParseOutcome;
begin
  Result := PgParseMessage(PByte(PAnsiChar(ARaw)), PtrUInt(Length(ARaw)),
    PgDefaultMaxMessage, AMsg, AErr);
end;

procedure TPgProtocolTest.ParsesTypeLengthPayload;
var
  Msg: TPgMessage;
  Err: string;
  Raw: AnsiString;
begin
  { 'T' RowDescription-shaped: type byte, int32 length INCLUDING itself
    (4 + 4 payload bytes = 8), then the payload. }
  Raw := 'T'#0#0#0#8'abcd';
  AssertEquals('outcome', Ord(pgOk), Ord(Parse(Raw, Msg, Err)));
  AssertEquals('kind', 'T', Msg.Kind);
  AssertEquals('payload length', 4, Int64(Msg.Payload.Len));
  AssertEquals('payload', 'abcd', SliceText(Msg.Payload));
  AssertEquals('bytes consumed', 9, Int64(Msg.TotalLen));
end;

procedure TPgProtocolTest.AnEmptyPayloadMessageParses;
var
  Msg: TPgMessage;
  Err: string;
begin
  { 'S' Sync: length 4, the header alone. }
  AssertEquals('outcome', Ord(pgOk), Ord(Parse('S'#0#0#0#4, Msg, Err)));
  AssertEquals('kind', 'S', Msg.Kind);
  AssertEquals('payload length', 0, Int64(Msg.Payload.Len));
  AssertEquals('bytes consumed', 5, Int64(Msg.TotalLen));
end;

procedure TPgProtocolTest.TwoMessagesBackToBackParseInOrder;
var
  Msg: TPgMessage;
  Err: string;
  Raw: AnsiString;
  Consumed, Second: PtrUInt;
begin
  { A whole backend reply arrives in one read: two messages, parsed in order by
    advancing by TotalLen. }
  Raw := 'C'#0#0#0#10'SELECT' + 'Z'#0#0#0#5'I';
  AssertEquals('first', Ord(pgOk), Ord(Parse(Raw, Msg, Err)));
  AssertEquals('first kind', 'C', Msg.Kind);
  Consumed := Msg.TotalLen;
  AssertEquals('first consumed', 11, Int64(Consumed));

  Second := PtrUInt(Length(Raw)) - Consumed;
  AssertEquals('second', Ord(pgOk),
    Ord(PgParseMessage(PByte(PAnsiChar(Raw)) + Consumed, Second,
      PgDefaultMaxMessage, Msg, Err)));
  AssertEquals('second kind', 'Z', Msg.Kind);
  AssertEquals('second payload', 'I', SliceText(Msg.Payload));
  AssertEquals('second consumed', 6, Int64(Msg.TotalLen));
end;

procedure TPgProtocolTest.ThePayloadIsAViewIntoTheCallersBuffer;
var
  Msg: TPgMessage;
  Err: string;
  Raw: AnsiString;
begin
  { NO COPY. The payload points INTO the buffer the caller owns - which is why
    the parser can be resumable by retry without holding state. The caller
    must keep the bytes alive for as long as the payload is read. }
  Raw := 'C'#0#0#0#10'SELECT';
  AssertEquals('outcome', Ord(pgOk), Ord(Parse(Raw, Msg, Err)));
  AssertTrue('points into the input',
    Msg.Payload.P = PByte(PAnsiChar(Raw)) + 5);
  AssertEquals('view text', 'SELECT', SliceText(Msg.Payload));
end;

procedure TPgProtocolTest.ATruncatedMessageNeedsMoreAtEveryOffset;
var
  Raw: AnsiString;
  Cut: Integer;
  Msg: TPgMessage;
  Err: string;
begin
  Raw := 'D'#0#0#0#8'xyzw';
  for Cut := 0 to Length(Raw) - 1 do
  begin
    AssertEquals('truncated at ' + IntToStr(Cut), Ord(pgNeedMore),
      Ord(Parse(Copy(Raw, 1, Cut), Msg, Err)));
    { Consumes NOTHING: the caller may append and retry from the same offset. }
    AssertEquals('nothing consumed at ' + IntToStr(Cut), 0, Int64(Msg.TotalLen));
    AssertEquals('no payload at ' + IntToStr(Cut), 0, Int64(Msg.Payload.Len));
  end;
  AssertEquals('complete', Ord(pgOk), Ord(Parse(Raw, Msg, Err)));
end;

procedure TPgProtocolTest.APartialMessageIsRetainedAndResumedAsBytesArrive;
var
  Raw, Acc: AnsiString;
  I: Integer;
  Msg: TPgMessage;
  Err: string;
  Outcome: TPgParseOutcome;
begin
  { ONE BYTE AT A TIME, the way a socket actually delivers a message: the
    caller keeps the bytes it has, retries from the same offset, and the
    message completes on the last byte - not before. }
  Raw := 'R'#0#0#0#8'ABCD';
  Acc := '';
  for I := 1 to Length(Raw) do
  begin
    Acc := Acc + Raw[I];
    Outcome := Parse(Acc, Msg, Err);
    if I < Length(Raw) then
      AssertEquals('byte ' + IntToStr(I) + ' needs more', Ord(pgNeedMore),
        Ord(Outcome))
    else
    begin
      AssertEquals('last byte completes it', Ord(pgOk), Ord(Outcome));
      AssertEquals('kind', 'R', Msg.Kind);
      AssertEquals('payload', 'ABCD', SliceText(Msg.Payload));
      AssertEquals('consumed', 9, Int64(Msg.TotalLen));
    end;
  end;
end;

procedure TPgProtocolTest.AnEmptyBufferNeedsMore;
var
  Msg: TPgMessage;
  Err: string;
begin
  { A nil buffer with length 0 must not be dereferenced. }
  AssertEquals('empty', Ord(pgNeedMore),
    Ord(PgParseMessage(nil, 0, PgDefaultMaxMessage, Msg, Err)));
end;

procedure TPgProtocolTest.ALengthBelowFourIsRefused;
var
  Msg: TPgMessage;
  Err: string;
  Bad: AnsiString;
begin
  { The length INCLUDES its own four bytes, so 0..3 is not a short message - it
    is a frame that can never be valid, and waiting for more bytes cannot fix
    it. }
  Bad := 'T'#0#0#0#3'abc';
  AssertEquals('length 3', Ord(pgBadLength), Ord(Parse(Bad, Msg, Err)));
  AssertTrue('says why', Err <> '');
  AssertEquals('length 0', Ord(pgBadLength),
    Ord(Parse('T'#0#0#0#0, Msg, Err)));
end;

procedure TPgProtocolTest.ANegativeLengthIsRefused;
var
  Msg: TPgMessage;
  Err: string;
begin
  { The field is a SIGNED int32 per the protocol. Read as unsigned it would be
    4 GiB and could be misreported as merely "too big", which reads as a peer
    asking for a lot rather than a peer sending nonsense. }
  AssertEquals('negative', Ord(pgBadLength),
    Ord(Parse('T'#$FF#$FF#$FF#$FF, Msg, Err)));
  AssertTrue('says why', Err <> '');
end;

procedure TPgProtocolTest.AnOversizeLengthIsRefusedBeforeWaitingForIt;
var
  Msg: TPgMessage;
  Err: string;
begin
  { THE ONE THAT PARKS A CONNECTION. A peer claims a 2 GiB message; the buffer
    holds five bytes. The honest answer is a refusal - not "need more", which
    would hold the connection open forever accumulating nothing. }
  AssertEquals('huge claim', Ord(pgTooBig),
    Ord(Parse('T'#$7F#$FF#$FF#$FF, Msg, Err)));
  AssertTrue('says why', Err <> '');
end;

procedure TPgProtocolTest.MessageEncoderEmitsTypeLengthAndPayload;
var
  Raw: AnsiString;
begin
  { The length field is 4 + payload - it counts itself and NOT the type byte,
    which is the single easiest thing to get wrong in this protocol. A simple
    Query ('Q') carries the SQL text NUL-terminated, so 9 bytes of payload. }
  Raw := PgMessage('Q', 'SELECT 1'#0);
  AssertEquals('exact bytes', 'Q'#0#0#0#13'SELECT 1'#0, Raw);
end;

procedure TPgProtocolTest.AnEmptyPayloadEncodesToJustTheHeader;
begin
  AssertEquals('sync', 'S'#0#0#0#4, PgMessage('S', ''));
end;

procedure TPgProtocolTest.SslRequestIsTheEightDocumentedBytes;
begin
  { int32 length 8, int32 code 80877103 (0x04D2162F). }
  AssertEquals('ssl request', #0#0#0#8#$04#$D2#$16#$2F, PgSslRequest);
end;

procedure TPgProtocolTest.StartupMessageEncodesVersionAndPairs;
var
  Raw: AnsiString;
begin
  Raw := PgStartupMessage(['user', 'postgres', 'database', 'test']);
  { 4 length + 4 protocol 3.0 (196608 = 0x00030000) + 29 bytes of pairs }
  AssertEquals('exact bytes',
    #0#0#0#37#0#3#0#0 +
    'user'#0'postgres'#0'database'#0'test'#0#0, Raw);
end;

procedure TPgProtocolTest.StartupMessageWithNoParamsStillTerminatesTheList;
var
  Raw: AnsiString;
begin
  Raw := PgStartupMessage([]);
  AssertEquals('exact bytes', #0#0#0#9#0#3#0#0#0, Raw);
end;

procedure TPgProtocolTest.AStartupParameterWithANulIsRefused;
var
  Raised: Boolean;
begin
  { A NUL in a password would silently truncate it and the server would answer
    with an authentication failure naming nothing useful. Refuse where the
    reason is known. }
  Raised := False;
  try
    PgStartupMessage(['user', 'post'#0'gres']);
  except
    on EPgEncodeError do
      Raised := True;
  end;
  AssertTrue('refused', Raised);
end;

procedure TPgProtocolTest.AnEmptyStartupParameterNameIsRefused;
var
  Raised: Boolean;
begin
  { An empty name is the list terminator on the wire: encoding it would end the
    parameter list early and drop every pair after it. }
  Raised := False;
  try
    PgStartupMessage(['', 'postgres']);
  except
    on EPgEncodeError do
      Raised := True;
  end;
  AssertTrue('refused', Raised);
end;

procedure TPgProtocolTest.AnOddParameterCountIsRefused;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    PgStartupMessage(['user', 'postgres', 'database']);
  except
    on EPgEncodeError do
      Raised := True;
  end;
  AssertTrue('refused', Raised);
end;

procedure TPgProtocolTest.RandomBytesNeverCrash;
var
  Buf: array[0..255] of Byte;
  I, J: Integer;
  Len: PtrUInt;
  Msg: TPgMessage;
  Err: string;
  Outcome: TPgParseOutcome;
begin
  RandSeed := 12345;
  for I := 1 to 2000 do
  begin
    Len := PtrUInt(Random(256));
    for J := 0 to Integer(Len) - 1 do
      Buf[J] := Byte(Random(256));
    Outcome := PgParseMessage(@Buf[0], Len, PgDefaultMaxMessage, Msg, Err);
    if Outcome = pgOk then
    begin
      AssertTrue('consumed inside the buffer', Msg.TotalLen <= Len);
      AssertTrue('payload inside the message',
        Msg.Payload.Len + 5 = Msg.TotalLen);
    end;
  end;
end;

initialization
  RegisterTest(TPgProtocolTest);
end.
