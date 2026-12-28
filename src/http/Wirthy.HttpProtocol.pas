unit Wirthy.HttpProtocol;
{ HTTP/1.1 as an IConnectionProtocol: the adapter that lets the reactor stop
  knowing what HTTP is.

  THE POINT OF THIS UNIT is that it is the only place where "bytes" become
  "a request". Everything below it (`src/server`) hands over a buffer and gets
  back an action; everything above it (`src/http`'s parser and response) never
  learns a descriptor exists.

  THIS IS THE ONLY HTTP PATH. `Http_As_Protocol` finished: `CoreOnAccept`
  creates a `THttpProtocol` for every connection (the app's factory, else
  `MakeHttpProtocol`), so there is no built-in byte path left in the reactor.
  The dispatch cascade - router, middleware, lifecycle, streaming - lives here.
  The protocol ADOPTS the reactor's shared `THttpDispatcher` and
  `TRequestState` (`IHttpHooks.ApplyDispatch`): one of each serves every
  connection on the thread, which is what gives the protocol path the router,
  middleware chain, observer and container the reactor was configured with.

  SERIALISATION IS STILL THE ONE SERIALISER. `HttpRespond.BuildResponseFromTo`
  writes through a `TResponseSink`; the sink here APPENDS to FOutput rather than
  writing into a connection's write buffer, which is the whole reason the sink
  exists. There is no second head format in this unit any more - the old
  `Serialise` (and its deliberate 501 for `bmStreaming`) is gone.

  STREAMING. A producer response's head is serialised first; subsequent
  `TakeOutput` calls pull one bounded chunk per flush and frame it (chunked when
  the response is `bmStreaming`). A producer that reports `bsNotReady` has
  nowhere to park: the seam has no wake path, so the connection simply waits for
  the next readable event. Stated rather than hidden.

  THE THREE HOOKS ARE HERE (Phase 2c). `Offload`, `Outbound` and `FileHook` are
  POLICY and live on the protocol; the loop's machinery behind them is reached
  through `IProtocolHost` (`ParkOnWork`, `ParkOnOutbound`, `TakeParked`) when a
  hook claims a request. The protocol parks (`paPark`) and answers on resume
  through `IResumableProtocol.OnResume`. A file is served INLINE through a
  bounded buffer (`HttpFileBody.TFileBody`) - it never parks, because a
  protocol hands out bytes and kernel-to-socket copy is unreachable from it. }

{$mode delphi}{$H+}

interface

uses
  { NetWebSocketFrame for TWsRole: a unit does NOT re-export the identifiers of
    the units it uses, so wrServer has to come in explicitly. }
  SysUtils, Wirthy.Slice, Wirthy.NetProtocol, Wirthy.NetOutbound, Wirthy.NetWebSocketFrame,
  Wirthy.NetWebSocket, Wirthy.HttpTypes, Wirthy.HttpParser, Wirthy.HttpResponse, Wirthy.HttpWebSocketUpgrade,
  Wirthy.HttpContext, Wirthy.HttpRespond, Wirthy.HttpDispatch, Wirthy.HttpRequestState, Wirthy.HttpLifecycle,
  Wirthy.HttpFileBody;

const
  { THE MOST REQUEST BYTES THIS PROTOCOL WILL BUFFER BEFORE THE PARSER
    COMPLETES. Mirrors the built-in path's read-buffer ceiling (the largest
    pool class, 16 KiB): a client that sends bytes and never a terminator must
    not grow FInput without bound. At the ceiling the answer is 431 rather than
    an unbounded allocation - the same status the built-in path sends.

    A COMPLETE request is never refused here: the check runs only when the
    parse came back poIncomplete, so a pipelined second request sitting in the
    same buffer cannot trip it. }
  HttpMaxBufferedRequestBytes = 16 * 1024;

