unit Wirthy.PgProtocol;
{ The Postgres wire protocol framing: bytes in, bytes out. No socket, no reactor,
  no connection state (docs/features/Database_Wire_Protocols/).

  WHY THIS IS SEPARATE FROM THE CONNECTION. Every rule that a peer controls -
  the length field, the message type, the startup parameter list - is a pure
  function of bytes, so it belongs in a unit that can be tested with a byte
  array. A parser that needs a socket to test gets tested far less; the same
  argument that made HttpParser, WsDecodeHeader and the RESP codec standalone.

  THE FRAMING. Postgres messages have ONE shape:

      type byte (1) | length int32 (4, big-endian) | payload (length - 4)

  The length COUNTS ITSELF and does NOT count the type byte. That is the single
  easiest thing to get wrong here, so it is stated once and asserted byte-for-
  byte in the tests.

  THE STARTUP PHASE IS DIFFERENT, and deliberately kept apart: `SSLRequest` and
  `StartupMessage` have NO type byte - they are the very first bytes a client
  sends, before the server has anything to answer with a type. They are encoded
  here by `PgSslRequest` and `PgStartupMessage` and parsed nowhere: a client only
  sends them.

  STATELESS AND RESUMABLE BY RETRY. A truncated message returns pgNeedMore and
  consumes NOTHING (TotalLen = 0), so a caller that keeps the bytes it has can
  append and retry from the same offset. The payload is a VIEW into the caller's
  buffer, never a copy - which is what lets the parser stay stateless, at the
  cost that the caller must keep the bytes alive as long as it reads the payload.

  IT REFUSES, IT DOES NOT WAIT. A length below 4 or a negative length is a frame
  that can never become valid - waiting for more bytes would park the connection
  forever. A length above the ceiling is refused BEFORE the bytes arrive, on the
  peer's own claim, exactly as the WebSocket framer refuses an oversize claim.
  The three outcomes are distinct because a caller reacts to them differently:
  read more, fail the connection, or fail it saying "too big". }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice;

const
  { The ceiling on one message, in the length field's own units (so the whole
    body: the 4 length bytes plus the payload). Postgres itself caps a message
    at 1 GiB; this is far below that on purpose - a database reply that needs
    more than 64 MiB in one message is not something this client is built to
    buffer. Refused on the claim, never accumulated. }
  PgDefaultMaxMessage = 64 * 1024 * 1024;

  { The protocol version this client speaks: 3.0, as the two-byte major/minor
    pair the startup message carries. }
  PgProtocolVersion = 196608; { 3 shl 16 }

