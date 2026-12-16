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

type
  { WHERE SERIALISED BYTES GO.

    WHY A SINK AND NOT THE CONNECTION. This serialiser used to write straight
    into PCoreConnection^.WriteBuf - the reactor's storage. A protocol
    (IConnectionProtocol) has NO connection and no write buffer: it hands bytes
    to the process through TakeOutput. A sink is the one seam that serves both,
    so ONE serialiser still produces the ONE wire format - see
    docs/features/Http_As_Protocol/.

    Plain function pointers, NOT `of object`: a sink is built on the stack for
    one call, so there is no allocation and no hidden interface reference on the
    per-response path. }
  TResponseSink = record
    Context: Pointer;
    { Reserve ANeed contiguous bytes and return a pointer to them, or nil when
      the storage cannot hold that much. }
    Reserve: function(AContext: Pointer; ANeed: PtrUInt): PByte;
    { Commit the AUsed bytes written into the reserved block. }
    Commit: procedure(AContext: Pointer; AUsed: PtrUInt);
  end;

{ The sink that writes into a connection's write buffer - what this code has
  always done: from the pool when the size fits a class, from GetMem otherwise,
  with the sign convention WriteCapacity normalises.

  ACtx is CALLER-OWNED and must outlive the sink: a stack local beside the sink
  is the intended use. Nothing is allocated - a New() here would leak, because
  a record holding plain function pointers has no destructor to free it. }
  TReactorSinkCtx = record
    P: PCoreConnection;
    Pool: TBufferPool;
  end;
  PReactorSinkCtx = ^TReactorSinkCtx;

function ReactorSink(var ACtx: TReactorSinkCtx; P: PCoreConnection;
  APool: TBufferPool): TResponseSink;

{ Serialise a fixed-body response into ANY sink. The wire bytes are identical
  to what BuildResponse has always produced. }