type
  { Produces a response for a parsed request. Same shape as the reactor's
    TResponseHandler, but declared HERE because `src/http` may not use
    `src/server` - and the reactor adapts to this, not the other way round.

    AN ALIAS NOW, not a separate declaration. The two were always structurally
    identical, and FPC treats two distinct procedural type declarations as
    incompatible even when their signatures match - so the protocol could not
    hand its handler to the dispatcher's ResponseHandler without an adapter for
    no benefit. The alias keeps every existing caller (tests use this type
    implicitly through their own methods) working. }
  THttpProtocolHandler = TResponseHandler;

  { Called with a freshly created WebSocket protocol so the application can
    attach its message and close handlers.

    WHY A HOOK AND NOT A PARAMETER. The protocol is built inside TakeUpgrade,
    which the reactor calls - not the application - so there is nowhere to pass
    handlers in. Without this, TakeUpgrade produced a protocol that answered
    pings and nothing else: correct, useless, and it is why the acceptance tests
    used ping/pong instead of a message.

    The connection has ALREADY been upgraded when this runs, so a handler here
    cannot refuse - the decision was made by the 101 the application returned.
    That separation is deliberate: policy at the handler, wiring here. }
  TWebSocketReady = procedure(AProto: TWebSocketProtocol) of object;

  { Lets the LOOP hand its three HTTP hooks to a protocol it did not construct.

    WHY AN INTERFACE. The reactor owns the hooks (they are application settings
    applied through ServerSettings) but the factory creates the protocol, so the
    reactor cannot reach it as a class - and an interface-to-class cast is not
    legal. One small interface checked with Supports is the whole seam. }
  IHttpHooks = interface
    ['{D5A9B3F1-62C4-4E07-9B3A-8F1C0D7E5A29}']
    procedure ApplyHooks(AOffload: TOffloadHook; AOutbound: TOutboundHook;
      AFileHook: TFileHook);
    { ADOPT the reactor's shared cascade and request state. Without this a
      protocol with its own dispatcher has no router, no middleware, no
      observer and no container - the settings the reactor was given - so the
      protocol path would silently serve a different configuration from the
      built-in one. The protocol does NOT free what it did not create. }
    procedure ApplyDispatch(ADispatcher: THttpDispatcher;
      ARequestState: TRequestState);
  end;

  { A STREAMED BODY WHOSE PRODUCER HAS NOTHING YET.

    `TBodyState.bsNotReady` means "call me again when something happens" - and
    TakeOutput returns a slice, so there is no room for an ACTION saying "park
    me". This probe is how the protocol tells the reactor, checked after an
    empty TakeOutput: if it says the stream is stalled, the reactor parks the
    connection instead of re-arming read interest and waiting for an event that
    may never come (the client is waiting for the body, not sending).

    Optional, the same shape as ITlsHandshakeProbe: a protocol that never
    streams pays one Supports per pull. }
  IStreamStallProbe = interface
    ['{B3D6F18C-4A27-4E59-9C81-6F2A7D0B5E34}']
    function StreamStalled: Boolean;
    { Called by the reactor when it resumes the slot: the stall is over and the
      next TakeOutput should pull the producer again. }
    procedure ClearStreamStall;
  end;

  THttpProtocol = class(TInterfacedObject, IConnectionProtocol, IResumableProtocol,
    IHttpHooks, IStreamStallProbe)
  private
    FLimits: TParseLimits;
    { The loop's own surface (IProtocolHost). Nil in a unit test, and nil is a
      supported configuration: a protocol with no host simply cannot park, so a
      hook that claims a request gets a 503 rather than a stall. }
    FHost: IProtocolHost;
    { This connection's slot, which is how a park request names itself back to
      the host. }
    FSlot: Integer;
    { THE THREE HOOKS, and they are POLICY, which is why they live here rather
      than on the host: an app decides which requests leave the inline path; the
      host provides the pool, the outbound driver and the file machinery. Nil
      means the hook is not consulted, so an app that uses none pays one
      Assigned test per request. }
    FOffload: TOffloadHook;
    FOutbound: TOutboundHook;
    FFileHook: TFileHook;
    { The keep-alive decision of the request that parked, so the answer built on
      resume is framed the same way it would have been inline. }
    FParkKeepAlive: Boolean;
    { Set while a park is in flight, so a second OnData cannot start a request
      on top of it. }
    FParked: Boolean;
    { The Content-Type the parking handler declared, so the resumed answer is
      framed with it. Without this the ONE serialiser answered text/plain and a
      JSON route served application/json on a HIT and text/plain on the parked
      MISS - the same bytes, two content types, depending on the cache. }
    FParkContentType: string;
    { The bounded-buffer file body for a /static response, owned for exactly
      one request. Freed when the last chunk is produced or when the
      connection closes, whichever comes first. }
    FFileBody: TFileBody;
    FDispatcher: THttpDispatcher;
    { ONE slot: a protocol is one connection, and the slot index only exists to
      key the lifecycle and the request scope. }
    FRequestState: TRequestState;
    { True while the dispatcher and request state are the protocol's OWN, which
      is the standalone case (unit tests, and a protocol nothing has adopted).
      The reactor adopts its shared ones through IHttpHooks.ApplyDispatch and
      clears this, so Destroy frees only what it created. }
    FOwnDispatch: Boolean;
    FOnWebSocket: TWebSocketReady;
    { Bytes received but not yet consumed. A request may arrive split across
      any number of reads, and pipelined requests mean the buffer can hold more
      than one. }
    FInput: AnsiString;
    { The response bytes, accumulated by the sink and drained by TakeOutput. }
    FOutput: AnsiString;
    FOutLen: PtrUInt;
    { Where the current Reserve block starts, so Commit can set an ABSOLUTE
      length after appending to what was already there. }
    FOutBase: PtrUInt;
    FSink: TResponseSink;
    FHeaders: array[0..63] of THeader;
    FClosed: Boolean;
    FLongLived: Boolean;
    FRequestsServed: Integer;
    { Set when the response was a 101 produced from a valid WebSocket upgrade.
      TakeUpgrade reads it; nothing else does. }
    FUpgradeReady: Boolean;
    { The streaming disposition of the response just serialised, read off the
      dispatcher after Run. }
    FStreamBody: Boolean;
    FStreamDone: Boolean;
    FStreamMode: TBodyMode;
    FStreamProducer: TBodyProduce;
    { THE PRODUCER HAD NOTHING YET (bsNotReady). Read by the reactor through
      IStreamStallProbe after an empty TakeOutput, so it can PARK the slot
      instead of waiting for a readable event that may never come. }
    FStreamStalled: Boolean;
    procedure SinkReserveBlock(ANeed: PtrUInt; out ADest: PByte);
    procedure SinkCommitBlock(AUsed: PtrUInt);
    function AppendBytes(const AData: PByte; ALen: PtrUInt): Boolean;
    function BuildErrorResponse(AStatus: Word; const ABody: string;
      AKeepAlive: Boolean;
      const AContentType: string = 'text/plain'): Boolean;
    { Pull one bounded chunk of a streaming body into FOutput. Returns True when
      bytes were queued. }
    function PullChunk: Boolean;
    function GetObserver: TStageObserver;
    procedure SetObserver(AValue: TStageObserver);
  public
    constructor Create(const ALimits: TParseLimits; const AHandler: THttpProtocolHandler);
    destructor Destroy; override;
    { Requests answered. Exposed so a test - and a metric - can see progress
      without reaching into private state. }
    property RequestsServed: Integer read FRequestsServed;
    { Attach application handlers to a WebSocket created by an upgrade. Nil is
      legal: the connection still works for ping/pong and close. }
    property OnWebSocket: TWebSocketReady read FOnWebSocket write FOnWebSocket;
    { The dispatch cascade. Read-only property on purpose: the dispatcher is
      where the route table, the middleware chain and the context handler are set
      before the first byte arrives, and the reactor wires them there. }
    property Dispatcher: THttpDispatcher read FDispatcher;
    { Optional lifecycle observer. Nil (the default) creates no lifecycle at
      all - observability is never a precondition for serving a request.
      Read through methods, not a nested field: FPC's property specifier accepts
      a field of THIS object, and FRequestState.Observer is a field of another
      one ("Record or object type expected"). }
    property Observer: TStageObserver read GetObserver write SetObserver;
    { The three hooks. POLICY, so an app sets them; the host supplies the
      machinery. Nil means "not consulted", so an app that uses none pays one
      Assigned test per request. }
    property Offload: TOffloadHook read FOffload write FOffload;
    property Outbound: TOutboundHook read FOutbound write FOutbound;
    property FileHook: TFileHook read FFileHook write FFileHook;
    { The loop's surface and this connection's slot. Set by the FACTORY that
      created the protocol, which is why they are plain writable properties:
      the factory receives them and hands them on, and every existing caller
      that creates a protocol directly keeps compiling with no host. }
    property Host: IProtocolHost read FHost write FHost;
    property Slot: Integer read FSlot write FSlot;
    function OnData(const AIncoming: TSlice): TProtocolAction;
    { IResumableProtocol: whatever this connection parked on has completed.
      Returns an action just as OnData did. }
    function OnResume: TProtocolAction;
    { IHttpHooks: the loop's three hooks, handed over by the reactor. }
    procedure ApplyHooks(AOffload: TOffloadHook; AOutbound: TOutboundHook;
      AFileHook: TFileHook);
    { IHttpHooks: adopt the reactor's shared cascade and request state. }
    procedure ApplyDispatch(ADispatcher: THttpDispatcher;
      ARequestState: TRequestState);
    function TakeOutput: TSlice;
    { IStreamStallProbe: the producer reported bsNotReady, so the reactor should
      park the slot rather than wait for a readable event that will not come. }
    function StreamStalled: Boolean;
    procedure ClearStreamStall;
    procedure OnClosed;
    function TakeUpgrade: IConnectionProtocol;
    function IsLongLived: Boolean;
  end;

implementation

{ ---- the appending sink ----------------------------------------------------

  A PLAIN function, because the sink holds plain function pointers - an
  `of object` method reference would carry an interface reference on the
  per-response path. The context is the protocol object itself: it outlives the
  sink, and the sink is caller-owned exactly as TResponseSink demands. }

function ProtoSinkReserve(AContext: Pointer; ANeed: PtrUInt): PByte;
var
  Dest: PByte;
begin
  THttpProtocol(AContext).SinkReserveBlock(ANeed, Dest);
  Result := Dest;
end;

procedure ProtoSinkCommit(AContext: Pointer; AUsed: PtrUInt);
begin
  THttpProtocol(AContext).SinkCommitBlock(AUsed);
end;

constructor THttpProtocol.Create(const ALimits: TParseLimits;
  const AHandler: THttpProtocolHandler);
begin
  inherited Create;
  FLimits := ALimits;
  FOnWebSocket := nil;
  FInput := '';
  FOutput := '';
  FOutLen := 0;
  FOutBase := 0;
  FClosed := False;
  FLongLived := False;
  FRequestsServed := 0;
  FUpgradeReady := False;
  FStreamBody := False;
  FStreamDone := False;
  FStreamMode := bmEmpty;
  FStreamProducer := nil;
  FStreamStalled := False;
  { No host by default: a unit test drives the protocol directly, and a hook
    that claims a request then gets a 503 rather than a stall. The reactor sets
    both through the factory's parameters. }
  FHost := nil;
  FSlot := 0;
  FOffload := nil;
  FOutbound := nil;
  FFileHook := nil;
  FParkKeepAlive := False;
  FParked := False;
  FParkContentType := '';
  { No container: the protocol layer never names one (docs/features/
    Http_As_Protocol: DI stays optional). TRequestState returns a nil scope and
    the whole path works without DI. }
  FRequestState := TRequestState.Create(1);
  FDispatcher := THttpDispatcher.Create(nil, FRequestState);
  FDispatcher.ResponseHandler := AHandler;
  FOwnDispatch := True;
  FSink.Context := Pointer(Self);
  FSink.Reserve := @ProtoSinkReserve;
  FSink.Commit := @ProtoSinkCommit;
end;

destructor THttpProtocol.Destroy;
begin
  FreeAndNil(FFileBody);
  { ONLY what this protocol created. An adopted dispatcher and request state
    belong to the reactor and are freed by the reactor's own destructor. }
  if FOwnDispatch then
  begin
    FRequestState.Free;
    FDispatcher.Free;
  end;
  inherited Destroy;
end;

function THttpProtocol.GetObserver: TStageObserver;
begin
  Result := FRequestState.Observer;
end;

procedure THttpProtocol.SetObserver(AValue: TStageObserver);
begin
  { MUST be set before the first request: a lifecycle created without an
    observer is never created at all (TRequestState.EnsureLifecycle returns nil
    when there is no observer). }
  FRequestState.Observer := AValue;
end;

procedure THttpProtocol.SinkReserveBlock(ANeed: PtrUInt; out ADest: PByte);
var
  Total: PtrUInt;
begin
  { APPEND, never overwrite: the head is written first and each streamed chunk
    follows it, so one sink and one buffer serve the whole response. }
  FOutBase := FOutLen;
  Total := FOutLen + ANeed;
  if PtrUInt(Length(FOutput)) < Total then
    SetLength(FOutput, Total);
  ADest := @FOutput[FOutBase + 1];
end;

procedure THttpProtocol.SinkCommitBlock(AUsed: PtrUInt);
begin
  { AUsed is the size of the reserved block, so the length is absolute. }
  FOutLen := FOutBase + AUsed;
end;

function THttpProtocol.AppendBytes(const AData: PByte; ALen: PtrUInt): Boolean;
var
  Dest: PByte;
begin
  Result := True;
  if ALen = 0 then
    Exit;
  SinkReserveBlock(ALen, Dest);
  if Dest = nil then
    Exit(False);
  Move(AData^, Dest^, ALen);
  SinkCommitBlock(ALen);
end;

function THttpProtocol.BuildErrorResponse(AStatus: Word; const ABody: string;
  AKeepAlive: Boolean;
  const AContentType: string): Boolean;
var
  CloseAfter: Boolean;
begin
  { Through the ONE serialiser, so an error response cannot drift from the
    format a handler's response gets. }
  Result := Wirthy.HttpRespond.BuildResponseTo(FSink, AStatus, ABody, AKeepAlive,
    CloseAfter, AContentType);
end;

function THttpProtocol.PullChunk: Boolean;
var
  Chunk: array[0..16383] of Byte;
  Wire: array[0..16415] of Byte;
  Produced: Integer;
  State: TBodyState;
  WireLen: PtrUInt;
begin
  Result := False;
  if (not FStreamBody) or FStreamDone or (not Assigned(FStreamProducer)) then
    Exit;

  Produced := 0;
  State := FStreamProducer(@Chunk[0], SizeOf(Chunk), Produced);

  case State of
    bsNotReady:
      { NOTHING TO SEND YET. The producer said "call me again when something
        happens", and TakeOutput returns a slice so there is no room for an
        ACTION saying so. The FLAG is the channel: IStreamStallProbe is how the
        reactor learns it after an empty TakeOutput, and it PARKS the slot
        rather than re-arming read interest for an event that may never come -
        the client is waiting for the body, not sending. }
      begin
        FStreamStalled := True;
        Exit;
      end;
    bsError:
      begin
        { The producer failed mid-body. There is no way to un-send the
          Content-Length or the chunk stream already promised, so the body ends
          here and the connection is closed rather than left waiting. }
        FStreamDone := True;
        FStreamProducer := nil;
        FreeAndNil(FFileBody);
        Exit;
      end;
    bsMore, bsDone:
      ;
  end;

  if Produced > 0 then
  begin
    if FStreamMode = bmStreaming then
    begin
      WireLen := EncodeChunkWire(@Wire[0], SizeOf(Wire), @Chunk[0],
        PtrUInt(Produced));
      if WireLen = 0 then
        Exit;   { the chunk cannot be framed at this size; drop it }
      if not AppendBytes(@Wire[0], WireLen) then
        Exit;
    end
    else
    begin
      if not AppendBytes(@Chunk[0], PtrUInt(Produced)) then
        Exit;
    end;
    Result := True;
  end;

  if State = bsDone then
  begin
    FStreamDone := True;
    { The body is complete: release the file descriptor NOW rather than waiting
      for the connection to close, which for a keep-alive client could be a long
      time - and would hold an fd per idle socket. Clear the PRODUCER with it:
      it is a method reference INTO the object just freed, and leaving it
      dangling would be a call into freed memory the moment anything ran it
      again. }
    FStreamProducer := nil;
    FreeAndNil(FFileBody);
    if FStreamMode = bmStreaming then
    begin
      WireLen := EncodeLastChunkWire(@Wire[0], SizeOf(Wire));
      if (WireLen > 0) and AppendBytes(@Wire[0], WireLen) then
        Result := True;
    end;
  end;
end;

function THttpProtocol.OnData(const AIncoming: TSlice): TProtocolAction;
var
  Res: TParseResult;
  Req: TRequest;
  OldLen: Integer;
  Buf: TSlice;
  KeepAlive: Boolean;
  Ok: Boolean;
  Ctx: TRequestContext;
  Check: TWsUpgradeCheck;
  Call: IOutboundCall;
  HookPath: string;
  HookType: string;
  HookStatus: Word;
  BusyMs: Integer;
  CloseAfter: Boolean;
  FileSize: Int64;
begin
  Result := paContinue;
  if FClosed then
    Exit(paClose);

  { Output must be flushed before another request is interpreted, or two
    responses would interleave in one buffer. }
  if FOutLen > 0 then
    Exit(paRespond);

  if AIncoming.Len > 0 then
  begin
    OldLen := Length(FInput);
    SetLength(FInput, OldLen + AIncoming.Len);
    Move(AIncoming.P^, FInput[OldLen + 1], AIncoming.Len);
  end;

  if FInput = '' then
    Exit(paContinue);

  Buf := SliceOf(PAnsiChar(FInput), PtrUInt(Length(FInput)));
  Res := ParseRequest(Buf, FLimits, @FHeaders[0], Length(FHeaders), Req);

  case Res.Outcome of
    poIncomplete:
      begin
        { A REQUEST THAT NEVER COMPLETES MUST NOT GROW THIS BUFFER WITHOUT
          BOUND. The built-in path capped its pooled read buffer at the largest
          class and answered 431; without the same check here a client that
          sends bytes and no terminator would grow FInput forever. A COMPLETE
          request is never refused - this branch only runs when the parser
          still needs more bytes. }
        if Length(FInput) > HttpMaxBufferedRequestBytes then
        begin
          if not BuildErrorResponse(Status431RequestHeaderFieldsTooLarge,
            ReasonPhrase(Status431RequestHeaderFieldsTooLarge) + #10, False) then
            Exit(paClose);
          Delete(FInput, 1, Length(FInput));
          Inc(FRequestsServed);
          if FHost <> nil then
            FHost.CountRequest(FSlot, True);
          Exit(paClose);
        end;
        Exit(paContinue);
      end;
    poRejected:
      begin
        { A rejected request is answered, not dropped: the client deserves to
          know why, and the reactor should not have to guess. }
        if not BuildErrorResponse(Res.Status, ReasonPhrase(Res.Status) + #10,
          False) then
          Exit(paClose);
        { A REJECTED REQUEST STILL HAS A LIFECYCLE. The built-in path created
          one here and so must this: an observer expects rsCompleted for every
          request the connection received, and a lifecycle that is never
          finished leaks its subject and everything attached to it. The
          connection closes next (paClose), and OnClosed finishes it. }
        FRequestState.EnsureLifecycle(FSlot);
        FRequestState.EnsureScope(FSlot);
        FRequestState.AdvanceStage(FSlot, rsReceived);
        Delete(FInput, 1, Res.Consumed);
        Inc(FRequestsServed);
        { A REJECTION IS COUNTED SEPARATELY from a served request: the loop's
          Rejected counter is what an operator reads to see a parser under
          attack, and a rejected request never reached a handler. }
        if FHost <> nil then
          FHost.CountRequest(FSlot, True);
        Exit(paClose);
      end;
    poAccepted:
      ;   { fall through }
  end;

  KeepAlive := Req.KeepAlive;

  { A protocol with no handler at all cannot answer: say so rather than calling
    a nil method reference. The dispatcher would reach its string-handler branch
    and fault, which is a crash where a 500 belongs. StringHandler is the last
    branch in the cascade, so testing all four is the complete "nothing to run".
    The dispatcher owns the response arena and resets it itself. }
  if (FDispatcher.Router = nil) and (not Assigned(FDispatcher.ResponseHandler)) and
     (not Assigned(FDispatcher.ContextHandler)) and
     (not Assigned(FDispatcher.StringHandler)) then
  begin
    BuildErrorResponse(Status500InternalServerError,
      'Internal Server Error' + #10, KeepAlive);
    Delete(FInput, 1, Res.Consumed);
    Inc(FRequestsServed);
    if KeepAlive then
      Exit(paRespond)
    else
      Exit(paClose);
  end;

  { THE LIFECYCLE, per request and per slot 0. Created before dispatch so a
    middleware observer sees rsReceived; finished after it, so rsCompleted fires
    exactly once on every path - including the failure one below. }
  FRequestState.EnsureLifecycle(FSlot);
  FRequestState.EnsureScope(FSlot);
  FRequestState.AdvanceStage(FSlot, rsReceived);
  { rsHandling is NOT published here. The built-in path advances it AFTER the
    hooks, because a parked request is not handled here - it publishes
    rsFollowup instead, and claiming rsHandling for it would misdescribe where
    the time went. An observer measures "handler time" from rsHandling, so the
    stage belongs immediately before the dispatch and nowhere earlier. }

  FStreamBody := False;
  FStreamDone := False;
  FStreamMode := bmEmpty;
  FStreamProducer := nil;

  { THE HOOKS, in the precedence the built-in path established: OUTBOUND first
    (it costs no thread at all), then FILE (no worker, and the body never passes
    through a thread), then OFFLOAD (a pool thread). A hook that claims the
    request parks this connection on something only the loop can drive, so the
    answer comes back through OnResume rather than from here.

    The ordering is not cosmetic - each hook's doc in HttpContext says why - and
    a hook that declines (returns False) falls through to the next one. }
  if Assigned(FOutbound) then
  begin
    Call := nil;
    if FOutbound(Req, Call) and (Call <> nil) then
    begin
      FParkKeepAlive := KeepAlive;
      Delete(FInput, 1, Res.Consumed);
      Inc(FRequestsServed);
      if (FHost <> nil) and FHost.ParkOnOutbound(FSlot, Call) then
      begin
        FParked := True;
        FRequestState.AdvanceStage(FSlot, rsFollowup);
        Exit(paPark);
      end;
      { No host, or the outbound table is full. Fail closed with a 503 rather
        than parking on something nobody drives - the built-in path's rule. }
      BuildErrorResponse(Status503ServiceUnavailable,
        'Service Unavailable' + #10, False);
      FRequestState.FinishLifecycle(FSlot);
      FRequestState.FinishScope(FSlot);
      Exit(paClose);
    end;
  end;

  if Assigned(FFileHook) then
  begin
    HookPath := '';
    HookStatus := 200;
    HookType := 'application/octet-stream';
    if FFileHook(Req, HookPath, HookStatus, HookType) then
    begin
      FFileBody := TFileBody.Create(HookPath);
      if FFileBody.Opened then
      begin
        { HEAD FIRST with the file's own length, so the framing is
          Content-Length and NOT chunked: a static file's wire format stays
          identical to what sendfile produced. The BODY is pulled one bounded
          chunk per TakeOutput, which is what keeps RSS flat for any size. }
        FFileBody.Length(FileSize);
        if BuildHeadTo(FSink, HookStatus, FileSize, HookType,
          KeepAlive, CloseAfter) then
        begin
          FStreamMode := bmFixed;
          FStreamProducer := FFileBody.Produce;
          FStreamBody := True;
          FStreamDone := False;
          Delete(FInput, 1, Res.Consumed);
          Inc(FRequestsServed);
          FRequestState.AdvanceStage(FSlot, rsResponded);
          if KeepAlive then
            Exit(paRespond)
          else
            Exit(paClose);
        end;
        FreeAndNil(FFileBody);
      end;
      { The hook claimed it but the file could not be opened (or the head could
        not be serialised). Fall through to the inline handler rather than
        closing: a 404 for a missing asset is the handler's decision, the same
        rule the built-in path follows. }
    end;
  end;

  if Assigned(FOffload) then
  begin
    HookPath := '';
    BusyMs := 0;
    if FOffload(Req, HookPath, BusyMs) then
    begin
      FParkKeepAlive := KeepAlive;
      Delete(FInput, 1, Res.Consumed);
      Inc(FRequestsServed);
      if (FHost <> nil) and FHost.ParkOnWork(FSlot, HookPath, BusyMs) then
      begin
        FParked := True;
        FRequestState.AdvanceStage(FSlot, rsFollowup);
        Exit(paPark);
      end;
      { The pool is full: fail closed with a 503 rather than queueing without
        limit, which is what stops a slow disk becoming an OOM. }
      BuildErrorResponse(Status503ServiceUnavailable,
        'Service Unavailable' + #10, False);
      FRequestState.FinishLifecycle(FSlot);
      FRequestState.FinishScope(FSlot);
      Exit(paClose);
    end;
  end;

  { THE HANDLER IS ABOUT TO RUN. Published here and not earlier: after the
    hooks, so a parked request does not claim handler time it never spent. }
  FRequestState.AdvanceStage(FSlot, rsHandling);

  Ctx := Default(TRequestContext);
  Ok := False;
  { THE ERROR BOUNDARY. A handler that raises is this connection's problem, not
    the process's: the frame is abandoned and the connection closes. Not a 500 -
    the response may be half-built, and a partial response that lies about its
    Content-Length is worse than a closed socket. }
  try
    Ok := FDispatcher.Run(FSlot, FSink, nil, Req, KeepAlive, Ctx);
  except
    on E: Exception do
    begin
      Ok := False;
      { THE COUNT IS THE LOOP'S. An operator reading HandlerFailures (and the
        test that asserts on it) must see a protocol-path failure the same as a
        built-in one, so the count is reported rather than kept locally. }
      if FHost <> nil then
        FHost.NoteHandlerFailure;
    end;
  end;

  { NOT YET: THE HANDLER ASKED TO BE PARKED. A cache-aside route that missed
    cannot answer before its producer runs, and the producer cannot run on the
    reactor thread. Setting TResponse.Await is how it says so; the answer comes
    later through TReactor.ResolveParked, which resumes this protocol and
    serialises it exactly as an inline response would be (the ONE serialiser).

    THE SAME SHAPE AS THE OFFLOAD PARK ABOVE - Delete, count, rsFollowup,
    paPark - because it is the same state machine: the connection is csWaiting
    and unwatched until something wakes it. rsResponded and the two Finish
    calls are NOT reached here; they belong to the resume. }
  if Ok and FDispatcher.Awaiting then
  begin
    FParkKeepAlive := KeepAlive;
    { THE TYPE THE HANDLER DECLARED, captured before the dispatcher's response
      record is reused by the next request - the resumed answer is framed by
      the ONE serialiser and would otherwise be text/plain. }
    FParkContentType := FDispatcher.AwaitContentType;
    Delete(FInput, 1, Res.Consumed);
    Inc(FRequestsServed);
    if FHost <> nil then
      FHost.CountRequest(FSlot, False);
    FParked := True;
    FRequestState.AdvanceStage(FSlot, rsFollowup);
    Exit(paPark);
  end;

  { THE STREAMING DISPOSITION, read off the dispatcher rather than pushed
    through a callback: one dispatcher now serves every connection, so a
    per-connection callback would have to be re-bound around each dispatch. }
  if Ok and FDispatcher.StreamBody then
  begin
    FStreamBody := True;
    FStreamDone := False;
    FStreamMode := FDispatcher.StreamMode;
    FStreamProducer := FDispatcher.StreamProducer;
  end;

  FRequestState.AdvanceStage(FSlot, rsResponded);
  FRequestState.FinishLifecycle(FSlot);
  FRequestState.FinishScope(FSlot);

  { THE UPGRADE DECISION, made only when the application actually answered 101 -
    and BEFORE the request bytes are consumed.

    THE ORDER IS LOAD-BEARING. Req's headers are SLICES into FInput, so the
    Delete below moves the bytes out from under them. Deciding after the Delete
    read garbage and every WebSocket handshake was refused: measured as two
    failing upgrade tests, not as a theory.

    The handler owns the POLICY - a route decides a WebSocket is wanted - and this
    adapter owns the MECHANICS. A 101 is honoured only if the request was a genuine
    RFC 6455 upgrade, so an app returning 101 by accident cannot silently switch a
    connection into a framing mode nobody asked for. }
  FUpgradeReady := False;
  if FDispatcher.LastStatus = 101 then
  begin
    Check := WsCheckUpgrade(Req);
    if Check.Ok then
      FUpgradeReady := True
    else
    begin
      { A 101 that is not a valid upgrade is an application bug. Answer it plainly
        rather than leaving a client waiting for frames that never come. }
      BuildErrorResponse(Status400BadRequest,
        'Upgrade requested but the handshake was not valid' + #10, False);
      Delete(FInput, 1, Res.Consumed);
      Inc(FRequestsServed);
      Exit(paClose);
    end;
  end;

  { Consume exactly what this request used; the rest may be a pipelined
    request and must survive. }
  Delete(FInput, 1, Res.Consumed);
  Inc(FRequestsServed);
  { The loop's own served-request count, which is what an operator and the app
    print. Reported even when the handler failed: the request WAS accepted by
    the parser, and the failure is counted separately. }
  if FHost <> nil then
    FHost.CountRequest(FSlot, False);
  if not Ok then
    Exit(paClose);

  { paUpgrade, NOT paRespond. The reactor acts on the action, not on the status:
    paRespond would flush the 101 and keep reading HTTP, so the very next bytes
    from the peer - the first WebSocket frames - would be fed to the HTTP parser
    and rejected as a malformed request. Only paUpgrade makes the reactor ask
    TakeUpgrade for the replacement protocol. }
  if FUpgradeReady then
    Result := paUpgrade
  else if KeepAlive then
    Result := paRespond
  else
    Result := paClose;
end;

function THttpProtocol.TakeOutput: TSlice;
begin
  if FOutLen = 0 then
  begin
    { The head has been flushed. A streaming body is pulled ONE bounded chunk
      per call, which is exactly one flush cycle: the reactor asks again once
      the previous bytes are on the socket. }
    if FStreamBody and FStreamDone then
      Exit(SliceEmpty);
    if not (FStreamBody and not FStreamDone) then
      Exit(SliceEmpty);
    if not PullChunk then
      Exit(SliceEmpty);
  end;
  Result := SliceOf(PAnsiChar(FOutput), FOutLen);
  { The buffer keeps its capacity for the next response; only the LENGTH is
    cleared, and the slice the caller took stays valid until the next write. }
  FOutLen := 0;
end;

function THttpProtocol.StreamStalled: Boolean;
begin
  Result := FStreamStalled;
end;

procedure THttpProtocol.ClearStreamStall;
begin
  { The reactor parked the slot on the stall and has now resumed it: the next
    TakeOutput pulls the producer again, so the flag must be down or a single
    bsNotReady would park this connection for ever. }
  FStreamStalled := False;
end;

procedure THttpProtocol.OnClosed;
begin
  { The connection is going, possibly mid-request or mid-park: finish the
    lifecycle so rsCompleted is never missed, and drop the producer. }
  FRequestState.FinishLifecycle(FSlot);
  FRequestState.FinishScope(FSlot);
  FStreamBody := False;
  FStreamProducer := nil;
  { A connection that dies mid-file leaves the descriptor open otherwise - the
    leak gate would find it, but closing here is the correct lifetime anyway. }
  FreeAndNil(FFileBody);
  FParked := False;
  FClosed := True;
end;

procedure THttpProtocol.ApplyHooks(AOffload: TOffloadHook;
  AOutbound: TOutboundHook; AFileHook: TFileHook);
begin
  { The LOOP's three hooks, handed to the protocol it did not construct. The
    reactor applies its application settings to itself, then calls this so the
    protocol path consults the same hooks the built-in path did. }
  FOffload := AOffload;
  FOutbound := AOutbound;
  FFileHook := AFileHook;
end;

procedure THttpProtocol.ApplyDispatch(ADispatcher: THttpDispatcher;
  ARequestState: TRequestState);
begin
  { ADOPT, do not copy: the reactor owns one cascade and one request state for
    every connection, and this protocol points at them. That is what gives the
    protocol path the router, the middleware chain, the lifecycle observer and
    the container the reactor was configured with - none of which a per-connection
    dispatcher could have had. }
  if ADispatcher = nil then
    Exit;
  { FREE WHAT WE CREATED, and only that: the protocol's own dispatcher and
    request state are replaced here, but the adopted ones belong to the reactor
    and must never be freed from here. FOwnDispatch is the flag both Destroy
    and FinishDispatch read. }
  if FOwnDispatch then
  begin
    FDispatcher.Free;
    FRequestState.Free;
  end;
  FDispatcher := ADispatcher;
  FRequestState := ARequestState;
  FOwnDispatch := False;
end;

function THttpProtocol.OnResume: TProtocolAction;
var
  Status: Word;
  Body: string;
  KeepAlive: Boolean;
  ParkType: string;
begin
  { Whatever the connection parked on has finished. Take the result and
    serialise it through the ONE serialiser, so a resumed response is framed
    exactly as an inline one would have been. }
  { A STALLED STREAM HAS NO PARKED RESULT TO TAKE: the body is half-sent and
    the producer simply had nothing yet. Clear the flag and re-arm the pull, so
    the reactor asks TakeOutput again and frames the next chunk. This is NOT the
    awaited answer path below - that one serialises a whole response. }
  if (not FParked) and FStreamStalled then
  begin
    ClearStreamStall;
    Exit(paRespond);
  end;

  Result := paContinue;
  if not FParked then
    Exit(paContinue);
  FParked := False;

  KeepAlive := FParkKeepAlive;
  Status := 0;
  Body := '';
  if (FHost = nil) or (not FHost.TakeParked(FSlot, Status, Body)) then
  begin
    { The host has no result: an outbound call that failed, or an outcome that
      was already taken. A 502 is the honest answer - never a silent close,
      which would leave the client guessing. }
    BuildErrorResponse(Status502BadGateway, 'Bad Gateway' + #10, False);
    FRequestState.AdvanceStage(FSlot, rsResponded);
    FRequestState.FinishLifecycle(FSlot);
    FRequestState.FinishScope(FSlot);
    Result := paClose;
    Exit;
  end;

  { THE HANDLER'S OWN TYPE when it declared one; text/plain otherwise, which is
    what every pre-existing caller got. The one serialiser is shared with the
    error paths, so the type is passed rather than assumed. }
  if FParkContentType = '' then
    ParkType := 'text/plain'
  else
    ParkType := FParkContentType;

  if not BuildErrorResponse(Status, Body, KeepAlive, ParkType) then
  begin
    { The result did not fit the sink. Close rather than send a truncated
      response that lies about its Content-Length. }
    FRequestState.AdvanceStage(FSlot, rsResponded);
    FRequestState.FinishLifecycle(FSlot);
    FRequestState.FinishScope(FSlot);
    Result := paClose;
    Exit;
  end;

  FRequestState.AdvanceStage(FSlot, rsResponded);
  FRequestState.FinishLifecycle(FSlot);
  FRequestState.FinishScope(FSlot);
  if KeepAlive then
    Result := paRespond
  else
    Result := paClose;
end;

function THttpProtocol.TakeUpgrade: IConnectionProtocol;
var
  Ws: TWebSocketProtocol;
begin
  { A protocol ONLY when this connection's last response was a valid 101 upgrade.
    Nil otherwise - the honest answer for an ordinary request, which is what
    HttpNeverUpgrades asserts. }
  if not FUpgradeReady then
    Exit(nil);
  FUpgradeReady := False;

  { THE MOMENT THE SEAM EARNS ITS KEEP: a live connection, with its descriptor,
    buffers and arena, changes protocol without the reactor doing anything
    special. ServerHttpReactor is untouched by this feature. }
  { Create the OBJECT first, then assign it to the interface result. A cast from
    IConnectionProtocol back to the class is rejected - "types are not related" -
    because an interface has no static relationship to its implementor. Keeping a
    typed local is both legal and clearer than casting. }
  Ws := TWebSocketProtocol.Create(wrServer);
  if Assigned(FOnWebSocket) then
    FOnWebSocket(Ws);
  Result := Ws;
end;

function THttpProtocol.IsLongLived: Boolean;
begin
  Result := FLongLived;
end;

end.
