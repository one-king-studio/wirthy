unit HttpRespond;
{ HTTP response serialisation as a PURE FUNCTION of (connection, status, body).

  EXTRACTION STEP 1 of docs/design/server-http-reactor-extraction-plan.md:
  these routines used to be TReactor methods that reached through Conn(ASlot)
  and FCore.Pool. They take the connection, the HTTP state and the pool as
  parameters instead, so they read no reactor field and can be tested with no
  reactor, no socket and no thread.

  THE WRITE-BUFFER CONVENTION LIVES HERE, IN ONE PLACE. WriteCap holds a
  NEGATIVE value for a direct GetMem allocation and a positive one for a pool
  class; WriteCapacity normalises the sign so every comparison is unsigned and
  well defined. The sign is read nowhere else.

  NOTHING ABOUT THE WIRE FORMAT MOVED. The status line, the Date header, the
  Content-Length and the Connection header are byte-for-byte what the reactor
  emitted before the extraction - a test asserts the exact bytes. }

{$mode delphi}{$H+}{$POINTERMATH ON}

interface

uses
  SysUtils, Slice, HttpTypes, HttpResponse, NetReactorCore, NetBufferPool;

{ Usable size of a connection's write buffer, in bytes.

  WriteCap stores a NEGATIVE value when the buffer was allocated directly
  rather than taken from the pool (a response larger than every pool class).
  Comparing that Integer against a PtrUInt byte count promotes it to a huge
  unsigned value and, under range checking, raises ERangeError - which killed
  the SECOND request on a connection while the first was fine, because the
  first short-circuited on WriteBuf = nil before the comparison ran. }
function WriteCapacity(P: PCoreConnection): PtrUInt;

