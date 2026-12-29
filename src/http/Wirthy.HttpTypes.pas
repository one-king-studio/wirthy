unit Wirthy.HttpTypes;
{ The HTTP message types. POD BY CONTRACT: no string, dynamic array or interface
  field may ever be added to TRequest or TResponse. A single managed field would
  reintroduce refcount traffic and break handing a request to another thread.

  Every component is a TSlice pointing into the buffer the parser filled. }

{$mode delphi}{$H+}{$POINTERMATH ON}

interface

uses
  SysUtils, Wirthy.Slice;

const
  { Beyond this a route match FAILS rather than silently dropping a parameter: a
    route needing more should take a structured body. It must precede the type
    section because it is used in an array bound. }
  MaxRouteParams = 8;

type
  { Named so the parser can reject precisely rather than lumping into mUnknown. }
  { mQuery is RFC 10008 (Standards Track, June 2026): a SAFE, IDEMPOTENT method
    that encloses a request body describing how the target should process it.

    Appended after mConnect rather than inserted, because the enum's order is
    load-bearing: `TRouter` stores actions in `array[THttpMethod]`, so inserting
    in the middle would silently shift every route table built against the old
    order. New values go at the end.

    Not to be confused with POST: the difference that matters is safe+idempotent,
    which is what lets a client retry or a proxy restart it without worrying
    about partial state changes. That is also why it must be routed and served
    like GET rather than treated as a mutation. }
  THttpMethod = (mUnknown, mGet, mHead, mPost, mPut, mDelete, mOptions, mPatch,
    mTrace, mConnect, mQuery);

  THeader = record
    Name: TSlice;
    Value: TSlice;
  end;
  PHeader = ^THeader;

  TRequest = record
    Verb: THttpMethod;
    RawMethod: TSlice;
    Target: TSlice;
    Path: TSlice;
    QueryString: TSlice;
    VersionMajor: Word;
    VersionMinor: Word;
    Headers: PHeader;
    HeaderCount: Integer;
    Body: TSlice;
    KeepAlive: Boolean;
  end;

  { Exactly three outcomes. poIncomplete must be distinguishable from
    poRejected, or a truncated request would be answered with a 400. }
  TParseOutcome = (poAccepted, poRejected, poIncomplete);

  TParseResult = record
    Outcome: TParseOutcome;
    Status: Word;
    Consumed: PtrUInt;
    Detail: TSlice;
  end;

  { Route parameters live here rather than in HttpRouter because BOTH the router
    and the request context need them, and HttpContext cannot use HttpRouter - it
    would be circular. HttpTypes is the common floor. }
  TRouteParam = record
    { The name from the PATTERN, as a slice into the router's own storage - NOT
      a `string` field. A managed field here makes TRouteParams managed, which
      makes TRouteMatch managed, so every Match return would do refcount
      initialise and finalise over an 8-element array. POD keeps a match a plain
      copy. }
    Name: TSlice;
    { A slice INTO the request path. No copy either. }
    Value: TSlice;
  end;

  TRouteParams = record
    Count: Integer;
    Items: array[0..MaxRouteParams - 1] of TRouteParam;
  end;

  { Every bound exists to fail closed before unbounded memory is consumed. }
  TParseLimits = record
    MaxHeaderCount: Integer;
    MaxHeaderBytes: Integer;
    MaxLineBytes: Integer;
    MaxRequestTargetBytes: Integer;
    MaxBodyBytes: Int64;
  end;

function DefaultParseLimits: TParseLimits;
{ A client must protect itself from a HOSTILE SERVER exactly as a server protects
  itself from a hostile client. A separate function, not a shared record, because
  a server-side cap silently weakening the client is the bug this prevents - the
  SPEC calls it out by name. Values differ where the threat does: a server sets
  MaxRequestTargetBytes for its own request line, a client sets a status line and
  may legitimately receive far more headers from a CDN. }
function DefaultClientParseLimits: TParseLimits;
function VerbName(AVerb: THttpMethod): string;

