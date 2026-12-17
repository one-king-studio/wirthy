unit Wirthy.HttpParser.Test;
{ Happy-path tests for the HTTP/1.1 request parser.

  Every request here is a real byte sequence. The parser returns slices into the
  caller's buffer, so each test keeps its AnsiString alive for the duration and
  asserts against slices - never against copied strings.

  The adversarial suite lives in TestHttpParserAdversarial: the security surface
  is large enough to deserve its own unit, and keeping it separate means a
  happy-path regression is never confused with a rejection regression. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpParser;

type
  THttpParserTest = class(TTestCase)
  private
    FStore: array[0..31] of THeader;
    FReq: TRequest;
    function Parse(const ARaw: AnsiString): TParseResult;
    function ParseWith(const ARaw: AnsiString;
      const ALimits: TParseLimits): TParseResult;
  published
    procedure ParsesMinimalGet;
    procedure ParsesTargetIntoPathAndQuery;
    procedure ParsesTargetWithoutQuery;
    procedure ParsesHttp10;
    procedure ParsesHttp11;
    procedure ParsesHeadersIntoTheStore;
    procedure ParsesHeaderValueTrimmedOfWhitespace;
    procedure ParsesPostWithContentLengthBody;
    procedure PostWithoutContentLengthHasNoBody;
    procedure Http11DefaultsToKeepAlive;
    procedure Http11ExplicitKeepAliveStaysOpen;
    procedure ConnectionCloseDisablesKeepAlive;
    procedure Http10DefaultsToClose;
    procedure Http10KeepAliveKeepsOpen;
    procedure ConsumedIsExactlyOneRequest;
    procedure PipelinedSecondRequestAdvancesByConsumed;
    procedure ByteAtATimeIsIncompleteUntilTheEnd;
    procedure EmptyBufferIsIncomplete;
    procedure RequestLineOnlyIsIncomplete;
    procedure HeadersWithoutBodyTerminatorIsIncomplete;
    procedure PartialBodyIsIncomplete;
    procedure UnknownMethodParsesAsUnknown;
    procedure MissingHostIs400;
    procedure DuplicateHostIs400;
    procedure Http10DoesNotRequireHost;
    { RFC 10008: QUERY is a recognised method, not mUnknown. An unrecognised
      method is ACCEPTED by the parser but cannot be routed and can never
      appear in an Allow set - which would make QUERY second-class. }
    procedure QueryMethodIsRecognised;
    { QUERY carries an ENCLOSED body. Framing it like POST is the whole point of
      the method: the request content describes how to process the target. }
    procedure QueryCarriesAnEnclosedBody;
    { A QUERY with no body is legal - an empty query is still a query - and must
      not be rejected as malformed. }
    procedure QueryWithoutABodyIsAccepted;
    { ---- client direction (SPEC Amendment 1) ---- }
    { A request serialises to a request line, headers and a framed body, and
      round-trips through the server parser - which is the only way to prove the
      two directions agree. }
    procedure SerializesARequestThatTheServerCanParse;
    { A body gets a Content-Length; an empty body gets NONE. A GET with
      "Content-Length: 0" is legal but noise, and some servers read it as a
      signal that a body follows. }
    procedure SerializeOmitsContentLengthForAnEmptyBody;
    { CR/LF in a header is request splitting: the client attacks whoever it is
      talking to. Refused on the way OUT, not just the way in. }
    procedure SerializeRefusesAHeaderWithCRLF;
    { A response parses into a status, headers and a body. }
    procedure ParsesASimpleResponse;
    { 204 and 304 carry NO body whatever the headers say. A client that waits for
      a Content-Length here reads the next response's status line as this body
      and desynchronises the connection permanently. }
    procedure ANoContentResponseHasNoBody;
    procedure ANotModifiedResponseHasNoBody;
    { An incomplete response is poIncomplete, not a rejection: the client reads
      more. }
    procedure AnIncompleteResponseAsksForMore;
    { A duplicate Content-Length from a hostile server is refused rather than
      resolved - two parsers can disagree about which wins. }
    procedure DuplicateContentLengthIsRefused;
    { A status code that is not three digits is refused: "20" does not mean 20. }
    procedure ANonThreeDigitStatusIsRefused;
    { ---- chunked decode ---- }
    { Two chunks and the terminator decode to their concatenation. }
    procedure ChunkedDecodesToTheConcatenation;
    { A chunk header split across reads is INCOMPLETE, not malformed: this is
      the case that happens constantly on a real socket. }
    procedure AChunkSplitAcrossReadsIsIncomplete;
    { A non-hex chunk size is refused rather than guessed at. }
    procedure ANonHexChunkSizeIsMalformed;
    { A missing CRLF after the chunk data is refused. }
    procedure AMissingCRLFAfterChunkDataIsMalformed;
    { A chunk extension is skipped, not refused: real servers send them. }
    procedure AChunkExtensionIsSkipped;
    { A chunked RESPONSE decodes through ParseResponse, not just through the
      decoder directly - the wiring is what this asserts. Without it a chunked
      body would be treated as close-delimited and the caller would hang. }
    procedure AChunkedResponseIsDecoded;
  end;

implementation

function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result.P := PByte(PAnsiChar(S));
  Result.Len := PtrUInt(Length(S));
end;

function THttpParserTest.Parse(const ARaw: AnsiString): TParseResult;
begin
  Result := ParseWith(ARaw, DefaultParseLimits);
end;

function THttpParserTest.ParseWith(const ARaw: AnsiString;
  const ALimits: TParseLimits): TParseResult;
begin
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(FReq, SizeOf(FReq), 0);
  Result := ParseRequest(ViewOf(ARaw), ALimits, @FStore[0], Length(FStore), FReq);
end;

procedure THttpParserTest.ParsesMinimalGet;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('verb', Ord(mGet), Ord(FReq.Verb));
  AssertTrue('path', SliceEq(FReq.Path, '/'));
  AssertEquals('major', 1, FReq.VersionMajor);
  AssertEquals('minor', 1, FReq.VersionMinor);
  { Host counts: an HTTP/1.1 request MUST carry one, so "no headers" is
    impossible for a conformant request. }
  AssertEquals('only Host', 1, FReq.HeaderCount);
  AssertTrue('no body', SliceIsEmpty(FReq.Body));
end;

procedure THttpParserTest.ParsesTargetIntoPathAndQuery;
var
  Res: TParseResult;
begin
  Res := Parse('GET /users/42?page=2&sort=asc HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('path', SliceEq(FReq.Path, '/users/42'));
  AssertTrue('query', SliceEq(FReq.QueryString, 'page=2&sort=asc'));
  AssertTrue('target keeps the whole thing', SliceEq(FReq.Target, '/users/42?page=2&sort=asc'));
end;

procedure THttpParserTest.ParsesTargetWithoutQuery;
var
  Res: TParseResult;
begin
  Res := Parse('GET /a/b HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('path', SliceEq(FReq.Path, '/a/b'));
  AssertTrue('query is empty', SliceIsEmpty(FReq.QueryString));
end;

procedure THttpParserTest.ParsesHttp10;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.0'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('major', 1, FReq.VersionMajor);
  AssertEquals('minor', 0, FReq.VersionMinor);
end;

procedure THttpParserTest.ParsesHttp11;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('minor', 1, FReq.VersionMinor);
end;

procedure THttpParserTest.ParsesHeadersIntoTheStore;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.1'#13#10 +
    'Host: example.com'#13#10 +
    'Accept: */*'#13#10 +
    'User-Agent: test'#13#10 +
    #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('three headers', 3, FReq.HeaderCount);
  AssertTrue('host lookup', SliceEq(RequestHeader(FReq, 'host'), 'example.com'));
  AssertTrue('mixed case lookup', SliceEq(RequestHeader(FReq, 'USER-AGENT'), 'test'));
  AssertTrue('accept', SliceEq(RequestHeader(FReq, 'Accept'), '*/*'));
end;

procedure THttpParserTest.ParsesHeaderValueTrimmedOfWhitespace;
var
  Res: TParseResult;
begin
  { OWS around the value is not part of it (RFC 9110). }
  Res := Parse('GET / HTTP/1.1'#13#10 +
    'Host:   spaced.example   '#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('value is trimmed',
    SliceEq(RequestHeader(FReq, 'host'), 'spaced.example'));
end;

procedure THttpParserTest.ParsesPostWithContentLengthBody;
var
  Res: TParseResult;
begin
  Res := Parse('POST /submit HTTP/1.1'#13#10 +
    'Host: x'#13#10 +
    'Content-Length: 11'#13#10 +
    #13#10 +
    'hello world');
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('verb', Ord(mPost), Ord(FReq.Verb));
  AssertEquals('body length', PtrUInt(11), FReq.Body.Len);
  AssertTrue('body content', SliceEq(FReq.Body, 'hello world'));
end;

procedure THttpParserTest.PostWithoutContentLengthHasNoBody;
var
  Res: TParseResult;
begin
  Res := Parse('POST /empty HTTP/1.1'#13#10 + 'Host: x'#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('no body without a length', SliceIsEmpty(FReq.Body));
end;

procedure THttpParserTest.Http11ExplicitKeepAliveStaysOpen;
var
  Res: TParseResult;
begin
  { The load generator sends exactly this. Without this test the reactor's
    keep-alive path was never covered by an explicit header - only by the 1.1
    DEFAULT - which is how a tri-state bug hid. }
  Res := Parse('GET / HTTP/1.1'#13#10 + 'Host: x'#13#10 +
    'Connection: keep-alive'#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('explicit keep-alive on 1.1 stays open', FReq.KeepAlive);
end;

procedure THttpParserTest.Http11DefaultsToKeepAlive;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.1'#13#10 + 'Host: x'#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('1.1 defaults to persistent', FReq.KeepAlive);
end;

procedure THttpParserTest.ConnectionCloseDisablesKeepAlive;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.1'#13#10 + 'Host: t'#13#10 +
    'Connection: close'#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertFalse('explicit close wins', FReq.KeepAlive);
end;

procedure THttpParserTest.Http10DefaultsToClose;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.0'#13#10 + 'Host: x'#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertFalse('1.0 defaults to close', FReq.KeepAlive);
end;

procedure THttpParserTest.Http10KeepAliveKeepsOpen;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.0'#13#10 + 'Connection: keep-alive'#13#10 + #13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('explicit keep-alive opens it', FReq.KeepAlive);
end;

procedure THttpParserTest.ConsumedIsExactlyOneRequest;
var
  Res: TParseResult;
  Raw: AnsiString;
begin
  Raw := 'GET /one HTTP/1.1'#13#10 + 'Host: x'#13#10 + #13#10;
  Res := Parse(Raw);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('consumed the whole request', PtrUInt(Length(Raw)), Res.Consumed);
end;

procedure THttpParserTest.PipelinedSecondRequestAdvancesByConsumed;
var
  Res: TParseResult;
  Raw: AnsiString;
  First, Second: PtrUInt;
begin
  { Both requests carry a Host: an HTTP/1.1 request without one is not
    conformant, and the parser now says so. }
  Raw := 'GET /one HTTP/1.1'#13#10 + 'Host: t'#13#10 + #13#10 +
         'GET /two HTTP/1.1'#13#10 + 'Host: t'#13#10 + #13#10;

  Res := Parse(Raw);
  AssertEquals('first accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('first path', SliceEq(FReq.Path, '/one'));
  First := Res.Consumed;

  { Re-parse from First, exactly as the reactor does. }
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(FReq, SizeOf(FReq), 0);
  Res := ParseRequest(SliceOf(PByte(PAnsiChar(Raw)) + First,
    PtrUInt(Length(Raw)) - First), DefaultParseLimits, @FStore[0], Length(FStore), FReq);
  AssertEquals('second accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertTrue('second path', SliceEq(FReq.Path, '/two'));
  Second := Res.Consumed;

  AssertTrue('the two consumes do not overlap', First > 0);
  AssertEquals('together they consume the buffer', PtrUInt(Length(Raw)), First + Second);
end;

procedure THttpParserTest.ByteAtATimeIsIncompleteUntilTheEnd;
var
  Full: AnsiString;
  Partial: AnsiString;
  Res: TParseResult;
  I: Integer;
begin
  { The resumability property: feeding a prefix yields poIncomplete, never
    poRejected, and the final byte completes it. }
  Full := 'GET /resume HTTP/1.1'#13#10 + 'Host: x'#13#10 + #13#10;
  Partial := '';
  for I := 1 to Length(Full) - 1 do
  begin
    Partial := Partial + Full[I];
    Res := Parse(Partial);
    AssertEquals('prefix of length ' + IntToStr(I) + ' is incomplete',
      Ord(poIncomplete), Ord(Res.Outcome));
  end;

  Partial := Partial + Full[Length(Full)];
  Res := Parse(Partial);
  AssertEquals('the full request is accepted', Ord(poAccepted), Ord(Res.Outcome));
end;

procedure THttpParserTest.EmptyBufferIsIncomplete;
var
  Res: TParseResult;
begin
  Res := Parse('');
  AssertEquals('nothing yet', Ord(poIncomplete), Ord(Res.Outcome));
end;

procedure THttpParserTest.RequestLineOnlyIsIncomplete;
var
  Res: TParseResult;
begin
  { No empty line yet, so the header section has not ended. }
  Res := Parse('GET / HTTP/1.1'#13#10);
  AssertEquals('needs the empty line', Ord(poIncomplete), Ord(Res.Outcome));
end;

procedure THttpParserTest.HeadersWithoutBodyTerminatorIsIncomplete;
var
  Res: TParseResult;
begin
  Res := Parse('GET / HTTP/1.1'#13#10 + 'Host: x'#13#10);
  AssertEquals('one CRLF is not the end', Ord(poIncomplete), Ord(Res.Outcome));
end;

procedure THttpParserTest.PartialBodyIsIncomplete;
var
  Res: TParseResult;
begin
  Res := Parse('POST /x HTTP/1.1'#13#10 +
    'Content-Length: 10'#13#10 + #13#10 + 'short');
  AssertEquals('body short by 5', Ord(poIncomplete), Ord(Res.Outcome));
end;

procedure THttpParserTest.UnknownMethodParsesAsUnknown;
var
  Res: TParseResult;
begin
  { An extension method is a valid token, so the SYNTAX parses; whether to serve
    it is policy. The parser records mUnknown and the request is still
    well-formed. (Rejection policy is asserted in the adversarial suite.) }
  Res := Parse('PURGE /cache HTTP/1.1'#13#10 + 'Host: t'#13#10 + #13#10);
  AssertEquals('a token method parses', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('verb is unknown', Ord(mUnknown), Ord(FReq.Verb));
  AssertTrue('raw method preserved', SliceEq(FReq.RawMethod, 'PURGE'));
end;

procedure THttpParserTest.MissingHostIs400;
var
  Res: TParseResult;
begin
  { RFC 7230 5.4: an HTTP/1.1 request MUST contain a Host. Before this check the
    parser accepted any 1.1 request with no Host at all, which no conformant
    client sends and which leaves the server unable to tell a virtual host
    apart. }
  Res := Parse('GET / HTTP/1.1'#13#10#13#10);
  AssertEquals('status', Ord(Status400BadRequest), Ord(Res.Status));
  AssertEquals('rejected', Ord(poRejected), Ord(Res.Outcome));
end;

procedure THttpParserTest.DuplicateHostIs400;
var
  Res: TParseResult;
begin
  { Two Host headers is a request-smuggling-adjacent ambiguity: which one did the
    route see? Refuse rather than pick. }
  Res := Parse('GET / HTTP/1.1'#13#10 + 'Host: a'#13#10 + 'Host: b'#13#10 + #13#10);
  AssertEquals('status', Ord(Status400BadRequest), Ord(Res.Status));
end;

procedure THttpParserTest.Http10DoesNotRequireHost;
var
  Res: TParseResult;
begin
  { Host became mandatory in 1.1. A 1.0 client is not required to send one, and
    rejecting it would break old clients for no benefit. }
  Res := Parse('GET / HTTP/1.0'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
end;

procedure THttpParserTest.QueryMethodIsRecognised;
var
  Res: TParseResult;
begin
  Res := Parse('QUERY /search HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  { mQuery, not mUnknown. An unknown method is still ACCEPTED, so a test that
    only checked the outcome would pass while QUERY stayed unroutable. }
  AssertEquals('the verb is QUERY', Ord(mQuery), Ord(FReq.Verb));
  AssertEquals('and it round-trips to its wire name', 'QUERY', VerbName(FReq.Verb));
end;

procedure THttpParserTest.QueryCarriesAnEnclosedBody;
var
  Res: TParseResult;
  Body: AnsiString;
begin
  Res := Parse('QUERY /search HTTP/1.1'#13#10'Host: t'#13#10
    + 'Content-Length: 11'#13#10#13#10'{"q":"foo"}');
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('the verb is QUERY', Ord(mQuery), Ord(FReq.Verb));
  { The enclosed body is the whole reason the method exists - a query too large
    or too structured to put in a URI. }
  AssertEquals('the body length', 11, Integer(FReq.Body.Len));
  SetString(Body, PAnsiChar(FReq.Body.P), FReq.Body.Len);
  AssertEquals('and its content', '{"q":"foo"}', Body);
end;

procedure THttpParserTest.QueryWithoutABodyIsAccepted;
var
  Res: TParseResult;
begin
  { QUERY is not REQUIRED to carry a body; an empty query is still a query. }
  Res := Parse('QUERY /search HTTP/1.1'#13#10'Host: t'#13#10#13#10);
  AssertEquals('accepted', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('the verb is QUERY', Ord(mQuery), Ord(FReq.Verb));
  AssertEquals('and there is no body', 0, Integer(FReq.Body.Len));
end;

procedure THttpParserTest.SerializesARequestThatTheServerCanParse;
var
  FStore: array[0..15] of THeader;
  Req: TRequest;
  Buf: array[0..1023] of Byte;
  N: PtrUInt;
  Res: TParseResult;
  Body: AnsiString;
begin
  FillChar(Req, SizeOf(Req), 0);
  Body := '{"q":1}';
  FStore[0].Name := SliceOf(PAnsiChar('Host'), 4);
  FStore[0].Value := SliceOf(PAnsiChar('example.com'), 11);
  Req.Verb := mPost;
  Req.Headers := @FStore[0];
  Req.HeaderCount := 1;
  Req.Body := SliceOf(PAnsiChar(Body), PtrUInt(Length(Body)));

  N := SerializeRequest(Req, SliceOf(PAnsiChar('/search'), 7), @Buf[0], SizeOf(Buf));
  AssertTrue('the request was written', N > 0);
  { 7, not 8: the body is seven characters. The assertion first said 8 and
    failed, which was the TEST being wrong rather than the code - worth
    checking the arithmetic before changing the implementation to match.
    (The literal is not quoted here: a brace inside a brace comment opens a
    nested comment level, per fpc-gotchas.) }
  AssertTrue('it declares the body length',
    Pos('Content-Length: 7', string(AnsiString(PAnsiChar(@Buf[0])))) > 0);

  { ROUND TRIP through the SERVER parser. Serialising to something the server
    cannot parse would pass a string assertion and fail in production. }
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Req, SizeOf(Req), 0);
  Res := ParseRequest(SliceOf(@Buf[0], N), DefaultParseLimits, @FStore[0],
    Length(FStore), Req);
  AssertEquals('the server accepts what the client wrote',
    Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('the verb survived', Ord(mPost), Ord(Req.Verb));
  { 7, matching the Content-Length above: the same arithmetic applies to what
    comes back out. Asserting 8 here would have meant the round trip lost a
    byte, which is what the first run of this test was actually reporting. }
  AssertEquals('the body survived', 7, Integer(Req.Body.Len));
end;

procedure THttpParserTest.SerializeOmitsContentLengthForAnEmptyBody;
var
  Req: TRequest;
  Buf: array[0..1023] of Byte;
  N: PtrUInt;
  Written: AnsiString;
begin
  FillChar(Req, SizeOf(Req), 0);
  Req.Verb := mGet;
  N := SerializeRequest(Req, SliceOf(PAnsiChar('/x'), 2), @Buf[0], SizeOf(Buf));
  AssertTrue('written', N > 0);
  Written := AnsiString(PAnsiChar(@Buf[0]));
  AssertTrue('no Content-Length on an empty body',
    Pos('Content-Length', string(Written)) = 0);
end;

procedure THttpParserTest.SerializeRefusesAHeaderWithCRLF;
var
  FStore: array[0..3] of THeader;
  Req: TRequest;
  Buf: array[0..1023] of Byte;
begin
  FillChar(Req, SizeOf(Req), 0);
  FStore[0].Name := SliceOf(PAnsiChar('X-Evil'), 6);
  FStore[0].Value := SliceOf(PAnsiChar('a'#13#10'Injected: yes'), 19);
  Req.Verb := mGet;
  Req.Headers := @FStore[0];
  Req.HeaderCount := 1;
  { Zero bytes written, not a truncated request: emitting this would attack the
    server the client is talking to. }
  AssertEquals('refused', 0,
    Integer(SerializeRequest(Req, SliceOf(PAnsiChar('/'), 1), @Buf[0], SizeOf(Buf))));
end;

procedure THttpParserTest.ParsesASimpleResponse;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
  Body: AnsiString;
begin
  Raw := 'HTTP/1.1 200 OK'#13#10'Content-Length: 5'#13#10#13#10'hello';
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  AssertEquals('parsed', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('status', 200, Integer(Resp.Status));
  SetString(Body, PAnsiChar(Resp.Body.P), Resp.Body.Len);
  AssertEquals('body', 'hello', Body);
end;

procedure THttpParserTest.ANoContentResponseHasNoBody;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
begin
  { A 204 with a Content-Length header is malformed, but the STATUS wins: a
    client that waited for 5 bytes would eat the next response. }
  Raw := 'HTTP/1.1 204 No Content'#13#10'Content-Length: 5'#13#10#13#10;
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  AssertEquals('parsed', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('status', 204, Integer(Resp.Status));
  AssertEquals('and no body was claimed', 0, Integer(Resp.Body.Len));
end;

procedure THttpParserTest.ANotModifiedResponseHasNoBody;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
begin
  Raw := 'HTTP/1.1 304 Not Modified'#13#10#13#10;
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  AssertEquals('parsed', Ord(poAccepted), Ord(Res.Outcome));
  AssertEquals('no body', 0, Integer(Resp.Body.Len));
end;

procedure THttpParserTest.AnIncompleteResponseAsksForMore;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
begin
  Raw := 'HTTP/1.1 200 OK'#13#10'Content-Length: 10'#13#10#13#10'hel';
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  { NOT poRejected: a truncated read is normal on a socket. }
  AssertEquals('incomplete', Ord(poIncomplete), Ord(Res.Outcome));
end;

procedure THttpParserTest.DuplicateContentLengthIsRefused;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
begin
  Raw := 'HTTP/1.1 200 OK'#13#10'Content-Length: 5'#13#10'Content-Length: 6'#13#10#13#10'hello!';
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  { Two lengths, two parsers, two answers - the smuggling shape. Refused. }
  AssertEquals('rejected', Ord(poRejected), Ord(Res.Outcome));
end;

procedure THttpParserTest.ANonThreeDigitStatusIsRefused;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
begin
  Raw := 'HTTP/1.1 20 OK'#13#10#13#10;
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  AssertEquals('rejected', Ord(poRejected), Ord(Res.Outcome));
end;

procedure THttpParserTest.ChunkedDecodesToTheConcatenation;
var
  Raw: AnsiString;
  Dest: array[0..255] of Byte;
  Written, Consumed: PtrUInt;
  Got: AnsiString;
begin
  Raw := '5'#13#10'hello'#13#10'6'#13#10' world'#13#10'0'#13#10#13#10;
  AssertTrue('decoded',
    DecodeChunked(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))), @Dest[0],
      SizeOf(Dest), Written, Consumed) = crOk);
  SetString(Got, PAnsiChar(@Dest[0]), Written);
  AssertEquals('the chunks concatenate', 'hello world', Got);
  AssertEquals('and the whole input was consumed', Length(Raw), Integer(Consumed));
end;

procedure THttpParserTest.AChunkSplitAcrossReadsIsIncomplete;
var
  Raw: AnsiString;
  Dest: array[0..255] of Byte;
  Written, Consumed: PtrUInt;
begin
  { Size line cut off mid-digits: the commonest real case, and the one a
    decoder that assumed a whole header would misread as malformed. }
  Raw := '5'#13#10'hel';
  AssertTrue('incomplete',
    DecodeChunked(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))), @Dest[0],
      SizeOf(Dest), Written, Consumed) = crIncomplete);
  { AConsumed must be 0 on incomplete: the caller resends from the same point.
    Reporting a partial consumption would silently skip bytes. }
  AssertEquals('nothing consumed on incomplete', 0, Integer(Consumed));
end;

procedure THttpParserTest.ANonHexChunkSizeIsMalformed;
var
  Raw: AnsiString;
  Dest: array[0..255] of Byte;
  Written, Consumed: PtrUInt;
begin
  Raw := 'zz'#13#10'hello'#13#10'0'#13#10#13#10;
  AssertTrue('malformed',
    DecodeChunked(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))), @Dest[0],
      SizeOf(Dest), Written, Consumed) = crMalformed);
end;

procedure THttpParserTest.AMissingCRLFAfterChunkDataIsMalformed;
var
  Raw: AnsiString;
  Dest: array[0..255] of Byte;
  Written, Consumed: PtrUInt;
begin
  { Five bytes of data then no CRLF: the framing is broken. }
  Raw := '5'#13#10'helloXX0'#13#10#13#10;
  AssertTrue('malformed',
    DecodeChunked(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))), @Dest[0],
      SizeOf(Dest), Written, Consumed) = crMalformed);
end;

procedure THttpParserTest.AChunkExtensionIsSkipped;
var
  Raw: AnsiString;
  Dest: array[0..255] of Byte;
  Written, Consumed: PtrUInt;
  Got: AnsiString;
begin
  { "5;name=value" - the extension is advisory and must not be interpreted. }
  Raw := '5;ext=1'#13#10'hello'#13#10'0'#13#10#13#10;
  AssertTrue('decoded',
    DecodeChunked(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))), @Dest[0],
      SizeOf(Dest), Written, Consumed) = crOk);
  SetString(Got, PAnsiChar(@Dest[0]), Written);
  AssertEquals('the data is unaffected by the extension', 'hello', Got);
end;

procedure THttpParserTest.AChunkedResponseIsDecoded;
var
  FStore: array[0..15] of THeader;
  Resp: TResponse;
  Raw: AnsiString;
  Res: TParseResult;
  Body: AnsiString;
begin
  Raw := 'HTTP/1.1 200 OK'#13#10'Transfer-Encoding: chunked'#13#10#13#10
    + '5'#13#10'hello'#13#10'6'#13#10' world'#13#10'0'#13#10#13#10;
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(Resp, SizeOf(Resp), 0);
  Res := ParseResponse(SliceOf(PAnsiChar(Raw), PtrUInt(Length(Raw))),
    DefaultClientParseLimits, @FStore[0], Length(FStore), Resp);
  try
    AssertEquals('parsed', Ord(poAccepted), Ord(Res.Outcome));
    SetString(Body, PAnsiChar(Resp.Body.P), Resp.Body.Len);
    { The DECODED payload, not the chunk framing. Getting raw framing bytes here
      is the bug this test exists to catch. }
    AssertEquals('the body is decoded, not framed', 'hello world', Body);
  finally
    { A chunked body is OWNED by the response (it is a transformation of the
      received bytes, not a window into them), so the caller must release it -
      exactly as the reactor does. Without this the decode buffer leaks, which
      is what the leak gate reported: one 26-byte block, the size of this
      test's chunked input. }
    Resp.ReleaseBody;
  end;
end;

initialization
  RegisterTest(THttpParserTest);

end.