type
  TPgParseOutcome = (
    { A whole message was read. AMsg describes it. }
    pgOk,
    { Not enough bytes yet. Nothing consumed; append and retry. }
    pgNeedMore,
    { The length field is below 4 or negative: a frame that can never be valid. }
    pgBadLength,
    { The length field claims more than the caller's ceiling. }
    pgTooBig);

  { One framed message. The payload is a VIEW into the buffer handed to
    PgParseMessage - it is not owned and must not outlive those bytes. }
  TPgMessage = record
    Kind: AnsiChar;
    Payload: TSlice;
    { The bytes the whole message occupied (5 + Payload.Len). A caller advances
      its read offset by this. ZERO on pgNeedMore, which is the resumability
      contract in one field. }
    TotalLen: PtrUInt;
  end;

  { Raised by the encoders when what they were given cannot be put on the wire
    faithfully - a NUL inside a startup parameter, an odd pair count. The
    alternative is to encode something the server reads differently and answers
    with an error that names nothing useful. }
  EPgEncodeError = class(Exception);

{ Read ONE message from the front of AData/ALen. Never copies the payload, never
  blocks, never raises. AMaxMessage is the ceiling on the length field's value
  (body bytes including the 4 length bytes).

  On pgOk, AMsg.Payload points into AData and AMsg.TotalLen is the bytes to
  advance by. On pgNeedMore, AMsg.TotalLen is 0 and AMsg.Payload is empty. }
function PgParseMessage(AData: PByte; ALen: PtrUInt; AMaxMessage: PtrUInt;
  out AMsg: TPgMessage; out AErr: string): TPgParseOutcome;

{ Encode one typed message: type byte, int32 length (4 + payload), payload.
  Raises EPgEncodeError when the payload cannot fit the length field. }
function PgMessage(AKind: AnsiChar; const APayload: AnsiString): AnsiString;

{ The SSLRequest: 8 bytes, no type byte, sent before anything else to ask the
  server to switch to TLS. The server answers with one byte, 'S' or 'N' - and
  that answer is NOT a framed message, which is why the startup exchange has its
  own reader elsewhere. }
function PgSslRequest: AnsiString;

{ The StartupMessage: no type byte; length, protocol version, then
  name/value pairs, each NUL-terminated, then a final NUL for the end of the
  list. APairs is name, value, name, value...

  Refuses (EPgEncodeError): an odd count, an empty name (which would be read as
  the list terminator and drop everything after it) and a NUL inside a name or
  value (which would truncate it silently). }
function PgStartupMessage(const APairs: array of string): AnsiString;

implementation

{ Big-endian readers and writers. Kept local: 4-byte network order is not a
  shared concern, and a unit that exports PutBE32 invites misuse in a place that
  needs something else. }
function ReadBE32(P: PByte): LongInt;
begin
  Result := LongInt((Int64(P[0]) shl 24) or (Int64(P[1]) shl 16) or
    (Int64(P[2]) shl 8) or Int64(P[3]));
end;

procedure WriteBE32(P: PByte; AValue: LongInt);
begin
  P[0] := Byte((AValue shr 24) and $FF);
  P[1] := Byte((AValue shr 16) and $FF);
  P[2] := Byte((AValue shr 8) and $FF);
  P[3] := Byte(AValue and $FF);
end;

function PgParseMessage(AData: PByte; ALen: PtrUInt; AMaxMessage: PtrUInt;
  out AMsg: TPgMessage; out AErr: string): TPgParseOutcome;
var
  Declared: LongInt;
  Total: PtrUInt;
begin
  AMsg.Kind := #0;
  AMsg.Payload := SliceEmpty;
  AMsg.TotalLen := 0;
  AErr := '';

  { Type byte + the 4 length bytes. A nil AData with ALen 0 lands here, so the
    empty buffer is answered without ever dereferencing. }
  if (AData = nil) or (ALen < 5) then
    Exit(pgNeedMore);

  Declared := ReadBE32(AData + 1);

  { BELOW 4 A FRAME CAN NEVER BE VALID: the length includes its own four bytes,
    so the smallest legal message is the header alone. Waiting for more cannot
    fix it, and reporting "need more" would hold the connection open forever. }
  if Declared < 4 then
  begin
    AErr := Format('Postgres message length %d is below the minimum of 4',
      [Declared]);
    Exit(pgBadLength);
  end;

  { REFUSED ON THE PEER'S CLAIM, not after waiting for the bytes. 84 MB of
    allocation and read on an attacker's say-so is a one-packet out-of-memory. }
  if PtrUInt(Declared) > AMaxMessage then
  begin
    AErr := Format('Postgres message length %d exceeds the %d-byte ceiling',
      [Declared, AMaxMessage]);
    Exit(pgTooBig);
  end;

  Total := 1 + PtrUInt(Declared);
  if ALen < Total then
    Exit(pgNeedMore);

  AMsg.Kind := AnsiChar(AData[0]);
  AMsg.Payload := SliceOf(AData + 5, PtrUInt(Declared) - 4);
  AMsg.TotalLen := Total;
  Result := pgOk;
end;

function PgMessage(AKind: AnsiChar; const APayload: AnsiString): AnsiString;
var
  Len: Int64;
  N: PtrUInt;
begin
  Len := Length(APayload);
  { The length field is a SIGNED int32 and counts itself: a payload that would
    make it exceed High(LongInt) cannot be encoded. }
  if Len + 4 > High(LongInt) then
    raise EPgEncodeError.CreateFmt(
      'Postgres message payload of %d bytes does not fit the length field', [Len]);

  N := PtrUInt(Len);
  SetLength(Result, 5 + N);
  Result[1] := AnsiChar(AKind);
  WriteBE32(PByte(@Result[2]), LongInt(4 + N));
  if N > 0 then
    Move(PAnsiChar(APayload)^, Result[6], N);
end;

function PgSslRequest: AnsiString;
begin
  { int32 length 8, int32 SSLRequest code 80877103 = $04D2162F. NO type byte. }
  SetLength(Result, 8);
  WriteBE32(PByte(@Result[1]), 8);
  WriteBE32(PByte(@Result[5]), 80877103);
end;

function PgStartupMessage(const APairs: array of string): AnsiString;
var
  I, P, BodyLen, Total: Integer;
  S: string;
begin
  if (Length(APairs) mod 2) <> 0 then
    raise EPgEncodeError.Create('Postgres startup parameters must be name/value ' +
      'pairs; an odd count has a name with no value');

  { Validate BEFORE sizing, so a refused pair never allocates the whole message
    and never leaves a half-built string for a caller to send by mistake. }
  BodyLen := 0;
  I := 0;
  while I <= High(APairs) do
  begin
    S := APairs[I];   { the name }
    if S = '' then
      raise EPgEncodeError.Create(
        'A Postgres startup parameter name cannot be empty: a NUL is the list ' +
        'terminator, so an empty name would end the list early');
    if Pos(#0, S) > 0 then
      raise EPgEncodeError.Create(
        'A Postgres startup parameter name cannot contain a NUL byte');
    Inc(BodyLen, Length(S) + 1);

    S := APairs[I + 1];  { the value }
    if Pos(#0, S) > 0 then
      raise EPgEncodeError.Create(
        'A Postgres startup parameter value cannot contain a NUL byte: it ' +
        'would be truncated silently on the wire');
    Inc(BodyLen, Length(S) + 1);
    Inc(I, 2);
  end;

  { length (4) + protocol version (4) + pairs + the terminating NUL }
  Total := 4 + 4 + BodyLen + 1;
  SetLength(Result, Total);
  WriteBE32(PByte(@Result[1]), LongInt(Total));
  WriteBE32(PByte(@Result[5]), LongInt(PgProtocolVersion));
  P := 9;
  I := 0;
  while I <= High(APairs) do
  begin
    Move(PAnsiChar(AnsiString(APairs[I]))^, Result[P], Length(APairs[I]));
    Inc(P, Length(APairs[I]));
    { WRITTEN, NOT ASSUMED. FPC's SetLength reallocates and does NOT zero the
      new region, so relying on it left the separators as whatever the heap
      held - the test saw 'userspostgrestdatabase3test' where the pairs should
      be. The NULs are part of the message, so they are part of the write. }
    Result[P] := #0;
    Inc(P);

    Move(PAnsiChar(AnsiString(APairs[I + 1]))^, Result[P], Length(APairs[I + 1]));
    Inc(P, Length(APairs[I + 1]));
    Result[P] := #0;
    Inc(P);
    Inc(I, 2);
  end;
  { The list terminator: a NUL after the last pair, at index Total. }
  Result[P] := #0;
end;

end.