function BuildResponseTo(const ASink: TResponseSink; AStatus: Word;
  const ABody: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;

{ Write ONLY the head for a body the caller will stream itself - a file served
  through a bounded buffer. The length is known (fstat), so the framing is
  Content-Length and NOT chunked, which keeps the wire format of a static file
  identical to what sendfile produced. }
function BuildHeadTo(const ASink: TResponseSink; AStatus: Word;
  AContentLength: Int64; const AContentType: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;

{ Serialise an arbitrary TResponse into ANY sink: a producer's headers only,
  or head+body in one buffer. }
function BuildResponseFromTo(const ASink: TResponseSink;
  var AResponse: TResponse; AKeepAlive: Boolean;
  out ACloseAfterWrite, AStreamBody: Boolean; out AStreamMode: TBodyMode;
  out AProducer: TBodyProduce): Boolean;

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

{ ---- the reactor's sink --------------------------------------------------- }

function ReactorSinkReserve(AContext: Pointer; ANeed: PtrUInt): PByte;
var
  Ctx: PReactorSinkCtx;
  P: PCoreConnection;
begin
  Result := nil;
  Ctx := AContext;
  P := Ctx^.P;
  if P = nil then
    Exit;

  { Reuse the existing write buffer if it is big enough; otherwise take a new
    one. For a response larger than every pool class the pool cannot serve it,
    so allocate directly and mark the capacity as -Size so Release knows it was
    not pooled. }
  if (P^.WriteBuf <> nil) and (ANeed <= WriteCapacity(P)) then
    Exit(P^.WriteBuf);

  if P^.WriteBuf <> nil then
  begin
    if P^.WriteCap > 0 then
      Ctx^.Pool.Release(P^.WriteBuf, P^.WriteCap)
    else
      FreeMem(P^.WriteBuf);
    P^.WriteBuf := nil;
    P^.WriteCap := 0;
  end;

  if ANeed <= BufClassLarge then
  begin
    P^.WriteBuf := Ctx^.Pool.Acquire(ANeed);
    if P^.WriteBuf = nil then
      Exit;
    P^.WriteCap := Ctx^.Pool.ClassSize(ANeed);
  end
  else
  begin
    { Not a pooled size: one exact allocation. Freed in ReleaseSlot. }
    P^.WriteBuf := GetMem(ANeed);
    if P^.WriteBuf = nil then
      Exit;
    P^.WriteCap := -Integer(ANeed);
  end;
  Result := P^.WriteBuf;
end;

procedure ReactorSinkCommit(AContext: Pointer; AUsed: PtrUInt);
begin
  PReactorSinkCtx(AContext)^.P^.WriteLen := Integer(AUsed);
end;

function ReactorSink(var ACtx: TReactorSinkCtx; P: PCoreConnection;
  APool: TBufferPool): TResponseSink;
begin
  ACtx.P := P;
  ACtx.Pool := APool;
  Result.Context := @ACtx;
  Result.Reserve := ReactorSinkReserve;
  Result.Commit := ReactorSinkCommit;
end;

function BuildResponseTo(const ASink: TResponseSink; AStatus: Word;
  const ABody: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;
var
  Head: string;
  Total: Int64;
  BodyLen: Int64;
  ConnHdr: string;
  Dest: PByte;
begin
  Result := False;
  ACloseAfterWrite := False;
  if AKeepAlive then
    ConnHdr := 'keep-alive'
  else
    ConnHdr := 'close';

  BodyLen := Length(ABody);

  { THE CAP IS A POLICY LIMIT (HttpMaxResponseBytes, memory per connection)
    checked BEFORE building, failing closed with a definite answer rather than a
    silent close. It is checked before the sink is asked for anything, so a
    refused response allocates nothing. }
  if BodyLen > HttpMaxResponseBytes then
    Exit;

  Head := 'HTTP/1.1 ' + IntToStr(AStatus) + ' ' + ReasonPhrase(AStatus) + #13#10
    + 'Date: ' + HttpDateNow + #13#10
    + 'Content-Length: ' + IntToStr(BodyLen) + #13#10
    + 'Content-Type: text/plain'#13#10
    + 'Connection: ' + ConnHdr + #13#10
    + #13#10;

  Total := Int64(Length(Head)) + BodyLen;
  Dest := ASink.Reserve(ASink.Context, PtrUInt(Total));
  if Dest = nil then
    Exit;

  Move(Head[1], Dest^, Length(Head));
  if BodyLen > 0 then
    Move(ABody[1], (Dest + Length(Head))^, BodyLen);
  ASink.Commit(ASink.Context, PtrUInt(Total));
  ACloseAfterWrite := not AKeepAlive;
  Result := True;
end;

function BuildHeadTo(const ASink: TResponseSink; AStatus: Word;
  AContentLength: Int64; const AContentType: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;
var
  Head: string;
  ConnHdr: string;
  Dest: PByte;
begin
  Result := False;
  ACloseAfterWrite := False;
  if AKeepAlive then
    ConnHdr := 'keep-alive'
  else
    ConnHdr := 'close';

  { THE SAME POLICY LIMIT, checked before anything is allocated. A file larger
    than HttpMaxResponseBytes is refused rather than promised. }
  if AContentLength > HttpMaxResponseBytes then
    Exit;

  Head := 'HTTP/1.1 ' + IntToStr(AStatus) + ' ' + ReasonPhrase(AStatus) + #13#10
    + 'Date: ' + HttpDateNow + #13#10
    + 'Content-Length: ' + IntToStr(AContentLength) + #13#10
    + 'Content-Type: ' + AContentType + #13#10
    + 'Connection: ' + ConnHdr + #13#10
    + #13#10;

  Dest := ASink.Reserve(ASink.Context, PtrUInt(Length(Head)));
  if Dest = nil then
    Exit;
  Move(Head[1], Dest^, Length(Head));
  ASink.Commit(ASink.Context, PtrUInt(Length(Head)));
  ACloseAfterWrite := not AKeepAlive;
  Result := True;
end;

function BuildResponse(P: PCoreConnection; AHttp: PConnHttp; APool: TBufferPool;
  AStatus: Word; const ABody: string; AKeepAlive: Boolean;
  out ACloseAfterWrite: Boolean): Boolean;
var
  Ctx: TReactorSinkCtx;
begin
  { The reactor's sink writes into P^.WriteBuf exactly as this routine used to
    do directly; the wire bytes are identical. The context is a stack local
    because the sink holds a POINTER to it. }
  Result := BuildResponseTo(ReactorSink(Ctx, P, APool), AStatus, ABody,
    AKeepAlive, ACloseAfterWrite);
  if AHttp <> nil then
    AHttp^.CloseAfterWrite := ACloseAfterWrite;
end;

function BuildResponseFromTo(const ASink: TResponseSink;
  var AResponse: TResponse; AKeepAlive: Boolean;
  out ACloseAfterWrite, AStreamBody: Boolean; out AStreamMode: TBodyMode;
  out AProducer: TBodyProduce): Boolean;
var
  HeadBuf: array[0..2047] of Byte;
  HeadLen, Total: PtrUInt;
  Dest: PByte;
begin
  Result := False;
  ACloseAfterWrite := False;
  AStreamBody := False;
  AStreamMode := bmEmpty;
  AProducer := nil;

  { The caller sets Connection BEFORE the handler runs, because choosing a body
    mode closes the headers - a late SetHeader raises, correctly. }
  HeadLen := AResponse.WriteHead(@HeadBuf[0], SizeOf(HeadBuf));
  if HeadLen = 0 then
    Exit;

  { A PRODUCER means the body is pulled, regardless of Mode: headers only. }
  if Assigned(AResponse.Produces) then
  begin
    Dest := ASink.Reserve(ASink.Context, HeadLen);
    if Dest = nil then
      Exit;
    Move(HeadBuf[0], Dest^, HeadLen);
    ASink.Commit(ASink.Context, HeadLen);
    ACloseAfterWrite := not AKeepAlive;
    AStreamBody := True;
    AStreamMode := AResponse.Mode;
    AProducer := AResponse.Produces;
    Result := True;
    Exit;
  end;

  { bmFixed / bmEmpty: head and body in one buffer, one send. }
  Total := HeadLen + AResponse.Body.Len;
  if Int64(Total) > HttpMaxResponseBytes then
    Exit;
  Dest := ASink.Reserve(ASink.Context, Total);
  if Dest = nil then
    Exit;
  Move(HeadBuf[0], Dest^, HeadLen);
  if AResponse.Body.Len > 0 then
    Move(AResponse.Body.P^, (Dest + HeadLen)^, AResponse.Body.Len);
  ASink.Commit(ASink.Context, Total);
  ACloseAfterWrite := not AKeepAlive;
  Result := True;
end;

function BuildResponseFrom(P: PCoreConnection; AHttp: PConnHttp;
  APool: TBufferPool; var AResponse: TResponse; AKeepAlive: Boolean;
  out ACloseAfterWrite, AStreamBody: Boolean; out AStreamMode: TBodyMode;
  out AProducer: TBodyProduce): Boolean;
var
  Ctx: TReactorSinkCtx;
begin
  Result := BuildResponseFromTo(ReactorSink(Ctx, P, APool), AResponse,
    AKeepAlive, ACloseAfterWrite, AStreamBody, AStreamMode, AProducer);
  { The per-connection HTTP state belongs to the REACTOR's wrapper, not to the
    sink-based core: a protocol owns no connection to write into. }
  if AHttp <> nil then
  begin
    AHttp^.CloseAfterWrite := ACloseAfterWrite;
    AHttp^.StreamBody := AStreamBody;
    if AStreamBody then
      AHttp^.StreamDone := False;
  end;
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