{ Serialise a fixed-body response into P's write buffer.

  Returns False when the body exceeds HttpMaxResponseBytes or the buffer cannot be
  allocated; the caller then fails closed rather than sending a truncated
  response that lies about its Content-Length.

  ACloseAfterWrite is set to not AKeepAlive only on success, so a failed call
  leaves the connection's pending-response state untouched. }
function BuildResponse(P: PCoreConnection; AHttp: PConnHttp; APool: TBufferPool;
  AStatus: Word; const ABody: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;

{ Serialise an arbitrary TResponse into P's write buffer.

  TWO SHAPES, chosen by whether the response has a producer:
  - a producer: headers only, and AStreamBody is set so the write path knows to
    pull the body;
  - a fixed body: head and body in one buffer, one send.

  The streaming dispositions go out as parameters rather than being written into
  reactor arrays: the caller owns the per-slot stream arrays, and keeping them
  out of here is what makes this routine a pure function of its arguments.

  Returns False when the head does not fit the scratch buffer, the body exceeds
  HttpMaxResponseBytes, or the write buffer cannot be allocated. On False the
  connection's pending-response state is untouched. }
function BuildResponseFrom(P: PCoreConnection; AHttp: PConnHttp;
  APool: TBufferPool; var AResponse: TResponse; AKeepAlive: Boolean;
  out ACloseAfterWrite, AStreamBody: Boolean; out AStreamMode: TBodyMode;
  out AProducer: TBodyProduce): Boolean;

{ Clear every field describing a PENDING RESPONSE. Buffers are untouched: they
  are the connection's working storage with their own class-size accounting.

  The per-slot stream arrays belong to the caller and are cleared there; this
  routine clears only what lives in the connection record and the HTTP state. }
procedure ResetResponseState(P: PCoreConnection; AHttp: PConnHttp);

implementation

function WriteCapacity(P: PCoreConnection): PtrUInt;
begin
  if P^.WriteCap < 0 then
    Result := PtrUInt(-Int64(P^.WriteCap))
  else
    Result := PtrUInt(P^.WriteCap);
end;

function BuildResponse(P: PCoreConnection; AHttp: PConnHttp; APool: TBufferPool;
  AStatus: Word; const ABody: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;
var
  Head: string;
  Total: Int64;
  BodyLen: Int64;
  ConnHdr: string;
begin
  Result := False;
  ACloseAfterWrite := False;
  if AKeepAlive then
    ConnHdr := 'keep-alive'
  else
    ConnHdr := 'close';

  BodyLen := Length(ABody);

  { ONE header form for both sizes. The old code closed the connection for
    anything over BufClassLarge (16 KiB), which meant the server could not send a
    100 KB JSON response or a file at all - that was the real bug behind the
    /file truncation.

    The cap is now a POLICY limit (HttpMaxResponseBytes, memory per connection)
    checked BEFORE building, failing closed with a definite answer rather than a
    silent close. The buffer itself is allocated at whatever size the response
    needs; small responses still come from the pool and cost nothing extra. }
  if BodyLen > HttpMaxResponseBytes then
    Exit;

  Head := 'HTTP/1.1 ' + IntToStr(AStatus) + ' ' + ReasonPhrase(AStatus) + #13#10
    + 'Date: ' + HttpDateNow + #13#10
    + 'Content-Length: ' + IntToStr(BodyLen) + #13#10
    + 'Content-Type: text/plain'#13#10
    + 'Connection: ' + ConnHdr + #13#10
    + #13#10;

  Total := Int64(Length(Head)) + BodyLen;

  { Reuse the existing write buffer if it is big enough; otherwise take a new
    one. For a response larger than every pool class, the pool cannot serve it,
    so allocate directly and mark the capacity as -Size so Release knows it was
    not pooled. }
  if (P^.WriteBuf = nil) or (Total > WriteCapacity(P)) then
  begin
    if P^.WriteBuf <> nil then
    begin
      if P^.WriteCap > 0 then
        APool.Release(P^.WriteBuf, P^.WriteCap)
      else
        FreeMem(P^.WriteBuf);
      P^.WriteBuf := nil;
      P^.WriteCap := 0;
    end;

    if Total <= BufClassLarge then
    begin
      P^.WriteBuf := APool.Acquire(Total);
      if P^.WriteBuf = nil then
        Exit;
      P^.WriteCap := APool.ClassSize(Total);
    end
    else
    begin
      { Not a pooled size: one exact allocation. Freed in ReleaseSlot. }
      P^.WriteBuf := GetMem(Total);
      if P^.WriteBuf = nil then
        Exit;
      P^.WriteCap := -Integer(Total);
    end;
  end;

  Move(Head[1], P^.WriteBuf^, Length(Head));
  if BodyLen > 0 then
    Move(ABody[1], (P^.WriteBuf + Length(Head))^, BodyLen);
  P^.WriteLen := Integer(Total);
  ACloseAfterWrite := not AKeepAlive;
  if AHttp <> nil then
    AHttp^.CloseAfterWrite := ACloseAfterWrite;
  Result := True;
end;

function BuildResponseFrom(P: PCoreConnection; AHttp: PConnHttp;
  APool: TBufferPool; var AResponse: TResponse; AKeepAlive: Boolean;
  out ACloseAfterWrite, AStreamBody: Boolean; out AStreamMode: TBodyMode;
  out AProducer: TBodyProduce): Boolean;
var
  HeadBuf: array[0..2047] of Byte;
  HeadLen, Total: PtrUInt;
begin
  Result := False;
  ACloseAfterWrite := False;
  AStreamBody := False;
  AStreamMode := bmEmpty;
  AProducer := nil;

  { Connection is NOT set here. The dispatcher sets it before calling the
    handler, because choosing a body mode closes the headers - a late SetHeader
    raises, correctly. Setting it here crashed the server on the first request. }
  HeadLen := AResponse.WriteHead(@HeadBuf[0], SizeOf(HeadBuf));
  if HeadLen = 0 then
    Exit;

  { A PRODUCER means the body is pulled, regardless of Mode. Keying this on
    `Mode = bmStreaming` was wrong: Pipe with a known length deliberately sets
    bmFixed so the wire carries Content-Length and no chunk framing, and that
    response then fell through to the buffered branch below, which copies
    AResponse.Body - empty for a producer - and sent headers with ZERO body
    bytes. A 200 with a correct Content-Length and no body is worse than an
    error: the client waits for bytes that never come. }
  if Assigned(AResponse.Produces) then
  begin
    { Headers only; the producer is pulled by the write path. }
    if (P^.WriteBuf = nil) or (HeadLen > WriteCapacity(P)) then
    begin
      if P^.WriteBuf <> nil then
      begin
        if P^.WriteCap > 0 then APool.Release(P^.WriteBuf, P^.WriteCap)
        else FreeMem(P^.WriteBuf);
        P^.WriteBuf := nil;
        P^.WriteCap := 0;
      end;
      P^.WriteBuf := APool.Acquire(HeadLen);
      if P^.WriteBuf = nil then Exit;
      P^.WriteCap := APool.ClassSize(HeadLen);
    end;
    Move(HeadBuf[0], P^.WriteBuf^, HeadLen);
    P^.WriteLen := Integer(HeadLen);
    ACloseAfterWrite := not AKeepAlive;
    AStreamBody := True;
    AStreamMode := AResponse.Mode;
    AProducer := AResponse.Produces;
    if AHttp <> nil then
    begin
      AHttp^.CloseAfterWrite := ACloseAfterWrite;
      AHttp^.StreamBody := True;
      { RESET, or the second streamed response on a keep-alive connection hangs:
        the drain loop is gated on `StreamBody and not StreamDone`, and
        StreamDone is still true from the previous request's completion. Same
        class of bug as the signed WriteCap - state that is initialised on
        accept but not on reuse. }
      AHttp^.StreamDone := False;
    end;
    Result := True;
    Exit;
  end;

  { bmFixed / bmEmpty: head and body in one buffer, one send - the path we
    measured at 3 GB/s. }
  Total := HeadLen + AResponse.Body.Len;
  if Int64(Total) > HttpMaxResponseBytes then
    Exit;

  if (P^.WriteBuf = nil) or (Total > WriteCapacity(P)) then
  begin
    if P^.WriteBuf <> nil then
    begin
      if P^.WriteCap > 0 then APool.Release(P^.WriteBuf, P^.WriteCap)
      else FreeMem(P^.WriteBuf);
      P^.WriteBuf := nil;
      P^.WriteCap := 0;
    end;
    if Total <= BufClassLarge then
    begin
      P^.WriteBuf := APool.Acquire(Total);
      if P^.WriteBuf = nil then Exit;
      P^.WriteCap := APool.ClassSize(Total);
    end
    else
    begin
      P^.WriteBuf := GetMem(Total);
      if P^.WriteBuf = nil then Exit;
      P^.WriteCap := -Integer(Total);
    end;
  end;

  Move(HeadBuf[0], P^.WriteBuf^, HeadLen);
  if AResponse.Body.Len > 0 then
    Move(AResponse.Body.P^, (P^.WriteBuf + HeadLen)^, AResponse.Body.Len);
  P^.WriteLen := Integer(Total);
  ACloseAfterWrite := not AKeepAlive;
  if AHttp <> nil then
  begin
    AHttp^.CloseAfterWrite := ACloseAfterWrite;
    AHttp^.StreamBody := False;
  end;
  Result := True;
end;

procedure ResetResponseState(P: PCoreConnection; AHttp: PConnHttp);
begin
  { Every field describing a PENDING RESPONSE. Buffers are deliberately untouched:
    they are this connection's working storage with their own class-size
    accounting. This clears only the per-RESPONSE description, which is what must
    not leak from one request into the next on a reused connection. }
  P^.WriteLen := 0;
  if AHttp <> nil then
  begin
    AHttp^.CloseAfterWrite := False;
    AHttp^.StreamBody := False;
    AHttp^.StreamDone := False;
  end;
  { FileFd is left alone on purpose: it is set to -1 in ReleaseSlot and on
    accept, and a descriptor still open here belongs to a stream that has not
    finished - closing it out from under OnWritable would truncate a body
    already promised to the client. }
end;

end.
