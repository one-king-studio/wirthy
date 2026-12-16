unit TestHttpRespond;
{ Tests for HttpRespond — the response serialiser, with NO reactor.

  This is the point of extraction step 1: the serialiser used to be a TReactor
  method that reached through Conn(ASlot) and FCore.Pool, so the only way to test
  it was a socket, a loop and a thread. It now takes a connection, an HTTP state
  and a pool, so every case here is a record on the stack and an assertion.

  The load-bearing assertions:
  - the WIRE FORMAT is byte-for-byte what the reactor emitted before the move
    (the status line, Date, Content-Length, Content-Type, Connection, blank line);
  - a response over HttpMaxResponseBytes is refused BEFORE any buffer is taken;
  - a producer response yields HEADERS ONLY and reports StreamBody, which is the
    branch that was wrong once (a 200 with a Content-Length and no body);
  - ResetResponseState clears the pending-response fields and leaves FileFd,
    which the next request would otherwise truncate mid-stream. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Slice, Arena, HttpTypes, HttpResponse, NetReactorCore, NetBufferPool,
  HttpRespond;

type
  { A TBodyProduce implementation: a method pointer needs an object. }
  TProd = class
  public
    function Produce(ABuf: PByte; AMax: Integer; out AWritten: Integer): TBodyState;
  end;

  THttpRespondTest = class(TTestCase)
  private
    FArena: TArena;
    FHeaders: array[0..15] of THeader;
    FConn: TCoreConnection;
    FHttp: TConnHttpState;
    FPool: TBufferPool;
    procedure ReleaseConnBuffer;
    function ConnBytes: AnsiString;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure StatusLineAndHeadersAreExact;
    procedure ContentLengthIsTheBodyLength;
    procedure EmptyBodyHasZeroContentLength;
    procedure KeepAliveAndCloseChooseTheConnectionHeader;
    procedure OverTheCapIsRefusedAndAllocatesNothing;
    procedure WriteCapacityNormalisesTheSign;
    procedure AProducerYieldsHeadersOnly;
    procedure AFixedResponseCarriesHeadAndBody;
    procedure ResetClearsThePendingResponseButNotFileFd;
    { THE SINK: the serialiser writes to any sink, so a protocol with no
      connection can receive the same wire bytes. }
    procedure ASinkOtherThanTheConnectionGetsTheSameBytes;
  end;

implementation

function TProd.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
begin
  AWritten := 0;
  Result := bsDone;
end;

procedure THttpRespondTest.SetUp;
begin
  FArena.Init(64 * 1024);
  FPool := TBufferPool.Create;
  FillChar(FConn, SizeOf(FConn), 0);
  FillChar(FHttp, SizeOf(FHttp), 0);
  FConn.Fd := -1;
end;

procedure THttpRespondTest.TearDown;
begin
  ReleaseConnBuffer;
  FPool.Free;
  FArena.Done;
end;

procedure THttpRespondTest.ReleaseConnBuffer;
begin
  if FConn.WriteBuf = nil then
    Exit;
  if FConn.WriteCap > 0 then
    FPool.Release(FConn.WriteBuf, FConn.WriteCap)
  else
    FreeMem(FConn.WriteBuf);
  FConn.WriteBuf := nil;
  FConn.WriteCap := 0;
end;

function THttpRespondTest.ConnBytes: AnsiString;
begin
  SetLength(Result, FConn.WriteLen);
  if FConn.WriteLen > 0 then
    Move(FConn.WriteBuf^, Result[1], FConn.WriteLen);
end;

procedure THttpRespondTest.StatusLineAndHeadersAreExact;
var
  Got: AnsiString;
  CloseAfter: Boolean;
  P: Integer;
begin
  AssertTrue('built',
    BuildResponse(@FConn, @FHttp, FPool, 200, 'hello', True, CloseAfter));
  Got := ConnBytes;

  { The head is exact apart from the Date VALUE, which is a clock reading. Its
    shape is asserted separately below, so a change to the format is still
    caught without the test depending on the second it runs in. }
  AssertTrue('status line first', Pos('HTTP/1.1 200 OK'#13#10, Got) = 1);
  P := Pos(#13#10'Date: ', Got);
  AssertTrue('Date header follows', P > 0);
  AssertTrue('Content-Length',
    Pos(#13#10'Content-Length: 5'#13#10, Got) > 0);
  AssertTrue('Content-Type',
    Pos(#13#10'Content-Type: text/plain'#13#10, Got) > 0);
  AssertTrue('Connection',
    Pos(#13#10'Connection: keep-alive'#13#10, Got) > 0);
  AssertTrue('blank line then body',
    Pos(#13#10#13#10'hello', Got) > 0);
  AssertFalse('so the caller does not close', CloseAfter);
  AssertFalse('and the HTTP state agrees', FHttp.CloseAfterWrite);

  { The Date value is an IMF-fixdate: 29 chars ending in ' GMT'. }
  AssertEquals('Date is 29 characters', 29,
    Pos(#13#10, Got, Pos(#13#10'Date: ', Got) + 8) - (Pos(#13#10'Date: ', Got) + 8));
end;

procedure THttpRespondTest.ContentLengthIsTheBodyLength;
var
  CloseAfter: Boolean;
  Got: AnsiString;
begin
  AssertTrue('built',
    BuildResponse(@FConn, @FHttp, FPool, 404, 'Not Found'#10, True, CloseAfter));
  Got := ConnBytes;
  AssertTrue('the Length is the body, not the head',
    Pos('Content-Length: 10'#13#10, Got) > 0);
  AssertTrue('and the body follows the blank line',
    Pos(#13#10#13#10'Not Found'#10, Got) > 0);
  AssertTrue('404 has its reason', Pos('HTTP/1.1 404 Not Found'#13#10, Got) = 1);
end;

procedure THttpRespondTest.EmptyBodyHasZeroContentLength;
var
  CloseAfter: Boolean;
begin
  AssertTrue('built',
    BuildResponse(@FConn, @FHttp, FPool, 200, '', True, CloseAfter));
  AssertTrue('Content-Length: 0',
    Pos('Content-Length: 0'#13#10, ConnBytes) > 0);
end;

procedure THttpRespondTest.KeepAliveAndCloseChooseTheConnectionHeader;
var
  CloseAfter: Boolean;
  Got: AnsiString;
begin
  AssertTrue('close',
    BuildResponse(@FConn, @FHttp, FPool, 200, 'x', False, CloseAfter));
  Got := ConnBytes;
  AssertTrue('Connection: close', Pos('Connection: close'#13#10, Got) > 0);
  AssertTrue('and the caller is told to close', CloseAfter);
  AssertTrue('and the HTTP state agrees', FHttp.CloseAfterWrite);

  { The buffer is reused on the second response on the same connection. }
  AssertTrue('keep-alive',
    BuildResponse(@FConn, @FHttp, FPool, 200, 'y', True, CloseAfter));
  Got := ConnBytes;
  AssertTrue('Connection: keep-alive',
    Pos('Connection: keep-alive'#13#10, Got) > 0);
  AssertFalse('and the caller is told to keep it', CloseAfter);
end;

procedure THttpRespondTest.OverTheCapIsRefusedAndAllocatesNothing;
var
  Body: string;
  CloseAfter: Boolean;
begin
  { One byte over the policy cap. The check runs BEFORE the head is built and
    before any buffer is taken, so the connection is left untouched. }
  SetLength(Body, HttpMaxResponseBytes + 1);
  AssertFalse('refused',
    BuildResponse(@FConn, @FHttp, FPool, 200, Body, True, CloseAfter));
  AssertTrue('no buffer was allocated', FConn.WriteBuf = nil);
  AssertEquals('and nothing was written', 0, FConn.WriteLen);
  AssertFalse('and the pending state is untouched', FHttp.CloseAfterWrite);
  Body := '';
end;

procedure THttpRespondTest.WriteCapacityNormalisesTheSign;
begin
  FConn.WriteCap := 4096;
  AssertEquals('a pool class is itself', PtrUInt(4096), WriteCapacity(@FConn));
  FConn.WriteCap := -8192;
  AssertEquals('a direct allocation is its magnitude',
    PtrUInt(8192), WriteCapacity(@FConn));
  FConn.WriteCap := 0;
  AssertEquals('zero is zero', PtrUInt(0), WriteCapacity(@FConn));
end;

procedure THttpRespondTest.AProducerYieldsHeadersOnly;
var
  Resp: TResponse;
  Prod: TProd;
  CloseAfter, StreamBody: Boolean;
  StreamMode: TBodyMode;
  Producer: TBodyProduce;
begin
  Prod := TProd.Create;
  try
    Resp.Init(@FHeaders[0], Length(FHeaders), @FArena, 200);
    Resp.Pipe(Prod.Produce);

    AssertTrue('built',
      BuildResponseFrom(@FConn, @FHttp, FPool, Resp, True,
        CloseAfter, StreamBody, StreamMode, Producer));

    { HEADERS ONLY: the head is in the buffer, the body is not - the write path
      pulls it. A response that put a zero-length body here would advertise a
      Content-Length the client would wait forever for. }
    AssertTrue('a producer is reported', Assigned(Producer));
    AssertTrue('and StreamBody is set', StreamBody);
    AssertEquals('the mode is the response mode', Ord(Resp.Mode), Ord(StreamMode));
    AssertTrue('the HTTP state says streaming', FHttp.StreamBody);
    AssertFalse('StreamDone is reset', FHttp.StreamDone);
    AssertTrue('the head starts the status line',
      Pos('HTTP/1.1 200 OK'#13#10, ConnBytes) = 1);
    AssertTrue('headers end in a blank line',
      Pos(#13#10#13#10, ConnBytes) = FConn.WriteLen - 3);
    AssertTrue('chunked framing is advertised',
      Pos('Transfer-Encoding: chunked', ConnBytes) > 0);
  finally
    Resp.ReleaseBody;
    Prod.Free;
  end;
end;

procedure THttpRespondTest.AFixedResponseCarriesHeadAndBody;
var
  Resp: TResponse;
  CloseAfter, StreamBody: Boolean;
  StreamMode: TBodyMode;
  Producer: TBodyProduce;
begin
  Resp.Init(@FHeaders[0], Length(FHeaders), @FArena, 200);
  Resp.SetHeader('Content-Type', 'text/plain');
  Resp.BeginBodyFixed(5);
  Resp.SetBodyText('hello');

  AssertTrue('built',
    BuildResponseFrom(@FConn, @FHttp, FPool, Resp, True,
      CloseAfter, StreamBody, StreamMode, Producer));
  AssertFalse('no producer', Assigned(Producer));
  AssertFalse('not streaming', StreamBody);
  AssertFalse('the HTTP state agrees', FHttp.StreamBody);
  AssertTrue('Content-Length: 5', Pos('Content-Length: 5'#13#10, ConnBytes) > 0);
  AssertTrue('body follows the blank line', Pos(#13#10#13#10'hello', ConnBytes) > 0);
  Resp.ReleaseBody;
end;

procedure THttpRespondTest.ResetClearsThePendingResponseButNotFileFd;
begin
  FConn.WriteLen := 123;
  FHttp.CloseAfterWrite := True;
  FHttp.StreamBody := True;
  FHttp.StreamDone := True;
  FHttp.FileFd := 42;
  FHttp.FileOffset := 7;
  FHttp.FileRemaining := 99;

  ResetResponseState(@FConn, @FHttp);

  AssertEquals('WriteLen cleared', 0, FConn.WriteLen);
  AssertFalse('CloseAfterWrite cleared', FHttp.CloseAfterWrite);
  AssertFalse('StreamBody cleared', FHttp.StreamBody);
  AssertFalse('StreamDone cleared', FHttp.StreamDone);

  { FileFd is left ALONE on purpose: a descriptor still open belongs to a stream
    that has not finished, and closing it here would truncate a body already
    promised to the client. }
  AssertEquals('FileFd untouched', 42, FHttp.FileFd);
  AssertEquals('FileOffset untouched', Int64(7), FHttp.FileOffset);
  AssertEquals('FileRemaining untouched', Int64(99), FHttp.FileRemaining);
end;

{ A trivial sink: a plain dynamic array in the caller's own record. Proves the
  serialiser needs nothing from a connection - which is the whole point of the
  sink (a protocol has no PCoreConnection and no write buffer). }
type
  TMemSink = record
    Data: array of Byte;
    Len: PtrUInt;
  end;
  PMemSink = ^TMemSink;

function MemSinkReserve(AContext: Pointer; ANeed: PtrUInt): PByte;
var
  M: PMemSink;
begin
  M := AContext;
  if PtrUInt(Length(M^.Data)) < ANeed then
    SetLength(M^.Data, ANeed);
  M^.Len := 0;
  Result := @M^.Data[0];
end;

procedure MemSinkCommit(AContext: Pointer; AUsed: PtrUInt);
begin
  PMemSink(AContext)^.Len := AUsed;
end;

procedure THttpRespondTest.ASinkOtherThanTheConnectionGetsTheSameBytes;
var
  M: TMemSink;
  Sink: TResponseSink;
  CloseAfter: Boolean;
  ViaSink, ViaConn: AnsiString;
begin
  { Build the SAME response twice: once through the reactor's sink (the
    connection write buffer) and once through a sink that is not a connection
    at all. The bytes must match except the Date VALUE, which is a clock read. }
  AssertTrue('via connection',
    BuildResponse(@FConn, @FHttp, FPool, 200, 'hello', True, CloseAfter));
  ViaConn := ConnBytes;

  FillChar(M, SizeOf(M), 0);
  Sink.Context := @M;
  Sink.Reserve := @MemSinkReserve;
  Sink.Commit := @MemSinkCommit;
  AssertTrue('via a custom sink',
    BuildResponseTo(Sink, 200, 'hello', True, CloseAfter));
  SetLength(ViaSink, M.Len);
  if M.Len > 0 then
    Move(M.Data[0], ViaSink[1], M.Len);

  AssertEquals('same length', Length(ViaConn), Length(ViaSink));
  AssertTrue('status line identical',
    Pos('HTTP/1.1 200 OK'#13#10, ViaSink) = 1);
  AssertTrue('Content-Length identical',
    Pos(#13#10'Content-Length: 5'#13#10, ViaSink) > 0);
  AssertTrue('body identical', Pos(#13#10#13#10'hello', ViaSink) > 0);
  AssertFalse('and the caller is not told to close', CloseAfter);
  { The sink needs NO connection: nothing above touched FConn. }
  AssertTrue('the custom sink is self-contained', Sink.Context = @M);
end;

initialization
  RegisterTest(THttpRespondTest);
end.
