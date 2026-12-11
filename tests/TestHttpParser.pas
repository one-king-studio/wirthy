unit TestHttpParser;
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
  SupportSlice, HttpTypes, HttpParser;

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

initialization
  RegisterTest(THttpParserTest);

end.
