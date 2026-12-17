unit Wirthy.NetWebSocketMessage;
{ Reassembling a WebSocket MESSAGE from its FRAMES (RFC 6455 5.4).

  WHY THIS IS A SEPARATE UNIT FROM THE FRAMER. `NetWebSocketFrame` is stateless:
  bytes in, a verdict out, no memory of the last call. This is the opposite - it
  owns a growing buffer and a message in progress - and mixing a stateful
  accumulator into a unit of pure functions would make the fuzzable framer harder
  to reason about. The split is the same one that keeps the HTTP parser pure.

  THE CASE THAT IS ALMOST ALWAYS MISSED. A control frame may arrive BETWEEN the
  fragments of a data message (RFC 6455 5.4). A reassembler that assumes "a
  message is a contiguous run of fragments" works in every test that never
  interleaves a ping, and fails in production against a client that keepalives
  mid-upload. The test ControlFramesDoNotDisturbAnOpenMessage is the test for it.

  COMPRESSION WOULD CHANGE EVERYTHING HERE, and does not in v1: RFC 7692
  permessage-deflate lets a sender end a fragment's DEFLATE block mid-message, so
  the bytes are not a plain concatenation. The spec defers it; this comment
  exists so the next person knows where it would attach rather than discovering
  it by breaking reassembly. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.NetWebSocketFrame;

const
  { Bounds the cost of pathological fragmentation.

  WAS 1024, WHICH WAS WRONG. Autobahn cases 9.3 and 9.4 send a 4 MiB message in
  64-byte fragments - 65,536 fragments - and a 1024 cap closed a perfectly legal
  connection with 1009. My own denial-of-service defence was rejecting legitimate
  traffic.

  THE BYTE CEILING IS THE REAL DEFENCE, and it already exists: a message cannot
  exceed WsDefaultMaxMessage (16 MiB) however it is fragmented, so memory is
  bounded regardless of part count. The part cap only limits BOOKKEEPING steps,
  so it should be generous enough never to bind on real traffic. 100,000 covers
  a 6 MiB message in 64-byte pieces and still stops a peer that sends an
  unbounded stream of empty continuations. }
  WsDefaultMaxParts = 100000;

{ Is ABuf valid UTF-8 as RFC 3629 defines it?

  REQUIRED BY RFC 6455 8.1: a text message MUST be UTF-8, and a receiver MUST
  fail the connection (1007) on invalid data. This is not a nicety - a text frame
  is defined as UTF-8, so accepting invalid bytes hands the application a string
  its language may reject or, worse, silently mangle.

  It rejects:
    - overlong encodings (RFC 3629 forbids them; they are the classic way to
      smuggle a NUL past a length check),
    - surrogates U+D800..U+DFFF (not characters, and CESU-8 uses them),
    - code points above U+10FFFF,
    - a truncated sequence at the end of the buffer.

  IT DOES NOT ACCEPT "ALMOST". Each branch returns False rather than skipping,
  because a lenient validator is indistinguishable from no validator for the
  inputs that matter. }
function WsIsValidUtf8(ABuf: PByte; ALen: PtrUInt): Boolean;

type
  { What the assembler is holding. Only msComplete is deliverable. }
  TWsMessageState = (msIdle, msCollecting, msComplete);

  TWsMessageAssembler = class
  private
    FBuf: PByte;
    FLen: PtrUInt;
    FCap: PtrUInt;
    FState: TWsMessageState;
    { The opcode of the FIRST frame. Continuations carry no opcode of their own,
      so the message's type lives here or nowhere. }
    FOpcode: TWsOpcode;
    FParts: Integer;
    FMaxMessage: QWord;
    FMaxParts: Integer;
    procedure EnsureCapacity(ANeed: PtrUInt);
  public
    constructor Create(AMaxMessage: QWord = WsDefaultMaxMessage;
      AMaxParts: Integer = WsDefaultMaxParts);
    destructor Destroy; override;

    { A data frame arrived. AStart is true for text/binary (a new message), false
      for continuation (appending to the open one).

      False with AErr on a protocol violation: a continuation with nothing open,
      or a new data frame while a message is incomplete. Both MUST fail the
      connection - RFC 6455 does not allow either. }
    function AddData(AOpcode: TWsOpcode; AStart: Boolean; APayload: PByte;
      APayloadLen: PtrUInt; AFin: Boolean; out AErr: string): Boolean;

    { Take the assembled message. Only valid in msComplete; transfers the bytes
      to the caller's view and resets to idle.

      The returned pointer refers to the assembler's buffer, which stays valid
      until the next AddData. Copy it if it must outlive that. }
    function TakeMessage(out AData: PByte; out ALen: PtrUInt;
      out AOpcode: TWsOpcode): Boolean;

    { Abandon whatever is held. Used on close and on error. }
    procedure Reset;

    property State: TWsMessageState read FState;
    { Bytes accumulated so far, for a limit check or an early rejection. }
    property BytesSoFar: PtrUInt read FLen;
  end;

implementation

function WsIsValidUtf8(ABuf: PByte; ALen: PtrUInt): Boolean;
var
  I, Need, J: PtrUInt;
  B, Lo, Hi: Byte;
  Cp: Cardinal;
begin
  Result := False;
  if ABuf = nil then
    Exit(ALen = 0);
  I := 0;
  while I < ALen do
  begin
    B := ABuf[I];
    if B < $80 then
    begin
      Inc(I);
      Continue;
    end;

    if (B and $E0) = $C0 then
    begin
      Need := 1;
      Cp := B and $1F;
      { Overlong: a 2-byte sequence must encode U+0080 or above. }
      Lo := $C2;
      Hi := $DF;
    end
    else if (B and $F0) = $E0 then
    begin
      Need := 2;
      Cp := B and $0F;
      Lo := $E0;
      Hi := $EF;
    end
    else if (B and $F8) = $F0 then
    begin
      Need := 3;
      Cp := B and $07;
      Lo := $F0;
      Hi := $F4;
    end
    else
      Exit;   { continuation byte as a lead, or a 5/6-byte form }

    if (B < Lo) or (B > Hi) then
      Exit;

    if I + Need >= ALen then
      Exit;     { truncated at the end }

    for J := 1 to Need do
    begin
      B := ABuf[I + J];
      if (B and $C0) <> $80 then
        Exit;
      Cp := (Cp shl 6) or (B and $3F);
    end;

    { Surrogates are not characters, and CESU-8 encodes them this way. }
    if (Cp >= $D800) and (Cp <= $DFFF) then
      Exit;
    if Cp > $10FFFF then
      Exit;
    { The three overlong cases that the lead-byte range alone does not catch. }
    if (Need = 2) and (Cp < $800) then
      Exit;
    if (Need = 3) and (Cp < $10000) then
      Exit;

    Inc(I, Need + 1);
  end;
  Result := True;
end;

constructor TWsMessageAssembler.Create(AMaxMessage: QWord; AMaxParts: Integer);
begin
  inherited Create;
  FBuf := nil;
  FLen := 0;
  FCap := 0;
  FState := msIdle;
  FParts := 0;
  FMaxMessage := AMaxMessage;
  FMaxParts := AMaxParts;
end;

destructor TWsMessageAssembler.Destroy;
begin
  if FBuf <> nil then
    FreeMem(FBuf);
  inherited Destroy;
end;

procedure TWsMessageAssembler.Reset;
begin
  FLen := 0;
  FState := msIdle;
  FParts := 0;
  FOpcode := woContinuation;
end;

{ Grow geometrically, never on the peer's claimed length.

  The ceiling is enforced BEFORE the copy in AddData, so this is only ever asked
  for a size we have already agreed to hold. Doubling keeps total copying linear;
  allocating exactly what each fragment needs would make a message of N one-byte
  fragments cost O(N^2) copies, which is a cheap denial of service. }
procedure TWsMessageAssembler.EnsureCapacity(ANeed: PtrUInt);
var
  NewCap: PtrUInt;
begin
  if ANeed <= FCap then
    Exit;
  NewCap := FCap;
  if NewCap = 0 then
    NewCap := 4096;
  while NewCap < ANeed do
    NewCap := NewCap * 2;
  ReallocMem(FBuf, NewCap);
  FCap := NewCap;
end;

function TWsMessageAssembler.AddData(AOpcode: TWsOpcode; AStart: Boolean;
  APayload: PByte; APayloadLen: PtrUInt; AFin: Boolean;
  out AErr: string): Boolean;
begin
  Result := False;
  AErr := '';

  if AStart then
  begin
    { A new data frame while a message is incomplete means the peer abandoned a
      fragmented message without a continuation, which RFC 6455 forbids. The
      alternative reading - "start over" - would silently discard bytes the
      application may already have been promised. }
    if FState = msCollecting then
    begin
      AErr := 'new data frame while a fragmented message is incomplete';
      Exit;
    end;
    if (AOpcode <> woText) and (AOpcode <> woBinary) then
    begin
      AErr := 'AddData called with a non-data opcode';
      Exit;
    end;
    FOpcode := AOpcode;
    FLen := 0;
    FParts := 0;
  end
  else
  begin
    { A continuation with nothing open. This is the check that catches a peer
      starting mid-stream, and it is easy to omit because a well-behaved peer
      never does it. }
    if FState <> msCollecting then
    begin
      AErr := 'continuation frame with no message in progress';
      Exit;
    end;
  end;

  Inc(FParts);
  if FParts > FMaxParts then
  begin
    AErr := Format('message exceeded %d fragments', [FMaxParts]);
    Exit;
  end;

  { The ceiling, against the TOTAL and before the copy. A peer that declares a
    small frame and sends many of them is exactly how a per-frame limit gets
    bypassed. }
  if QWord(FLen) + QWord(APayloadLen) > FMaxMessage then
  begin
    AErr := Format('message exceeded %d bytes', [FMaxMessage]);
    Exit;
  end;

  if APayloadLen > 0 then
  begin
    EnsureCapacity(FLen + APayloadLen);
    Move(APayload^, (FBuf + FLen)^, APayloadLen);
    Inc(FLen, APayloadLen);
  end;

  if AFin then
    FState := msComplete
  else
    FState := msCollecting;

  Result := True;
end;

function TWsMessageAssembler.TakeMessage(out AData: PByte; out ALen: PtrUInt;
  out AOpcode: TWsOpcode): Boolean;
begin
  Result := False;
  AData := nil;
  ALen := 0;
  AOpcode := FOpcode;
  if FState <> msComplete then
    Exit;
  AData := FBuf;
  ALen := FLen;
  { Reset the LENGTH but keep the allocation: the next message reuses the buffer,
    and the returned pointer stays valid until the next AddData. Freeing here
    would make TakeMessage's contract "use before I reallocate", which is a
    harder rule to obey than "use before the next frame". }
  FLen := 0;
  FParts := 0;
  FState := msIdle;
  Result := True;
end;

end.
