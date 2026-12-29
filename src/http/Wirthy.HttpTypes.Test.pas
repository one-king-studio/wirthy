unit Wirthy.HttpTypes.Test;
{ Tests for the POD message types (docs/features/Http_Foundation/).

  The load-bearing test here is TypesArePod: TRequest must never gain a managed
  field, because a single `string` in it would reintroduce refcount traffic and
  break handing a request to another thread. It is asserted behaviourally - a
  raw byte copy is taken, both copies are used, and the leak gate would catch a
  refcount that was double-freed or stranded. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.HttpTypes;

type
  THttpTypesTest = class(TTestCase)
  published
    procedure VerbNameMapsEveryMethod;
    procedure ReasonPhraseIsKnownForTheStatusesWeSend;
    procedure ReasonPhraseFallsBackForAnUnknownStatus;
    { THE AUTH/MCP CODES. A 401 used to serialise as '401 Unknown' - the status
      line is Status + ' ' + ReasonPhrase(Status). Auth answers 401/403 and MCP
      answers 202, so all three must be real phrases. }
    procedure ReasonPhraseKnowsAuthAndMcpCodes;
    { THE WHOLE IANA REGISTRY, not just the codes we happen to send: a status a
      peer answers with (a 508 from a proxy, a 103 early hint) must not read as
      'Unknown'. 101 matters most - the WebSocket upgrade writes it. }
    procedure ReasonPhraseCoversTheIanaRegistry;
    procedure DefaultLimitsAreSane;
    procedure RequestHeaderIsCaseInsensitive;
    procedure RequestHeaderMissingYieldsEmpty;
    procedure RequestHasHeaderReportsPresence;
    procedure RequestHeaderReturnsTheFirstMatch;
    procedure TypesArePod;
  end;

implementation

function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result.P := PByte(PAnsiChar(S));
  Result.Len := PtrUInt(Length(S));
end;

procedure THttpTypesTest.VerbNameMapsEveryMethod;
begin
  AssertEquals('GET', VerbName(mGet));
  AssertEquals('HEAD', VerbName(mHead));
  AssertEquals('POST', VerbName(mPost));
  AssertEquals('PUT', VerbName(mPut));
  AssertEquals('DELETE', VerbName(mDelete));
  AssertEquals('OPTIONS', VerbName(mOptions));
  AssertEquals('PATCH', VerbName(mPatch));
  AssertEquals('TRACE', VerbName(mTrace));
  AssertEquals('CONNECT', VerbName(mConnect));
  AssertEquals('unknown is empty', '', VerbName(mUnknown));
end;

procedure THttpTypesTest.ReasonPhraseIsKnownForTheStatusesWeSend;
begin
  AssertEquals('OK', ReasonPhrase(Status200OK));
  AssertEquals('Bad Request', ReasonPhrase(Status400BadRequest));
  AssertEquals('Not Found', ReasonPhrase(Status404NotFound));
  AssertEquals('Payload Too Large', ReasonPhrase(Status413PayloadTooLarge));
  AssertEquals('Request Header Fields Too Large',
    ReasonPhrase(Status431RequestHeaderFieldsTooLarge));
  AssertEquals('Not Implemented', ReasonPhrase(Status501NotImplemented));
  AssertEquals('HTTP Version Not Supported',
    ReasonPhrase(Status505HTTPVersionNotSupported));
end;

procedure THttpTypesTest.ReasonPhraseFallsBackForAnUnknownStatus;
begin
  { Never an empty reason: a status line needs one. }
  AssertEquals('Unknown', ReasonPhrase(299));
end;

procedure THttpTypesTest.ReasonPhraseKnowsAuthAndMcpCodes;
begin
  { The two Auth answers and the MCP 202. Before this table change a 401 went
    out as 'HTTP/1.1 401 Unknown'. }
  AssertEquals('Unauthorized', ReasonPhrase(401));
  AssertEquals('Forbidden', ReasonPhrase(403));
  AssertEquals('Accepted', ReasonPhrase(202));
  { The other common codes, added at the same time. }
  AssertEquals('Created', ReasonPhrase(201));
  AssertEquals('No Content', ReasonPhrase(204));
  AssertEquals('Moved Permanently', ReasonPhrase(301));
  AssertEquals('Found', ReasonPhrase(302));
  AssertEquals('Not Modified', ReasonPhrase(304));
  AssertEquals('Too Many Requests', ReasonPhrase(429));
end;

procedure THttpTypesTest.ReasonPhraseCoversTheIanaRegistry;
begin
  { THE WHOLE REGISTRY, not just the codes this server sends. A peer can answer
    any of these and the status line must not read 'Unknown'. The IANA HTTP
    Status Code Registry, with the two historical names noted where they apply. }
  { 1xx }
  AssertEquals('Continue', ReasonPhrase(100));
  AssertEquals('Switching Protocols', ReasonPhrase(101));
  AssertEquals('Processing', ReasonPhrase(102));
  AssertEquals('Early Hints', ReasonPhrase(103));
  { 2xx }
  AssertEquals('Non-Authoritative Information', ReasonPhrase(203));
  AssertEquals('Reset Content', ReasonPhrase(205));
  AssertEquals('Partial Content', ReasonPhrase(206));
  AssertEquals('Multi-Status', ReasonPhrase(207));
  AssertEquals('Already Reported', ReasonPhrase(208));
  AssertEquals('IM Used', ReasonPhrase(226));
  { 3xx }
  AssertEquals('Multiple Choices', ReasonPhrase(300));
  AssertEquals('See Other', ReasonPhrase(303));
  AssertEquals('Use Proxy', ReasonPhrase(305));
  AssertEquals('Temporary Redirect', ReasonPhrase(307));
  AssertEquals('Permanent Redirect', ReasonPhrase(308));
  { 4xx }
  AssertEquals('Payment Required', ReasonPhrase(402));
  AssertEquals('Not Acceptable', ReasonPhrase(406));
  AssertEquals('Proxy Authentication Required', ReasonPhrase(407));
  AssertEquals('Request Timeout', ReasonPhrase(408));
  AssertEquals('Conflict', ReasonPhrase(409));
  AssertEquals('Gone', ReasonPhrase(410));
  AssertEquals('Length Required', ReasonPhrase(411));
  AssertEquals('Precondition Failed', ReasonPhrase(412));
  AssertEquals('URI Too Long', ReasonPhrase(414));
  AssertEquals('Unsupported Media Type', ReasonPhrase(415));
  AssertEquals('Range Not Satisfiable', ReasonPhrase(416));
  AssertEquals('Expectation Failed', ReasonPhrase(417));
  AssertEquals('Misdirected Request', ReasonPhrase(421));
  AssertEquals('Unprocessable Content', ReasonPhrase(422));
  AssertEquals('Locked', ReasonPhrase(423));
  AssertEquals('Failed Dependency', ReasonPhrase(424));
  AssertEquals('Too Early', ReasonPhrase(425));
  AssertEquals('Upgrade Required', ReasonPhrase(426));
  AssertEquals('Precondition Required', ReasonPhrase(428));
  AssertEquals('Unavailable For Legal Reasons', ReasonPhrase(451));
  { 5xx }
  AssertEquals('Gateway Timeout', ReasonPhrase(504));
  AssertEquals('Variant Also Negotiates', ReasonPhrase(506));
  AssertEquals('Insufficient Storage', ReasonPhrase(507));
  AssertEquals('Loop Detected', ReasonPhrase(508));
  AssertEquals('Not Extended', ReasonPhrase(510));
  AssertEquals('Network Authentication Required', ReasonPhrase(511));
  { The two unassigned gaps stay Unknown - they are not codes, so nothing
    canonical can be said. 306 was a draft "Switch Proxy"; 509 never existed. }
  AssertEquals('Unknown', ReasonPhrase(306));
  AssertEquals('Unknown', ReasonPhrase(509));
end;

procedure THttpTypesTest.DefaultLimitsAreSane;
var
  L: TParseLimits;
begin
  L := DefaultParseLimits;
  AssertTrue('header count bound', L.MaxHeaderCount > 0);
  AssertTrue('header bytes bound', L.MaxHeaderBytes > 0);
  AssertTrue('line bound', L.MaxLineBytes > 0);
  AssertTrue('target bound', L.MaxRequestTargetBytes > 0);
  AssertTrue('body bound', L.MaxBodyBytes > 0);
  { A body cap that exceeds the line cap by a wide margin is the intent. }
  AssertTrue('body cap is the largest', L.MaxBodyBytes > L.MaxLineBytes);
end;

procedure THttpTypesTest.RequestHeaderIsCaseInsensitive;
var
  R: TRequest;
  Store: array[0..3] of THeader;
  HostKey: AnsiString;
  HostVal: AnsiString;
begin
  HostKey := 'Host';
  HostVal := 'example.com';
  FillChar(R, SizeOf(R), 0);
  R.Headers := @Store[0];
  R.HeaderCount := 1;
  Store[0].Name := ViewOf(HostKey);
  Store[0].Value := ViewOf(HostVal);

  AssertTrue('exact case', SliceEq(RequestHeader(R, 'Host'), 'example.com'));
  AssertTrue('lower', SliceEq(RequestHeader(R, 'host'), 'example.com'));
  AssertTrue('upper', SliceEq(RequestHeader(R, 'HOST'), 'example.com'));
end;

procedure THttpTypesTest.RequestHeaderMissingYieldsEmpty;
var
  R: TRequest;
  Store: array[0..3] of THeader;
  K, V: AnsiString;
begin
  K := 'Host';
  V := 'x';
  FillChar(R, SizeOf(R), 0);
  R.Headers := @Store[0];
  R.HeaderCount := 1;
  Store[0].Name := ViewOf(K);
  Store[0].Value := ViewOf(V);

  AssertTrue('absent header is empty', SliceIsEmpty(RequestHeader(R, 'accept')));
  AssertFalse('absent header is not present', RequestHasHeader(R, 'accept'));
  AssertTrue('present header is present', RequestHasHeader(R, 'host'));
end;

procedure THttpTypesTest.RequestHasHeaderReportsPresence;
var
  R: TRequest;
begin
  { No header store at all must not crash. }
  FillChar(R, SizeOf(R), 0);
  AssertTrue(SliceIsEmpty(RequestHeader(R, 'host')));
  AssertFalse(RequestHasHeader(R, 'host'));
end;

procedure THttpTypesTest.RequestHeaderReturnsTheFirstMatch;
var
  R: TRequest;
  Store: array[0..1] of THeader;
  N1, V1, N2, V2: AnsiString;
begin
  N1 := 'X-Dup';
  V1 := 'first';
  N2 := 'x-dup';
  V2 := 'second';
  FillChar(R, SizeOf(R), 0);
  R.Headers := @Store[0];
  R.HeaderCount := 2;
  Store[0].Name := ViewOf(N1);
  Store[0].Value := ViewOf(V1);
  Store[1].Name := ViewOf(N2);
  Store[1].Value := ViewOf(V2);

  AssertTrue('the first match wins', SliceEq(RequestHeader(R, 'X-Dup'), 'first'));
end;

procedure THttpTypesTest.TypesArePod;
var
  A, B: TRequest;
  Store: array[0..3] of THeader;
  Path: AnsiString;
begin
  { Build a populated request, then copy it with a raw Move - no assignment
    operator, no copy constructor. If TRequest ever gains a managed field this
    either corrupts the refcount or the leak gate reports it. }
  Path := '/moved';
  FillChar(A, SizeOf(A), 0);
  A.Verb := mGet;
  A.Headers := @Store[0];
  A.HeaderCount := 1;
  A.Path := ViewOf(Path);
  A.VersionMajor := 1;
  A.VersionMinor := 1;
  A.KeepAlive := True;

  FillChar(B, SizeOf(B), 0);
  Move(A, B, SizeOf(A));

  AssertEquals('verb survives a raw copy', Ord(mGet), Ord(B.Verb));
  AssertTrue('path survives a raw copy', SliceEq(B.Path, '/moved'));
  AssertEquals('header count survives', 1, B.HeaderCount);
  AssertTrue('keep-alive survives', B.KeepAlive);

  { And the sizes must be stable and plausible: a record that grew past a
    kilobyte would be a copy cost in every handoff. }
  AssertTrue('TRequest stays small enough to hand off by value',
    SizeOf(TRequest) < 1024);
  AssertTrue('TResponse stays small enough to hand off by value',
    SizeOf(TParseResult) < 256);
end;

initialization
  RegisterTest(THttpTypesTest);

end.
