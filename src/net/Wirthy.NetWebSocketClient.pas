unit Wirthy.NetWebSocketClient;
{ A WebSocket client: connect, upgrade, then frames - blocking, for a CLI or a
  worker thread.

  WHY BLOCKING, AND WHY THAT IS HONEST. This drives its own handshake with bounded
  polls rather than returning a state machine. A caller that needs non-blocking
  has THttpExchange's pattern to follow, and the framing is already shared, so
  nothing here is wasted: the same TWebSocketProtocol does the work once the
  handshake is done, and it is the client role that differs - not the framing.

  THE FRAMING IS NOT DUPLICATED. `TWebSocketProtocol.Create(wrClient, ...)` masks
  outbound frames because masking is a property of the ROLE. A second framing
  implementation for the client would be a second place for the RFC to be wrong,
  which is the same argument THttpClient makes for sharing its codec.

  THE HANDSHAKE RESPONSE IS VALIDATED, not trusted. A 101 with the wrong
  Sec-WebSocket-Accept means we are talking to something that is not the server we
  asked for - a proxy, or a confused peer - and continuing would send frames into
  a socket whose other end expects something else entirely. }

{$mode delphi}{$H+}

interface

uses
  { NetProtocol for TProtocolAction: the client drives the same protocol object,
    so it needs the seam's action type. }
  { NetWebSocketAccept, NOT HttpWebSocketUpgrade: computing the accept key is RFC
    6455 work at index 2, and reaching up to src/http for it would violate the
    one-way rule - which the architecture test caught when it was written the
    other way round. The handshake VALIDATION still lives in src/http. }
  SysUtils, Classes, BaseUnix, Sockets, Wirthy.Slice, Wirthy.NetTcpConnect, Wirthy.NetProtocol,
  Wirthy.NetWebSocketFrame, Wirthy.NetWebSocketAccept, Wirthy.NetWebSocket;

type
  TWebSocketClient = class
  private
    FFd: Integer;
    FProto: TWebSocketProtocol;
    FHost: string;
    FPath: string;
    FPort: Word;
    FTimeoutMs: Integer;
    FClosed: Boolean;
    FRole: TWsRole;
    { Set by the OnMessage callback during Receive, so the caller gets a return
      value instead of having to supply a method reference for a one-shot read. }
    FLastOp: TWsOpcode;
    FLastData: PByte;
    FLastLen: PtrUInt;
    FHas: Boolean;
    FLastPongs: Integer;
    FLastPongPayload: AnsiString;
    { Read whatever is available into the protocol. Returns False ONLY when the
      connection is gone - a poll that times out with no data is not an error, and
      conflating the two made Receive report "closed" on an idle but healthy
      socket. }
    function PumpOnce(AWaitMs: Integer; out AClosed: Boolean): Boolean;
    function DoHandshake(const AConnectErr: string): Boolean;
    function TakeMessage(ASender: TObject; AOpcode: TWsOpcode;
      AData: PByte; ALen: PtrUInt): Boolean;
  public
    constructor Create(ATimeoutMs: Integer = 10000);
    destructor Destroy; override;

    { Connect and perform the opening handshake. False with AError set - which
      distinguishes a refused connection from a rejected handshake, because the
      remediation differs. }
    function Connect(const AHost, APath: string; APort: Word;
      out AError: string): Boolean;

    { Send a complete text or binary message as ONE frame. A message that needs
      fragmenting is the caller's decision, not something done silently. }
    function SendText(const AText: string): Boolean;
    function SendBinary(AData: PByte; ALen: PtrUInt): Boolean;
    { Send a ping. Exposed because keepalive is the caller's policy, and a caller
      should not have to encode a frame to keep a connection alive. }
    function SendPing(const APayload: string = ''): Boolean;

    { Wait for one message. False on timeout, close, or protocol error, with
      AError saying which. On success AData points into the protocol's buffer and
      is valid until the next call. }
    function Receive(out AOpcode: TWsOpcode; out AData: PByte; out ALen: PtrUInt;
      out AError: string): Boolean;

    { Begin the closing handshake and release the socket. Idempotent. }
    procedure Close;

    property Role: TWsRole read FRole write FRole;
    property TimeoutMs: Integer read FTimeoutMs write FTimeoutMs;
  end;

implementation

constructor TWebSocketClient.Create(ATimeoutMs: Integer);
begin
  inherited Create;
  FTimeoutMs := ATimeoutMs;
  FFd := -1;
  FRole := wrClient;
end;

destructor TWebSocketClient.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TWebSocketClient.Close;
begin
  if FClosed then
    Exit;
  FClosed := True;
  if FProto <> nil then
  begin
    try
      FProto.Close(1000);
    except
    end;
    { FreeAndNil, NOT := nil. TWebSocketProtocol is a CLASS, so it is not
      reference-counted: assigning nil orphans the object and its message
      assembler, which the leak check caught as 4 unfreed blocks. Only INTERFACE
      fields are refcounted - this is the same trap the handshake test hit with
      an interface held twice. }
    FreeAndNil(FProto);
  end;
  if FFd >= 0 then
  begin
    fpClose(FFd);
    FFd := -1;
  end;
end;

function TWebSocketClient.DoHandshake(const AConnectErr: string): Boolean;
var
  Key: array[0..15] of Byte;
  KeyB64, Req, Resp, Accept: string;
  I, N: Integer;
  U: QWord;
  Deadline: Int64;
  Buf: array[0..1023] of Byte;
  Fds: array[0..0] of TPollFd;
  Lower: string;
begin
  Result := False;
  if AConnectErr <> '' then
    Exit;

  { A 16-byte random nonce, base64. Filled from the clock and the pid rather than
    an RNG: the handshake key is a CORRELATION token, not a secret - RFC 6455 is
    explicit that it exists to prove the peer understood the protocol, not to
    provide entropy. Saying so avoids implying a security property it lacks. }
  { QWord throughout: -Crtio's overflow and range checks are a real service on
    arithmetic that is meant to stay in bounds, and an xorshift is not that. Using
    an UNSIGNED type makes the wrap explicit in the arithmetic rather than hidden
    behind disabled checks, which is the version that stays correct if someone
    later re-enables them. }
  U := QWord(GetTickCount64) xor (QWord(fpGetPid) shl 16);
  for I := 0 to 15 do
  begin
    Key[I] := Byte(U and $FF);
    U := (U shr 8) xor (U shl 7);
  end;
  KeyB64 := WsBase64Encode(@Key[0], 16);

  Req := 'GET ' + FPath + ' HTTP/1.1'#13#10 +
    'Host: ' + FHost + ':' + IntToStr(FPort) + #13#10 +
    'Upgrade: websocket'#13#10 +
    'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: ' + KeyB64 + #13#10 +
    'Sec-WebSocket-Version: 13'#13#10#13#10;

  if fpSend(FFd, PAnsiChar(AnsiString(Req)), Length(Req), 0) <= 0 then
    Exit;

  { Read until the response head is complete. Bounded, because a peer that sends
    headers forever must not hold the caller. }
  Resp := '';
  Deadline := Int64(GetTickCount64) + Int64(FTimeoutMs);
  while (Pos(#13#10#13#10, Resp) = 0) and (Int64(GetTickCount64) < Deadline) do
  begin
    Fds[0].fd := FFd;
    Fds[0].events := POLLIN;
    Fds[0].revents := 0;
    if FpPoll(@Fds[0], 1, 50) > 0 then
    begin
      N := fpRecv(FFd, @Buf[0], SizeOf(Buf), 0);
      if N <= 0 then
        Exit;
      SetLength(Resp, Length(Resp) + N);
      Move(Buf[0], Resp[Length(Resp) - N + 1], N);
    end;
  end;
  if Pos(#13#10#13#10, Resp) = 0 then
    Exit;

  { 101, and nothing else. }
  if Pos('101', Copy(Resp, 1, 16)) = 0 then
    Exit;

  Accept := WsAcceptKey(KeyB64);
  Lower := LowerCase(Resp);
  { The accept value is the ONLY thing that proves the peer understood the
    handshake. A 101 without it means we are talking to something else. }
  if Pos(LowerCase(Accept), Lower) = 0 then
    Exit;

  FProto := TWebSocketProtocol.Create(FRole);
  { The callback records the message so Receive can return it directly. A
    callback-free Receive would need a second delivery style in the protocol, and
    one seam is better than two. }
  FProto.OnMessage := TakeMessage;
  Result := True;
end;

function TWebSocketClient.Connect(const AHost, APath: string; APort: Word;
  out AError: string): Boolean;
var
  C: TTcpConnect;
  Addr: TResolvedAddr;
  R: TConnectResult;
  Fds: array[0..0] of TPollFd;
  Deadline: Int64;
  Detail: string;
begin
  Result := False;
  AError := '';
  FHost := AHost;
  FPath := APath;
  FPort := APort;
  if FPath = '' then
    FPath := '/';

  C := TTcpConnect.Create;
  try
    if ResolveAddr(AnsiString(AHost), APort, Addr) <> rrOk then
    begin
      AError := 'cannot resolve ' + AHost;
      Exit;
    end;
    R := C.BeginConnect(Addr, FTimeoutMs);
    if R = ccInProgress then
    begin
      Deadline := Int64(GetTickCount64) + Int64(FTimeoutMs);
      while (R = ccInProgress) and (Int64(GetTickCount64) < Deadline) do
      begin
        Fds[0].fd := C.Socket;
        Fds[0].events := POLLOUT;
        Fds[0].revents := 0;
        if FpPoll(@Fds[0], 1, 20) > 0 then
          R := C.Advance;
      end;
    end;
    if R <> ccConnected then
    begin
      case R of
        ccRefused:     AError := 'connection refused';
        ccTimedOut:    AError := 'connect timed out';
        ccUnreachable: AError := 'host unreachable';
        ccNameNotFound: AError := 'name not found';
      else
        AError := 'connect failed';
      end;
      Exit;
    end;
    FFd := C.TakeSocket;
    if FFd < 0 then
    begin
      AError := 'connect completed without a socket';
      Exit;
    end;
  finally
    C.Free;
  end;

  { From here the descriptor is ours regardless of outcome, so a failed handshake
    must not leak it. }
  fpFcntl(FFd, F_SETFL, fpFcntl(FFd, F_GETFL, 0) or O_NONBLOCK);
  Detail := '';
  if not DoHandshake(Detail) then
  begin
    { The distinction matters: a refused TCP connection is not a rejected
      handshake, and the caller debugs them differently. }
    AError := 'websocket handshake rejected by ' + AHost + ':' + IntToStr(APort);
    fpClose(FFd);
    FFd := -1;
    Exit;
  end;
  Result := True;
end;

function TWebSocketClient.TakeMessage(ASender: TObject; AOpcode: TWsOpcode;
  AData: PByte; ALen: PtrUInt): Boolean;
begin
  FLastOp := AOpcode;
  FLastData := AData;
  FLastLen := ALen;
  FHas := True;
  Result := True;
end;

function TWebSocketClient.PumpOnce(AWaitMs: Integer; out AClosed: Boolean): Boolean;
var
  Buf: array[0..4095] of Byte;
  N: Integer;
  Fds: array[0..0] of TPollFd;
  Data: TSlice;
  Action: TProtocolAction;
begin
  Result := False;
  AClosed := False;
  if (FProto = nil) or (FFd < 0) then
  begin
    AClosed := True;
    Exit;
  end;

  Fds[0].fd := FFd;
  Fds[0].events := POLLIN;
  Fds[0].revents := 0;
  { A timeout is NOT a closed connection: the peer may simply have nothing to say
    yet, which is the normal state for a WebSocket between messages. }
  if FpPoll(@Fds[0], 1, AWaitMs) <= 0 then
    Exit;

  N := fpRecv(FFd, @Buf[0], SizeOf(Buf), 0);
  if N <= 0 then
  begin
    AClosed := True;
    Exit;
  end;

  Action := FProto.OnData(SliceOf(@Buf[0], PtrUInt(N)));

  { Whatever the protocol queued - a pong, a close echo - goes out now. }
  Data := FProto.TakeOutput;
  if Data.Len > 0 then
    fpSend(FFd, Data.P, Data.Len, 0);

  if Action = paClose then
    AClosed := True;
  Result := not AClosed;
end;

function TWebSocketClient.SendText(const AText: string): Boolean;
var
  Data: TSlice;
begin
  Result := False;
  if (FProto = nil) or FClosed then
    Exit;
  FProto.SendText(AText);
  Data := FProto.TakeOutput;
  if Data.Len > 0 then
    Result := fpSend(FFd, Data.P, Data.Len, 0) = Integer(Data.Len);
end;

function TWebSocketClient.SendPing(const APayload: string): Boolean;
var
  Data: TSlice;
begin
  Result := False;
  if (FProto = nil) or FClosed then
    Exit;
  FProto.SendPing(APayload);
  Data := FProto.TakeOutput;
  if Data.Len > 0 then
    Result := fpSend(FFd, Data.P, Data.Len, 0) = Integer(Data.Len);
end;

function TWebSocketClient.SendBinary(AData: PByte; ALen: PtrUInt): Boolean;
var
  Data: TSlice;
begin
  Result := False;
  if (FProto = nil) or FClosed then
    Exit;
  FProto.SendBinary(AData, ALen);
  Data := FProto.TakeOutput;
  if Data.Len > 0 then
    Result := fpSend(FFd, Data.P, Data.Len, 0) = Integer(Data.Len);
end;

function TWebSocketClient.Receive(out AOpcode: TWsOpcode;
  out AData: PByte; out ALen: PtrUInt; out AError: string): Boolean;
var
  Deadline: Int64;
  Closed: Boolean;
begin
  { The protocol delivers messages through a callback, not a queue, so this
      drives it one poll at a time until a message lands. The callback stashes the
      last message for this call - a small seam that keeps TWebSocketProtocol's
      design (handed bytes, told what to do) intact rather than adding a second
      delivery style for one caller. }
  Result := False;
  AOpcode := woContinuation;
  AData := nil;
  ALen := 0;
  AError := '';
  if FProto = nil then
  begin
    AError := 'not connected';
    Exit;
  end;

  FLastOp := woContinuation;
  FLastData := nil;
  FLastLen := 0;
  FHas := False;
  if FProto <> nil then
    FLastPongs := FProto.PongsReceived;

  Deadline := Int64(GetTickCount64) + Int64(FTimeoutMs);
  while Int64(GetTickCount64) < Deadline do
  begin
    if FHas then
    begin
      AOpcode := FLastOp;
      AData := FLastData;
      ALen := FLastLen;
      Result := True;
      Exit;
    end;

    { A PONG IS A CONTROL FRAME AND NEVER BECOMES A MESSAGE. The protocol answers
      and records it inline, by design - a server does not want pings delivered as
      application data. A client waiting only on OnMessage would therefore block
      forever after sending a ping, which is exactly what this test caught. }
    if (FProto <> nil) and (FProto.PongsReceived <> FLastPongs) then
    begin
      FLastPongs := FProto.PongsReceived;
      AOpcode := woPong;
      { The payload too: a pong echoes the ping, so a caller can match it to the
        ping it answered rather than merely knowing a reply came. }
      FLastPongPayload := FProto.LastPong;
      if Length(FLastPongPayload) > 0 then
      begin
        AData := PByte(PAnsiChar(FLastPongPayload));
        ALen := PtrUInt(Length(FLastPongPayload));
      end
      else
      begin
        AData := nil;
        ALen := 0;
      end;
      Result := True;
      Exit;
    end;
    { Loop until the deadline. A poll with no data just means the peer is quiet,
      so only a genuinely closed connection ends the wait early. }
    Closed := False;
    if not PumpOnce(50, Closed) and Closed then
    begin
      AError := 'connection closed';
      Exit;
    end;
  end;
  AError := 'receive timed out';
end;

end.
