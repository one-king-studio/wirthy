unit Wirthy.HttpResponse;
{ A response that can be small, known-size, or streamed.

  THE SHAPE. Every response is: status line, headers, blank line, body. Once a
  body byte is written, no header can be added - that is the one unrecoverable
  error in HTTP, so BeginBody makes it loud rather than producing a corrupt
  response.

  THREE BODY MODES, chosen by what the producer can tell us:

    bmEmpty      no body at all (204, 304, HEAD)
    bmFixed      length known up front -> Content-Length, one writer
    bmStreaming  length unknown       -> Transfer-Encoding: chunked

  A file producer that can answer "how big is it" gets bmFixed and therefore NO
  chunking overhead. A transformer that cannot gets bmStreaming. Preserving the
  fast path is the point of having both.

  Why chunked exists at all: HTTP/1.1 requires either a Content-Length or a
  connection-close to delimit a body. A streaming handler knows neither, so the
  framing must be part of the protocol - len\r\ndata\r\n per chunk and 0\r\n\r\n
  to end. Without it, streaming is impossible, not merely slower.

  POD CONTRACT. TResponse holds no managed field: headers live in the caller's
  arena as slices, so SetHeader copies in rather than owning a string. The body
  SINK is a method reference (two pointers), which is POD-safe; the producer
  itself is thread-bound and must not cross a thread boundary. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice, Wirthy.Arena, Wirthy.HttpTypes;

const
  { A header name or value containing CR/LF is a response-splitting attack. }
  MaxHeaderCount = 64;
  MaxHeaderBytes = 16 * 1024;

  { The largest response the SERVER will build in one buffer (64 MiB). Beyond
    this the response builder fails closed rather than sending a truncated body
    that lies about its Content-Length. It is a POLICY limit (memory per
    connection), not an implementation ceiling.

    NAMED `HttpMaxResponseBytes`, not `MaxResponseBytes`, because
    HttpExchange.pas already exports a `MaxResponseBytes` of its own (16 MiB, the
    CLIENT-side ceiling). Two used units exporting one identifier is a silent
    shadowing trap in Pascal - the later unit in the uses clause wins - so the
    server-side cap gets a name that cannot be confused with the client's. }
  HttpMaxResponseBytes = 64 * 1024 * 1024;

type
  TBodyMode = (bmEmpty, bmFixed, bmStreaming);

  { bsMore: call again. bsDone: finished. bsNotReady: park the connection and
    wake it when there is something to produce. bsError: abort. }
  TBodyState = (bsMore, bsDone, bsNotReady, bsError);

  { Pull at most AMax bytes. AMax is pre-capped by the reactor's write high-water
    mark, so a producer physically cannot overrun the buffer - that bound is what
    replaces "await writer.ready" in a world without async/await. }
  TBodyProduce = function(ABuf: PByte; AMax: Integer;
    out AWritten: Integer): TBodyState of object;

  { Optional. A producer that knows its size reports it here and gets
    Content-Length instead of chunked framing. }
  TBodyLength = function(out ASize: Int64): Boolean of object;

  TResponse = record
  private
    FHeaders: PHeader;
    FHeaderCount: Integer;
    FHeaderCap: Integer;
    FArena: PArena;
    FStatus: Word;
    FMode: TBodyMode;
    FFixedLen: Int64;
    FProduce: TBodyProduce;
    FBody: TSlice;
    { True when FBody points at HEAP memory rather than into the arena. A body
      too large for the request arena is copied to the heap instead of raising:
      the arena is sized for headers, and a handler that sets a 64 KiB body is
      legitimate, not an error. }
    FBodyOwned: Boolean;
    FBodyStarted: Boolean;
    FChunked: Boolean;
    { NOT YET. A handler that sets this has not answered: the dispatcher does
      not serialise and the protocol parks the connection, to be answered later
      through TReactor.ResolveParked (docs/features/Cache_Fill/ParkAwait_v1). }
    FAwait: Boolean;
    function HeaderBytes: Integer;
  public
    { Reserve header storage in AStorage. The response does not own the arena;
      it must outlive the response. }
    procedure Init(AStorage: PHeader; ACapacity: Integer; AArena: PArena;
      AStatus: Word = Status200OK);

    { Adopt headers and a body that ALREADY live in a caller-owned buffer.

      For the client's response-parse path only. The parser hands over slices into
      the received bytes, so copying them through SetHeader would defeat the
      zero-copy design and need an arena the client does not have. The caller
      guarantees the buffer outlives the response. }
    procedure AdoptParsed(AStorage: PHeader; AHeaderCount: Integer;
      AStatus: Word; const ABody: TSlice);
    { Adopt a body this record now OWNS, freed by ReleaseBody.

      For the chunked decode path: the payload is a TRANSFORMATION of the
      received bytes, not a window into them, so it cannot be a slice of the
      caller's buffer. An earlier version pointed the response at a local
      dynamic array inside the parser - a dangling read the moment the parse
      returned, which the leak gate surfaced as a failure rather than a crash
      only because the test read the body immediately. }
    procedure AdoptOwnedBody(AStorage: PHeader; AHeaderCount: Integer;
      AStatus: Word; ABody: PByte; ABodyLen: PtrUInt);

    { Set replaces every existing header of that name; Append adds a repeat, which
      Set-Cookie and Accept legitimately need. Both reject CR/LF and raise. }
    procedure SetHeader(const AName, AValue: string);
    procedure AppendHeader(const AName, AValue: string);
    procedure DeleteHeader(const AName: string);
    function GetHeader(const AName: string): TSlice;
    function HasHeader(const AName: string): Boolean;

    { Close the headers and choose the framing. After this, SetHeader raises.
      AStreaming with a producer that answers ALength still gets Content-Length. }
    procedure BeginBody(AStreaming: Boolean; const ALength: TBodyLength = nil);
    procedure BeginBodyFixed(ASize: Int64);
    procedure BeginBodyEmpty;

    { A whole body, copied into the arena. Sets bmFixed with the exact length.
      Mutually exclusive with Pipe: a response has one body. Falls back to the
      heap when the body does not fit the arena. }
    procedure SetBodyText(const AText: string);

    { A whole body BORROWED from the caller - NO COPY. Sets bmFixed with the
      exact length and points the body at AData.

      THE LIFETIME RULE IS THE CALLER'S, and it is the reason this exists: the
      bytes must still be valid when the body is serialised. That is safe for a
      handler that returns and lets the dispatcher serialise in the same turn
      (THttpDispatcher.SerialiseFResp -> BuildResponseFromTo copies the body into
      the connection's write buffer before returning), which is how a cache hit
      avoids a copy of the value the store already holds.

      A response that already OWNED a body releases it first, so replacing an
      owned body with a view cannot leak. ReleaseBody does NOT free borrowed
      memory - FBodyOwned is False. }
    procedure SetBodyView(AData: PByte; ALen: PtrUInt);

    { Free a heap-backed body. MUST be called before Init reuses the record, or
      a body that did not fit the arena leaks. Free on an arena-backed body,
      which is the common case. }
    procedure ReleaseBody;
    { A streamed body. BeginBody decides the framing from whether ALength answers. }
    procedure Pipe(const AProduce: TBodyProduce; const ALength: TBodyLength = nil);

    { Serialise the status line and headers into ADest. Returns bytes written, or
      0 if ADest is too small. }
    function WriteHead(ADest: PByte; ACapacity: PtrUInt): PtrUInt;

    { Wrap one chunk for the wire. Returns bytes written, 0 when ABuf is too
      small, or -1 when the response is not chunked. }
    function EncodeChunk(ADest: PByte; ACapacity: PtrUInt;
      const AData: PByte; ALen: PtrUInt): PtrUInt;
    { The terminating 0\r\n\r\n. 0 when not chunked. }
    function EncodeLastChunk(ADest: PByte; ACapacity: PtrUInt): PtrUInt;

    property Status: Word read FStatus write FStatus;
    property Mode: TBodyMode read FMode;
    property Produces: TBodyProduce read FProduce;
    property Body: TSlice read FBody;
    property FixedLength: Int64 read FFixedLen;
    property Chunked: Boolean read FChunked;
    property BodyStarted: Boolean read FBodyStarted;
    { NOT YET. Set this and return True and the handler has not answered: the
      dispatcher does not serialise, and the protocol parks the connection until
      the reactor is given the answer through TReactor.ResolveParked.

      The handler must NOT also set a body - the answer is the resume's status
      and body, and a response with bytes already in it would be a half-send.
      See docs/features/Cache_Fill/ParkAwait_v1.SPEC.md. }
    property Await: Boolean read FAwait write FAwait;
  end;

{ CR/LF in a name or value is response splitting. Exposed for tests. }
{ RFC 7231 IMF-fixdate, always GMT, locale-independent. Exported because the
  reactor has its own serialisers (BuildResponse, ServeFromFile); a second copy of
  the date formatting is a second thing to get wrong. }
var
  { One-entry cache for the Date header: the last second seen and its formatted
    text. See HttpDateNow for why this exists and what it is not claimed to be. }
  GDateSec: Int64 = -1;
  GDateCached: Boolean = False;
  GDateText: string = '';

function HttpDateNow: string;

function HeaderTextIsSafe(const AText: string): Boolean;

{ Chunk framing WITHOUT any TResponse state.

  The write path drains one connection at a time but the TResponse instance is
  per-parse scratch shared across requests, so a drain that asked the response
  "am I chunked" would read state from whichever request ran last. These take the
  decision as a parameter instead. }
function EncodeChunkWire(ADest: PByte; ACapacity: PtrUInt;
  const AData: PByte; ALen: PtrUInt): PtrUInt;
function EncodeLastChunkWire(ADest: PByte; ACapacity: PtrUInt): PtrUInt;

implementation

function HeaderTextIsSafe(const AText: string): Boolean;
var
  I: Integer;
begin
  for I := 1 to Length(AText) do
    if (AText[I] = #13) or (AText[I] = #10) or (AText[I] = #0) then
      Exit(False);
  Result := True;
end;

function TArenaBackedSlice(AArena: PArena; const AText: string): TSlice;
var
  P: PByte;
begin
  if Length(AText) = 0 then
    Exit(SliceEmpty);
  P := AArena^.Alloc(PtrUInt(Length(AText)));
  Move(AText[1], P^, Length(AText));
  Result.P := P;
  Result.Len := PtrUInt(Length(AText));
end;

procedure TResponse.AdoptParsed(AStorage: PHeader; AHeaderCount: Integer;
  AStatus: Word; const ABody: TSlice);
begin
  { No arena, no copy: the slices in AStorage already point into the caller's
    buffer. FBodyOwned stays False so ReleaseBody does not free memory this
    record never allocated. }
  FHeaders := AStorage;
  FHeaderCap := AHeaderCount;
  FHeaderCount := AHeaderCount;
  FArena := nil;
  FStatus := AStatus;
  FMode := bmFixed;
  FFixedLen := ABody.Len;
  FBody := ABody;
  FBodyOwned := False;
  FBodyStarted := True;
  FChunked := False;
end;

procedure TResponse.AdoptOwnedBody(AStorage: PHeader; AHeaderCount: Integer;
  AStatus: Word; ABody: PByte; ABodyLen: PtrUInt);
begin
  { Release anything already held: this method transfers ownership, and the
    previous body - if any - was allocated by GetMem for the same reason. }
  ReleaseBody;
  FHeaders := AStorage;
  FHeaderCap := AHeaderCount;
  FHeaderCount := AHeaderCount;
  FArena := nil;
  FStatus := AStatus;
  FMode := bmFixed;
  FFixedLen := ABodyLen;
  FBody := SliceOf(ABody, ABodyLen);
  { TRUE is the whole point: this record owns the buffer and ReleaseBody frees
    it. Without it the buffer leaks; with a borrowed slice instead of this the
    body dangles. }
  FBodyOwned := True;
  FBodyStarted := True;
  FChunked := False;
end;

procedure TResponse.Init(AStorage: PHeader; ACapacity: Integer; AArena: PArena;
  AStatus: Word);
begin
  FHeaders := AStorage;
  FHeaderCap := ACapacity;
  FHeaderCount := 0;
  FArena := AArena;
  FStatus := AStatus;
  FMode := bmEmpty;
  FFixedLen := -1;
  FProduce := nil;
  FBody := SliceEmpty;
  { FBodyOwned MUST be reset here, or a response record whose storage was never
    zeroed (a stack local, or a record reused without ReleaseBody) starts out
    claiming to own a heap body. ReleaseBody then frees whatever FBody happens
    to point at - arena memory it does not own - and the crash lands in the
    allocator, nowhere near the cause. Found by TestHttpRespond, whose local
    TResponse records are uninitialised stack. }
  FBodyOwned := False;
  FBodyStarted := False;
  FChunked := False;
  { A REUSED RECORD MUST NOT CARRY A PREVIOUS REQUEST'S AWAIT into the next
    one: the one dispatcher's FResp is re-Init'd per request, so an await left
    set would park an ordinary route forever. }
  FAwait := False;
end;

function TResponse.HeaderBytes: Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to FHeaderCount - 1 do
    Inc(Result, Integer(FHeaders[I].Name.Len) + Integer(FHeaders[I].Value.Len) + 4);
end;

procedure TResponse.SetHeader(const AName, AValue: string);
begin
  DeleteHeader(AName);
  AppendHeader(AName, AValue);
end;

procedure TResponse.AppendHeader(const AName, AValue: string);
begin
  if FBodyStarted then
    raise Exception.Create(
      'TResponse: cannot set a header after the body has started - HTTP has no ' +
      'way to express it');
  if (AName = '') then
    raise EArgumentException.Create('TResponse: empty header name');
  if not HeaderTextIsSafe(AName) then
    raise EArgumentException.CreateFmt(
      'TResponse: header name contains CR/LF/NUL: %s', [AName]);
  if not HeaderTextIsSafe(AValue) then
    raise EArgumentException.CreateFmt(
      'TResponse: header value for %s contains CR/LF/NUL', [AName]);
  if FHeaderCount >= FHeaderCap then
    raise Exception.CreateFmt(
      'TResponse: too many headers (%d)', [FHeaderCount]);
  if HeaderBytes + Length(AName) + Length(AValue) + 4 > MaxHeaderBytes then
    raise Exception.Create('TResponse: header block over the byte cap');

  FHeaders[FHeaderCount].Name := TArenaBackedSlice(FArena, AName);
  FHeaders[FHeaderCount].Value := TArenaBackedSlice(FArena, AValue);
  Inc(FHeaderCount);
end;

procedure TResponse.DeleteHeader(const AName: string);
var
  I, J, Kept: Integer;
begin
  Kept := 0;
  for I := 0 to FHeaderCount - 1 do
    if not SliceEqNoCase(FHeaders[I].Name, AName) then
    begin
      if Kept <> I then
        FHeaders[Kept] := FHeaders[I];
      Inc(Kept);
    end;
  for J := Kept to FHeaderCount - 1 do
    FHeaders[J].Name := SliceEmpty;
  FHeaderCount := Kept;
end;

function TResponse.GetHeader(const AName: string): TSlice;
var
  I: Integer;
begin
  Result := SliceEmpty;
  for I := 0 to FHeaderCount - 1 do
    if SliceEqNoCase(FHeaders[I].Name, AName) then
      Exit(FHeaders[I].Value);
end;

function TResponse.HasHeader(const AName: string): Boolean;
begin
  Result := not SliceIsEmpty(GetHeader(AName));
end;

procedure TResponse.BeginBody(AStreaming: Boolean; const ALength: TBodyLength);
var
  Sz: Int64;
begin
  FBodyStarted := True;
  if not AStreaming then
  begin
    FMode := bmEmpty;
    FChunked := False;
    Exit;
  end;
  { A streaming producer that KNOWS its size is not streamed on the wire: it gets
    Content-Length and no chunk framing at all. That keeps every fast path we
    measured, and only genuinely unbounded producers pay for chunking. }
  if Assigned(ALength) and ALength(Sz) and (Sz >= 0) then
  begin
    FMode := bmFixed;
    FFixedLen := Sz;
    FChunked := False;
    Exit;
  end;
  FMode := bmStreaming;
  FFixedLen := -1;
  FChunked := True;
end;

procedure TResponse.BeginBodyFixed(ASize: Int64);
begin
  FBodyStarted := True;
  FMode := bmFixed;
  FFixedLen := ASize;
  FChunked := False;
end;

procedure TResponse.SetBodyText(const AText: string);
var
  P: PByte;
begin
  FBodyStarted := True;
  { A RESPONSE HAS ONE BODY: release whatever this record owned before setting a
    new one. Without this, a heap body (over the arena) followed by an ARENA
    body left FBodyOwned True pointing at arena memory, and the next ReleaseBody
    FreeMem'd the arena - access violation in the allocator, nowhere near the
    cause. Reproduced: SetBodyText(200 KiB) then SetBodyText('small') then
    ReleaseBody segfaulted. }
  ReleaseBody;
  { The arena is sized for HEADERS, not bodies. A body that does not fit is
    copied to the heap rather than raising: a handler setting a 64 KiB body is
    legitimate, and raising here escaped the reactor loop and killed the whole
    process for every connection. The arena keeps the fast path for small
    bodies; anything larger costs one GetMem, which is the correct trade - a
    body that large is dominated by the copy anyway. }
  if Length(AText) = 0 then
    FBody := SliceEmpty
  else if PtrUInt(Length(AText)) <= FArena^.Capacity - FArena^.Used then
    FBody := TArenaBackedSlice(FArena, AText)
  else
  begin
    GetMem(P, Length(AText));
    Move(AText[1], P^, Length(AText));
    FBody.P := P;
    FBody.Len := PtrUInt(Length(AText));
    FBodyOwned := True;
  end;
  { ReleaseBody above already cleared it; this states the intent for the arena
    path explicitly. }
  if FBody.P = nil then
    FBodyOwned := False;
  FMode := bmFixed;
  FFixedLen := Int64(FBody.Len);
  FChunked := False;
end;

procedure TResponse.SetBodyView(AData: PByte; ALen: PtrUInt);
begin
  FBodyStarted := True;
  { A response has ONE body: release anything this record owned before taking a
    borrowed one, or the heap block it owned leaks. An arena-backed body needs
    nothing (ReleaseBody is a no-op for it). }
  ReleaseBody;
  if (AData = nil) or (ALen = 0) then
    FBody := SliceEmpty
  else
    FBody := SliceOf(AData, ALen);
  { NOT OWNED: the caller's memory. ReleaseBody must leave it alone. }
  FBodyOwned := False;
  FMode := bmFixed;
  FFixedLen := Int64(FBody.Len);
  FChunked := False;
end;

{ Release a heap-backed body. Safe to call on an arena-backed one, which is the
  common case and must stay free. }
procedure TResponse.ReleaseBody;
begin
  if FBodyOwned then
  begin
    if FBody.P <> nil then
      FreeMem(FBody.P);
    FBody := SliceEmpty;
    FBodyOwned := False;
  end;
end;

procedure TResponse.Pipe(const AProduce: TBodyProduce;
  const ALength: TBodyLength);
begin
  FProduce := AProduce;
  BeginBody(True, ALength);
end;

procedure TResponse.BeginBodyEmpty;
begin
  FBodyStarted := True;
  FMode := bmEmpty;
  FFixedLen := 0;
  FChunked := False;
end;

{ An RFC 7231 IMF-fixdate, e.g. "Tue, 09 Dec 2026 03:50:56 GMT".

  Hand-formatted, NOT FormatDateTime: the RTL formatter is LOCALE-DEPENDENT, so
  on a non-English locale it would emit month or day names no HTTP parser
  accepts. HTTP dates are a wire format, not a presentation choice.

  Always GMT, per the RFC - never local time. }
function HttpDateNow: string;
const
  DayNames: array[1..7] of string =
    ('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat');
  MonthNames: array[1..12] of string =
    ('Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
     'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec');
var
  Y, M, D: Word;
  H, Mi, S, Ms: Word;
  Dow: Integer;
  Sec: Int64;
  NowU: TDateTime;
begin
  { CACHED PER SECOND, and this is a measured fix rather than a guess.

    The formatter below is a varargs RTL call plus three Decode* passes, run for
    EVERY response. But an HTTP date has one-second granularity, so at 100k rps
    the same string is rebuilt ~100,000 times a second to produce 1,000 distinct
    values. Removing the work entirely is not possible (the header is required),
    but repeating it is pure waste.

    Measured: adding Date generation cost ~21% of throughput (108k -> 85k rps,
    interleaved A/B on this machine). Caching by the integer second is the
    cheapest correct fix - one comparison on the hot path instead of a varargs
    format.

    Thread safety: the reactor is one thread per process, and a cluster worker
    is one thread. Two threads sharing this would merely recompute the same
    string, which is harmless - the worst case is duplicate work, never a wrong
    value, because both would store a string for the second they just read.
    Deliberately NOT justified as "the reactor is single-threaded"; it is stated
    so a future multi-threaded reactor knows what it inherits. }
  { ONE clock read. This was calling NowUTC four times - three Decode* passes
    and the day-of-week each fetched the clock again, so a cache miss on a
    boundary second could even mix two different instants into one header (a
    date whose second and day disagree). One read removes both the syscall
    redundancy and that inconsistency. }
  NowU := NowUTC;
  Sec := Int64(Trunc(NowU * 86400));
  if GDateCached and (Sec = GDateSec) then
    Exit(GDateText);
  GDateSec := Sec;
  GDateText := '';
  { NowUTC, NOT Now. `Now` returns LOCAL time, so on this machine (EST, UTC-5)
    labelling it "GMT" produced a header five hours wrong - verified against
    `date -u` before and after. HTTP dates are always GMT; the value and the
    label have to agree. }
  DecodeDate(NowU, Y, M, D);
  DecodeTime(NowU, H, Mi, S, Ms);
  { DayOfWeek: 1 = Sunday. Derived from the UTC instant for the same reason. }
  Dow := DayOfWeek(NowU);
  GDateText := Format('%s, %.2d %s %.4d %.2d:%.2d:%.2d GMT',
    [DayNames[Dow], D, MonthNames[M], Y, H, Mi, S]);
  GDateCached := True;
  Result := GDateText;
end;

function TResponse.WriteHead(ADest: PByte; ACapacity: PtrUInt): PtrUInt;
var
  Head: AnsiString;
  I: Integer;
  N: PtrUInt;
  HasDate: Boolean;
begin
  Head := 'HTTP/1.1 ' + IntToStr(FStatus) + ' ' + ReasonPhrase(FStatus) + #13#10;
  HasDate := False;
  for I := 0 to FHeaderCount - 1 do
  begin
    if SliceEqNoCase(FHeaders[I].Name, 'date') then
      HasDate := True;
    Head := Head + SliceText(FHeaders[I].Name) + ': ' +
      SliceText(FHeaders[I].Value) + #13#10;
  end;
  { RFC 7231 7.1.1.2: a server SHOULD send Date on every response. Emitted here
    rather than set as a header so a response the app built cannot forget it -
    and skipped when the app set one explicitly, since two Date headers is worse
    than none. }
  if not HasDate then
    Head := Head + 'Date: ' + HttpDateNow + #13#10;
  if FMode = bmFixed then
    Head := Head + 'Content-Length: ' + IntToStr(FFixedLen) + #13#10
  else if FMode = bmStreaming then
    Head := Head + 'Transfer-Encoding: chunked'#13#10;
  Head := Head + #13#10;

  N := PtrUInt(Length(Head));
  if N > ACapacity then
    Exit(0);
  Move(Head[1], ADest^, N);
  Result := N;
end;

function HexDigits(AValue: PtrUInt): AnsiString;
const
  Digits: array[0..15] of AnsiChar = '0123456789abcdef';
begin
  Result := '';
  if AValue = 0 then
    Exit('0');
  while AValue > 0 do
  begin
    Result := Digits[AValue and 15] + Result;
    AValue := AValue shr 4;
  end;
end;

function EncodeChunkWire(ADest: PByte; ACapacity: PtrUInt;
  const AData: PByte; ALen: PtrUInt): PtrUInt;
var
  Prefix: AnsiString;
  Need: PtrUInt;
begin
  Prefix := HexDigits(ALen) + #13#10;
  Need := PtrUInt(Length(Prefix)) + ALen + 2;
  if Need > ACapacity then
    Exit(0);
  Move(Prefix[1], ADest^, Length(Prefix));
  if ALen > 0 then
    Move(AData^, (ADest + Length(Prefix))^, ALen);
  Move(#13#10, (ADest + Length(Prefix) + ALen)^, 2);
  Result := Need;
end;

function EncodeLastChunkWire(ADest: PByte; ACapacity: PtrUInt): PtrUInt;
const
  Last: array[0..4] of AnsiChar = '0'#13#10#13#10;
begin
  if ACapacity < 5 then
    Exit(0);
  Move(Last[0], ADest^, 5);
  Result := 5;
end;

function TResponse.EncodeChunk(ADest: PByte; ACapacity: PtrUInt;
  const AData: PByte; ALen: PtrUInt): PtrUInt;
var
  Prefix: AnsiString;
  Need: PtrUInt;
begin
  if not FChunked then
    Exit(PtrUInt(-1));
  Prefix := HexDigits(ALen) + #13#10;
  Need := PtrUInt(Length(Prefix)) + ALen + 2;
  if Need > ACapacity then
    Exit(0);
  Move(Prefix[1], ADest^, Length(Prefix));
  if ALen > 0 then
    Move(AData^, (ADest + Length(Prefix))^, ALen);
  Move(#13#10, (ADest + Length(Prefix) + ALen)^, 2);
  Result := Need;
end;

function TResponse.EncodeLastChunk(ADest: PByte; ACapacity: PtrUInt): PtrUInt;
const
  Last: array[0..4] of AnsiChar = '0'#13#10#13#10;
begin
  if not FChunked then
    Exit(0);
  if ACapacity < 5 then
    Exit(0);
  Move(Last[0], ADest^, 5);
  Result := 5;
end;

end.
