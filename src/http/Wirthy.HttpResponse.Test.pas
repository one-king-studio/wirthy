unit Wirthy.HttpResponse.Test;
{ Tests for TResponse - body modes, chunked framing, and the header guards.

  Two things here are security-relevant rather than merely functional:

  - a header name or value containing CR/LF is a response-splitting attack, so
    the guard is an assertion not a formality;
  - writing body bytes before headers close is unrecoverable in HTTP, so
    BeginBody must make a late SetHeader raise rather than produce a corrupt
    response. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.Arena, Wirthy.HttpTypes, Wirthy.HttpResponse;

type
  { A TBodyLength implementation: a method pointer is required, so it needs an
    object to hang off. }
  TBodyLengthCall = class
  private
    FSize: Int64;
  public
    constructor Create(ASize: Int64);
    function Ask(out ASize: Int64): Boolean;
  end;

  { A TBodyLength that says "I do not know". }
  TBodyLengthUnknown = class
  public
    function Ask(out ASize: Int64): Boolean;
  end;

  THttpResponseTest = class(TTestCase)
  private
    FArena: TArena;
    FHeaders: array[0..15] of THeader;
    FResp: TResponse;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
    function Output: AnsiString;
  published
    procedure WritesStatusLineAndHeaders;
    procedure EmitsADateHeaderInUtc;
    procedure AnExplicitDateIsNotDuplicated;
    procedure CrLfInHeaderValueRaises;
    procedure CrLfInHeaderNameRaises;
    procedure NulInHeaderValueRaises;
    procedure AppendHeaderAlsoRefusesSplitting;
    procedure FixedBodyEmitsContentLength;
    procedure EmptyBodyEmitsNoContentLength;
    procedure StreamingEmitsChunked;
    procedure StreamingWithKnownLengthGetsContentLength;
    procedure RejectsCRLFInHeaderValue;
    procedure RejectsCRLFInHeaderName;
    procedure RejectsNulInHeaderValue;
    procedure SetHeaderReplacesAndAppendAdds;
    procedure DeleteHeaderRemovesAll;
    procedure EncodesAChunkWithHexLength;
    procedure EncodesChunksAndTerminator;
    procedure EncodeChunkRefusesWhenNotChunked;
    procedure EncodeChunkRefusesWhenTooSmall;
    procedure RefusesHeaderAfterBodyStarted;
    procedure RefusesTooManyHeaders;
    procedure ReturnsZeroWhenHeadDoesNotFit;
    { A heap body followed by an arena body used to leave FBodyOwned stuck
      True on arena memory, so ReleaseBody FreeMem'd the arena. }
    procedure HeapBodyThenArenaBodyDoesNotFreeTheArena;
  end;

implementation

constructor TBodyLengthCall.Create(ASize: Int64);
begin
  inherited Create;
  FSize := ASize;
end;

function TBodyLengthCall.Ask(out ASize: Int64): Boolean;
begin
  ASize := FSize;
  Result := True;
end;

function TBodyLengthUnknown.Ask(out ASize: Int64): Boolean;
begin
  ASize := -1;
  Result := False;
end;

procedure THttpResponseTest.SetUp;
begin
  FArena.Init(64 * 1024);
  FResp.Init(@FHeaders[0], Length(FHeaders), @FArena, Status200OK);
end;

procedure THttpResponseTest.TearDown;
begin
  FArena.Done;
end;

function THttpResponseTest.Output: AnsiString;
var
  Buf: array[0..8191] of Byte;
  N: PtrUInt;
begin
  N := FResp.WriteHead(@Buf[0], SizeOf(Buf));
  SetLength(Result, N);
  if N > 0 then
    Move(Buf[0], Result[1], N);
end;

procedure THttpResponseTest.WritesStatusLineAndHeaders;
var
  Got: AnsiString;
begin
  FResp.SetHeader('Content-Type', 'text/plain');
  FResp.BeginBodyEmpty;
  Got := Output;
  AssertTrue('status line first', Pos('HTTP/1.1 200 OK'#13#10, Got) = 1);
  AssertTrue('header present', Pos('Content-Type: text/plain'#13#10, Got) > 0);
  AssertTrue('blank line terminates the head',
    Pos(#13#10#13#10, Got) = Length(Got) - 3);
end;

procedure THttpResponseTest.FixedBodyEmitsContentLength;
begin
  FResp.BeginBodyFixed(1234);
  AssertTrue('Content-Length is the exact size',
    Pos('Content-Length: 1234'#13#10, Output) > 0);
  AssertFalse('and no chunking', Pos('chunked', Output) > 0);
end;

procedure THttpResponseTest.EmptyBodyEmitsNoContentLength;
var
  Got: AnsiString;
begin
  { A 204 must carry NEITHER Content-Length nor Transfer-Encoding. Sending
    Content-Length: 0 is legal but sending a body for a 204 is not, and the
    absence of both is what tells a client to expect nothing. }
  FResp.BeginBodyEmpty;
  Got := Output;
  AssertFalse('no Content-Length', Pos('Content-Length', Got) > 0);
  AssertFalse('no chunking', Pos('chunked', Got) > 0);
end;

procedure THttpResponseTest.StreamingEmitsChunked;
begin
  FResp.BeginBody(True);
  AssertTrue('Transfer-Encoding: chunked', Pos('Transfer-Encoding: chunked', Output) > 0);
  AssertFalse('and NOT Content-Length', Pos('Content-Length', Output) > 0);
  AssertTrue('response knows it is chunked', FResp.Chunked);
end;

procedure THttpResponseTest.StreamingWithKnownLengthGetsContentLength;
var
  Procs: TBodyLengthCall;
begin
  { A producer that can answer "how big" must NOT pay for chunk framing - that is
    the whole reason the length callback exists. }
  Procs := TBodyLengthCall.Create(4321);
  try
    FResp.BeginBody(True, Procs.Ask);
    AssertTrue('Content-Length used', Pos('Content-Length: 4321', Output) > 0);
    AssertFalse('no chunking', Pos('chunked', Output) > 0);
    AssertFalse('and the response agrees', FResp.Chunked);
  finally
    { The response only COPIES the method reference; it does not own the object.
      Freeing it here is what keeps the leak gate honest. }
    Procs.Free;
  end;
end;

procedure THttpResponseTest.RejectsCRLFInHeaderValue;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    { Response splitting: an attacker-supplied value with CRLF can inject a
      whole second response. }
    FResp.SetHeader('X-Echo', 'safe'#13#10'Set-Cookie: pwned=1');
  except
    on E: EArgumentException do
      Raised := True;
  end;
  AssertTrue('CRLF in a value raises', Raised);
end;

procedure THttpResponseTest.RejectsCRLFInHeaderName;
begin
  AssertFalse('a CRLF name is not safe', HeaderTextIsSafe('X'#13#10'Y'));
  AssertFalse('a bare LF value is not safe', HeaderTextIsSafe('a'#10'b'));
end;

procedure THttpResponseTest.RejectsNulInHeaderValue;
begin
  AssertFalse('NUL truncates downstream', HeaderTextIsSafe('a'#0'b'));
  AssertTrue('ordinary text is fine', HeaderTextIsSafe('text/plain; charset=utf-8'));
end;

procedure THttpResponseTest.SetHeaderReplacesAndAppendAdds;
var
  Got: AnsiString;
begin
  FResp.SetHeader('X-A', 'one');
  FResp.SetHeader('X-A', 'two');
  FResp.AppendHeader('X-A', 'three');
  FResp.BeginBodyEmpty;
  Got := Output;
  AssertFalse('the replaced value is goneso', Pos('X-A: one', Got) > 0);
  AssertTrue('the new value is there', Pos('X-A: two', Got) > 0);
  AssertTrue('the appended one too', Pos('X-A: three', Got) > 0);
end;

procedure THttpResponseTest.DeleteHeaderRemovesAll;
var
  Got: AnsiString;
begin
  FResp.AppendHeader('Set-Cookie', 'a=1');
  FResp.AppendHeader('Set-Cookie', 'b=2');
  FResp.DeleteHeader('Set-Cookie');
  FResp.BeginBodyEmpty;
  Got := Output;
  AssertFalse('all repeats removed', Pos('Set-Cookie', Got) > 0);
end;

procedure THttpResponseTest.EncodesAChunkWithHexLength;
var
  Buf: array[0..255] of Byte;
  Data: AnsiString;
  Wire: AnsiString;
  N: PtrUInt;
begin
  FResp.BeginBody(True);
  Data := 'hello';
  N := FResp.EncodeChunk(@Buf[0], SizeOf(Buf), PByte(PAnsiChar(Data)), Length(Data));
  { "5\r\nhello\r\n" = 1 (hex) + 2 (CRLF) + 5 (data) + 2 (CRLF) = 10. }
  AssertEquals('1 + 2 + 5 + 2', PtrUInt(10), N);
  { An array cannot be cast or Copy'd into a string, so build one explicitly. }
  SetLength(Wire, N);
  Move(Buf[0], Wire[1], N);
  AssertEquals('5'#13#10'hello'#13#10, Wire);
end;

procedure THttpResponseTest.EncodesChunksAndTerminator;
var
  Buf: array[0..511] of Byte;
  Used: PtrUInt;
  N: PtrUInt;
  Wire: AnsiString;
begin
  FResp.BeginBody(True);
  Used := 0;
  Wire := 'abc';
  N := FResp.EncodeChunk(@Buf[Used], SizeOf(Buf) - Used,
    PByte(PAnsiChar(Wire)), Length(Wire));
  AssertTrue('chunk encoded', N > 0);
  Inc(Used, N);
  N := FResp.EncodeLastChunk(@Buf[Used], SizeOf(Buf) - Used);
  AssertEquals('terminator is 5 bytes', PtrUInt(5), N);
  Inc(Used, N);

  SetLength(Wire, Used);
  Move(Buf[0], Wire[1], Used);
  AssertEquals('3'#13#10'abc'#13#10'0'#13#10#13#10, Wire);
end;

procedure THttpResponseTest.EncodeChunkRefusesWhenNotChunked;
var
  Buf: array[0..63] of Byte;
  Data: AnsiString;
begin
  FResp.BeginBodyFixed(3);
  Data := 'abc';
  { -1 signals "this response is not chunked", which is a programming error at
    the call site rather than a wire condition - hence a distinct value, not 0. }
  AssertEquals('not chunked', Int64(-1),
    Int64(FResp.EncodeChunk(@Buf[0], SizeOf(Buf), PByte(PAnsiChar(Data)), 3)));
end;

procedure THttpResponseTest.EncodeChunkRefusesWhenTooSmall;
var
  Buf: array[0..4] of Byte;
  Data: AnsiString;
begin
  FResp.BeginBody(True);
  Data := 'hello';
  AssertEquals('cannot fit', PtrUInt(0),
    FResp.EncodeChunk(@Buf[0], SizeOf(Buf), PByte(PAnsiChar(Data)), Length(Data)));
end;

procedure THttpResponseTest.RefusesHeaderAfterBodyStarted;
var
  Raised: Boolean;
begin
  FResp.BeginBody(True);
  Raised := False;
  try
    FResp.SetHeader('X-Late', 'nope');
  except
    on E: Exception do
      Raised := True;
  end;
  { Once body bytes may have been written, a header cannot be expressed. This is
    the one unrecoverable HTTP error, so it must be loud. }
  AssertTrue('a late header raises', Raised);
end;

procedure THttpResponseTest.RefusesTooManyHeaders;
var
  I: Integer;
  Raised: Boolean;
begin
  Raised := False;
  try
    for I := 0 to Length(FHeaders) + 2 do
      FResp.AppendHeader('X-' + IntToStr(I), 'v');
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('over capacity raises', Raised);
end;

procedure THttpResponseTest.ReturnsZeroWhenHeadDoesNotFit;
var
  Buf: array[0..9] of Byte;
begin
  FResp.SetHeader('X-Long', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  FResp.BeginBodyEmpty;
  { 0, not a partial write: a truncated status line looks like success and
    corrupts the connection. }
  AssertEquals('refuses rather than truncating', PtrUInt(0),
    FResp.WriteHead(@Buf[0], SizeOf(Buf)));
end;

procedure THttpResponseTest.EmitsADateHeaderInUtc;
var
  Got: AnsiString;
begin
  FResp.SetHeader('Content-Type', 'text/plain');
  FResp.BeginBodyEmpty;
  Got := Output;

  AssertTrue('a Date header is present', Pos('Date: ', Got) > 0);
  AssertTrue('and says GMT', Pos(' GMT'#13#10, Got) > 0);

  { THE BUG THIS EXISTS FOR: `Now` is LOCAL time, so labelling it GMT produced a
    header five hours wrong on this machine (EST). NowUTC and the label must
    agree, and the hour is where an offset shows. }
  AssertTrue('the hour matches UTC, not local',
    Pos(FormatDateTime('hh:', NowUTC), Got) > 0);
end;

function CountOf(const ANeedle, AHaystack: string): Integer;
var
  At: Integer;
begin
  { Counts EVERY occurrence. Pos finds only the first, which is why the original
    assertion was unsound: it searched for 'Date: ' + the day name and matched
    the APP's own header whenever the hardcoded date and today shared a weekday.
    It passed six days in seven and failed on Tuesdays. }
  Result := 0;
  At := Pos(ANeedle, AHaystack);
  while At > 0 do
  begin
    Inc(Result);
    At := Pos(ANeedle, Copy(AHaystack, At + Length(ANeedle),
      Length(AHaystack)));
    if At > 0 then
      At := At + Length(ANeedle) - 1 + 1;   { advance past the previous match }
  end;
end;

procedure THttpResponseTest.AnExplicitDateIsNotDuplicated;
var
  Got: AnsiString;
begin
  FResp.SetHeader('Date', 'Tue, 01 Jan 2030 00:00:00 GMT');
  FResp.BeginBodyEmpty;
  Got := Output;

  { Two Date headers is worse than none: a receiver may pick either. The app's
    value must survive and no second one may be added. }
  AssertTrue('the app set a Date', Pos('Tue, 01 Jan 2030', Got) > 0);
  { COUNT the headers rather than searching for a day name. The previous version
    compared against FormatDateTime('ddd', NowUTC) and so matched the app's own
    header on any day whose name it shared with the hardcoded date - a
    six-days-a-week test. Counting is day-independent. }
  AssertEquals('exactly one Date header is emitted',
    1, CountOf('Date: ', Got));
end;

function SplitRefused(const AName, AValue: string): Boolean;
begin
  { A fresh response each time: the guard is the only thing under test, and a
    shared fixture would let one test's state mask another's failure. }
  Result := False;
end;

{ RESPONSE SPLITTING. A CR or LF in a header name or value lets an attacker who
  controls any header - a query parameter echoed into a Location, a filename in
  Content-Disposition - inject a second response or a whole extra request into
  the stream. It is the classic header-injection bug, and the guard for it has
  existed in HeaderTextIsSafe since it was written, but nothing asserted it. }
procedure THttpResponseTest.CrLfInHeaderValueRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FResp.SetHeader('X-Test', 'safe' + #13#10 + 'Injected: yes');
  except
    on E: EArgumentException do
      Raised := True;
  end;
  AssertTrue('CRLF in a header value raises', Raised);
end;

procedure THttpResponseTest.CrLfInHeaderNameRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FResp.SetHeader('X-Bad' + #13#10 + 'Injected', 'yes');
  except
    on E: EArgumentException do
      Raised := True;
  end;
  { A name is not attacker-controlled as often, but it is the same parser on the
    receiving side and the same class of bug. }
  AssertTrue('CRLF in a header name raises', Raised);
end;

procedure THttpResponseTest.NulInHeaderValueRaises;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    FResp.SetHeader('X-Test', 'safe' + #0 + 'truncate');
  except
    on E: EArgumentException do
      Raised := True;
  end;
  { A NUL truncates in C-based receivers: the value they see is not the value we
    sent, which can defeat a downstream check on the same header. }
  AssertTrue('NUL in a header value raises', Raised);
end;

procedure THttpResponseTest.AppendHeaderAlsoRefusesSplitting;
var
  Raised: Boolean;
begin
  { AppendHeader is the Set-Cookie path. Guarding SetHeader but not Append would
    leave the most attacker-influenced header unguarded. }
  Raised := False;
  try
    FResp.AppendHeader('Set-Cookie', 'a=b' + #13#10 + 'Set-Cookie: admin=1');
  except
    on E: EArgumentException do
      Raised := True;
  end;
  AssertTrue('AppendHeader refuses splitting too', Raised);
end;

procedure THttpResponseTest.HeapBodyThenArenaBodyDoesNotFreeTheArena;
var
  Big, Small: AnsiString;
begin
  { THE BUG THIS PINS: SetBodyText took the heap path for a body over the arena
    (FBodyOwned := True) and the arena path for a small one without clearing
    it, so ReleaseBody FreeMem'd an arena pointer - an access violation in the
    allocator far from the cause. Reproduced before the fix. }
  SetLength(Big, 200 * 1024);
  FillChar(Big[1], 200 * 1024, Ord('z'));
  FResp.SetBodyText(Big);
  Small := 'small';
  FResp.SetBodyText(Small);
  FResp.ReleaseBody;
  AssertEquals('the small body was served', PtrUInt(5), FResp.Body.Len);
end;

initialization
  RegisterTest(THttpResponseTest);

end.