const
  { A hand-owned status table. Not taken from fcl-web: the linkage is not worth
    one table, and we must own the mapping we send.

    Deviation from the SPEC's file layout: these live in HttpTypes rather than
    HttpStatus, to keep the POC's file count down. Split them when the response
    layer grows. }
  Status200OK = 200;
  Status400BadRequest = 400;
  Status404NotFound = 404;
  Status405MethodNotAllowed = 405;
  Status413PayloadTooLarge = 413;
  Status431RequestHeaderFieldsTooLarge = 431;
  Status500InternalServerError = 500;
  Status501NotImplemented = 501;
  { 502 Bad Gateway: a proxy or gateway received an invalid response from an
    upstream. Distinct from 503, which says THIS server is unavailable - a
    client retries 503 and does not retry 502. }
  Status502BadGateway = 502;
  Status503ServiceUnavailable = 503;
  Status505HTTPVersionNotSupported = 505;

function ReasonPhrase(AStatus: Word): string;

{ The first header matching AName (case-insensitive), or an empty slice.
  Allocation-free: a length pre-check then an ASCII fold compare. }
function RequestHeader(const ARequest: TRequest; const AName: string): TSlice;
function RequestHasHeader(const ARequest: TRequest; const AName: string): Boolean;

type
  { ---- per-connection HTTP state ----

    MOVED HERE FROM ServerHttpReactor, where it was the last HTTP type still
    living in the kernel. POD, like the message types above and for the same
    reason: the reactor keeps these in parallel arrays indexed by slot, cleared
    with FillChar and released together, so a managed field would break that.

    It is here rather than in the reactor because it describes HTTP's view of a
    connection, not the connection: the reactor's own per-slot record is the
    core's TCoreConnection, which is protocol-agnostic. }

  { Where a connection is in its TLS life. tlsPlain is the default and costs one
    comparison, so an unconfigured server allocates no session at all. }
  TTlsConnState = (tlsPlain, tlsHandshake, tlsReady, tlsFailed);

  TConnHttpState = record
    { TLS state. Plain enum; the session itself lives elsewhere. }
    TlsState: TTlsConnState;
    { A streamed body: the producer is pulled by OnWritable, one bounded chunk at
      a time. StreamDone flips when it reports bsDone so the terminator is sent
      exactly once. }
    StreamBody: Boolean;
    StreamDone: Boolean;
    RequestsServed: Integer;
    { True when the pending response said Connection: close. }
    CloseAfterWrite: Boolean;
    { When the current request's first byte arrived, or 0 between requests. This
      is the slowloris guard: a request that does not COMPLETE within
      HeaderTimeoutMs is dropped, however few bytes per second it trickles. }
    RequestStartMs: Int64;
    { When this connection last did anything - the keep-alive idle reaper's
      input. }
    LastActiveMs: Int64;
    { When the CONNECTION was accepted, and 0 when TLS is not in use.

      Deliberately separate from LastActiveMs, which DriveTls refreshes on every
      handshake step: a client sending one byte per interval would keep resetting
      a shared clock and never time out. This one is written once, at accept, and
      never refreshed - so it measures the handshake's total duration. }
    HandshakeDeadlineMs: Int64;
  end;
  PConnHttp = ^TConnHttpState;

implementation

function DefaultParseLimits: TParseLimits;
begin
  Result.MaxHeaderCount := 64;
  Result.MaxHeaderBytes := 16 * 1024;
  Result.MaxLineBytes := 8 * 1024;
  Result.MaxRequestTargetBytes := 8 * 1024;
  Result.MaxBodyBytes := 1024 * 1024;
end;

function DefaultClientParseLimits: TParseLimits;
begin
  { Header count is higher than the server's: a CDN or a cloud API legitimately
    sends more than 64. The BYTE caps stay tight, because bytes are what a
    memory-exhaustion attack costs. }
  Result.MaxHeaderCount := 128;
  Result.MaxHeaderBytes := 64 * 1024;
  Result.MaxLineBytes := 8 * 1024;
  Result.MaxRequestTargetBytes := 8 * 1024;
  Result.MaxBodyBytes := 16 * 1024 * 1024;
end;

function VerbName(AVerb: THttpMethod): string;
begin
  case AVerb of
    mGet: Result := 'GET';
    mHead: Result := 'HEAD';
    mPost: Result := 'POST';
    mPut: Result := 'PUT';
    mDelete: Result := 'DELETE';
    mOptions: Result := 'OPTIONS';
    mPatch: Result := 'PATCH';
    mTrace: Result := 'TRACE';
    mConnect: Result := 'CONNECT';
    mQuery: Result := 'QUERY';
    mUnknown: Result := '';
  end;
end;

function RequestHeader(const ARequest: TRequest; const AName: string): TSlice;
var
  I: Integer;
begin
  Result := SliceEmpty;
  if ARequest.Headers = nil then
    Exit;
  for I := 0 to ARequest.HeaderCount - 1 do
    if SliceEqNoCase(ARequest.Headers[I].Name, AName) then
      Exit(ARequest.Headers[I].Value);
end;

function RequestHasHeader(const ARequest: TRequest; const AName: string): Boolean;
begin
  Result := not SliceIsEmpty(RequestHeader(ARequest, AName));
end;

function ReasonPhrase(AStatus: Word): string;
begin
  { THE WHOLE IANA HTTP STATUS CODE REGISTRY - not only the codes this server
    sends. A peer can answer with any of them (a 508 from a proxy, a 103 early
    hint), and the status line is Status + ' ' + ReasonPhrase(Status), so an
    unlisted code reads 'Unknown'. 306 and 509 are deliberately absent: neither
    is a registered code, so there is nothing canonical to say. }
  case AStatus of
    { 1xx }
    100: Result := 'Continue';
    101: Result := 'Switching Protocols';
    102: Result := 'Processing';
    103: Result := 'Early Hints';
    { 2xx }
    200: Result := 'OK';
    201: Result := 'Created';
    202: Result := 'Accepted';
    203: Result := 'Non-Authoritative Information';
    204: Result := 'No Content';
    205: Result := 'Reset Content';
    206: Result := 'Partial Content';
    207: Result := 'Multi-Status';
    208: Result := 'Already Reported';
    226: Result := 'IM Used';
    { 3xx }
    300: Result := 'Multiple Choices';
    301: Result := 'Moved Permanently';
    302: Result := 'Found';
    303: Result := 'See Other';
    304: Result := 'Not Modified';
    305: Result := 'Use Proxy';
    307: Result := 'Temporary Redirect';
    308: Result := 'Permanent Redirect';
    { 4xx }
    400: Result := 'Bad Request';
    401: Result := 'Unauthorized';
    402: Result := 'Payment Required';
    403: Result := 'Forbidden';
    404: Result := 'Not Found';
    405: Result := 'Method Not Allowed';
    406: Result := 'Not Acceptable';
    407: Result := 'Proxy Authentication Required';
    408: Result := 'Request Timeout';
    409: Result := 'Conflict';
    410: Result := 'Gone';
    411: Result := 'Length Required';
    412: Result := 'Precondition Failed';
    413: Result := 'Payload Too Large';
    414: Result := 'URI Too Long';
    415: Result := 'Unsupported Media Type';
    416: Result := 'Range Not Satisfiable';
    417: Result := 'Expectation Failed';
    421: Result := 'Misdirected Request';
    422: Result := 'Unprocessable Content';
    423: Result := 'Locked';
    424: Result := 'Failed Dependency';
    425: Result := 'Too Early';
    426: Result := 'Upgrade Required';
    428: Result := 'Precondition Required';
    429: Result := 'Too Many Requests';
    431: Result := 'Request Header Fields Too Large';
    451: Result := 'Unavailable For Legal Reasons';
    { 5xx }
    500: Result := 'Internal Server Error';
    501: Result := 'Not Implemented';
    502: Result := 'Bad Gateway';
    503: Result := 'Service Unavailable';
    504: Result := 'Gateway Timeout';
    505: Result := 'HTTP Version Not Supported';
    506: Result := 'Variant Also Negotiates';
    507: Result := 'Insufficient Storage';
    508: Result := 'Loop Detected';
    510: Result := 'Not Extended';
    511: Result := 'Network Authentication Required';
  else
    Result := 'Unknown';
  end;
end;

end.
