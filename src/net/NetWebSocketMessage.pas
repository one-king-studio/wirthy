unit NetWebSocketMessage;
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
  SysUtils, NetWebSocketFrame;

const
  { Bounds the cost of 1-byte continuations. A peer sending 100k single-byte
    fragments should not cost us 100k bookkeeping steps without limit. }
  WsDefaultMaxParts = 1024;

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
