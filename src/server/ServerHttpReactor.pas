unit ServerHttpReactor;
{ A single-threaded reactor serving many concurrent connections, using the HTTP
  parser. The proof-of-concept for the 10k-per-thread thesis.

  Owns: the listening socket, the accept loop, a connection table addressed by
  slot index (the multiplexer's Tag), pooled per-connection buffers, and the HTTP
  request loop.

  LIVES IN src/server, NOT src/net. src/net stays HTTP-free so the connection
  layer can host WebSocket or raw TCP unchanged; this unit is the HTTP tenant.

  MEMORY SHAPE. Buffers come from a size-classed pool and are acquired LAZILY:
  an accepted connection holds no buffer until its first byte arrives, and a
  read buffer grows in bounded steps (1 KiB -> 4 KiB -> 16 KiB) instead of being
  oversized up front. Measured before pooling: 96 MB at 10,000 connections.
  See docs/research/poc-10k-connections.md.

  The 16 KiB ceiling is the fail-closed point: a request whose header block
  exceeds it gets 431, not an unbounded allocation.

  SINGLE-THREADED: no locks, no sharing. One reactor (and one pool) per thread. }

{$mode delphi}{$H+}{$POINTERMATH ON}

interface

uses
  SysUtils, BaseUnix, Sockets, Slice, HttpTypes, HttpParser, NetMultiplexer,
  NetBufferPool, NetAsyncBridge, AsyncBase, AsyncScheduler, ServerWorkPool,
  Arena, HttpResponse, HttpLifecycle, HttpRouter, HttpContext,
  ContainerRegistry, NetTls, HttpMiddleware, NetProtocol, NetOutbound, NetListen,
  NetTlsCert, NetReactorCore, HttpRespond, HttpRequestState, HttpDispatch,
  HttpProtocol,
  LogCore, LogFacade,
  EventBus, EventIpc;

const
  ConnectionCount = 10000;

  { A keep-alive connection may sit idle this long before it is reaped. Generous
    because a browser holding a socket for the next click is normal. }
  IdleTimeoutMs = 60000;
  { A request must COMPLETE within this long of its first byte. This is the
    slowloris guard: without it a client trickling one byte per second holds a
    slot, a buffer and an fd indefinitely. Deliberately much shorter than the
    idle timeout. }
  HeaderTimeoutMs = 10000;

  { A TLS handshake must COMPLETE within this long of the connection being
    accepted.

    HeaderTimeoutMs cannot cover this: its clock starts at the first HTTP byte,
    which by definition arrives after the handshake. Without a separate deadline a
    client that completes a TCP connection and then sends nothing - or trickles a
    handshake one byte at a time - holds a descriptor and ~44 KiB of mbedTLS
    session state indefinitely. The idle reaper does not catch it either, because
    DriveTls refreshes LastActiveMs on every want-read/want-write, so a drip
    resets the very clock that would close it.

    Much shorter than the idle timeout: a legitimate handshake is milliseconds on
    a working network, and TLS has its own retry. }
  HandshakeTimeoutMs = 10000;

  { HttpMaxResponseBytes used to be declared here. It now lives in
    src/http/HttpResponse.pas, next to the response shape it caps, because the
    response serialiser is being extracted to src/http and a src/http unit
    cannot `uses` a src/server one. One definition, not two. }


  { Per-request arena for response headers and small bodies. Fixed size, never
    grown - see the note in the constructor. }
  RequestArenaBytes = 64 * 1024;
  { The header scratch array is per-PARSE, not per-connection: one connection at
    a time is being parsed on this thread, so a single shared array serves all
    10,000 connections. Saving 64 * 32 bytes * 10,000 = 20 MB.

    MUST EQUAL HttpTypes.DefaultParseLimits.MaxHeaderCount. The parser checks the
    caller's capacity first, so if this is smaller it silently becomes the real
    limit and tuning MaxHeaderCount does nothing. }
  MaxHeaders = 64;

  { The connection state names are the CORE's now, aliased so the ~45 sites that
    name them keep reading as before. TCoreConnState uses exactly these names. }
  csFree = ccFree;
  csReading = ccReading;
  csWriting = ccWriting;
  csWaiting = ccWaiting;

type

  { TTlsConnState and TConnHttpState now live in HttpTypes: they describe HTTP's
    view of a connection, not the connection, and the reactor's own per-slot
    record is the core's protocol-agnostic TCoreConnection. }

  { Shutdown is a PHASE, not a boolean. The old Stop set FRunning := False and
    Destroy then closed every descriptor - including ones with a response
    half-written, which the client sees as a truncated body with no
    Connection: close. Indistinguishable from a network fault, which is worse
    than a refused connection because it corrupts a response that looked
    successful. }
  TShutdownPhase = (spRunning, spDraining, spDone);

  { TRequestHandler, TResponseHandler and TContextHandler now live in
    src/http/HttpContext.pas (extraction step 3): they describe what an HTTP
    handler IS, and the dispatcher that calls them is a src/http unit. This
    unit still `uses HttpContext`, so every existing reference resolves
    unchanged. }

  { TOffloadHook, TOutboundHook, TFileHook and TConnEvent now live in
    src/http/HttpContext.pas: the dispatcher that consults them is a src/http
    unit. This unit still `uses HttpContext`, so every reference resolves. }

  { Creates the protocol for a NEW connection, or nil to leave the connection on
    the built-in HTTP path.

    A factory rather than a prototype because a protocol instance is per
    connection: handing the same object to two connections would make one
    connection's framing depend on another's bytes. }
  { TProtocolFactory is declared in NetProtocol: the reactor CORE creates
    protocols, and it lives at src/net, so the factory type does too. }

  { HTTP's per-connection state, keyed by slot. Everything here is HTTP's, not
    the loop's: TLS position, zero-copy file streaming, the pending reply's
    disposition, and the three clocks the sweep policies read.

    A PARALLEL ARRAY, not part of the connection record, and that is what lets
    the record itself be the core's protocol-agnostic TCoreConnection. It
    follows the idiom this unit already uses six times - FTlsSessions,
    FProtocols, FStreamModes, FStreamProducers, FRequestScopes, FConnScopes.

    POD ONLY, for the same reason: no interface, no string, nothing managed. }
  { TConnHttpState and PConnHttp now live in HttpTypes. See the note there. }

  { The connection record is the CORE's. This alias is what keeps the ~250
    P^.Fd / P^.ReadBuf / P^.State / P^.WriteLen sites compiling unchanged: those
    fields are named identically in both records, which is why the split is
    cheap. HTTP's own per-slot state is TConnHttpState, reached via HttpFor(P). }
  PConnection = PCoreConnection;

  TReactor = class;

  { The reactor as an IProtocolHost: the loop's own machinery, which a
    protocol cannot reach. A SEPARATE object because TReactor is not a
    TInterfacedObject and must not become one - it is created and freed by
    value. The back-pointer is a PLAIN field, not an interface reference: a
    counted cycle between the reactor and its host would leak both. }
  TReactorHost = class(TInterfacedObject, IProtocolHost)
  public
    Reactor: TReactor;
    function ParkOnWork(ASlot: Integer; const APath: string;
      ABusyMs: Integer): Boolean;
    function ParkOnOutbound(ASlot: Integer; ACall: IOutboundCall): Boolean;
    function ParkOnFile(ASlot: Integer; const APath: string; AStatus: Word;
      const AContentType: string): Boolean;
    function TakeParked(ASlot: Integer; out AStatus: Word;
      out ABody: string): Boolean;
    procedure CountRequest(ASlot: Integer; ARejected: Boolean);
    procedure NoteHandlerFailure;
  end;

  TReactor = class
  private
    { THE LOOP IS THE CORE'S. It owns the listener, the connection table, the
      free list, the buffer pool, the multiplexer and the accept path; this unit
      owns HTTP and registers hooks. There is deliberately NO parallel copy of
      any of that state here - two tables or two pools would diverge silently. }
    FCore: TReactorCore;
    FPort: Integer;
    { The port actually bound, which differs from FPort when 0 was requested
      (kernel-assigned). Tests depend on this. }
    FBoundPort: Integer;
    FConnCount: Integer;
    FHighWater: Integer;
    { THE DISPATCH CASCADE. EXTRACTION STEP 3: the handler shapes, the middleware
      chain, the response scratch and the parked link fields all live in
      THttpDispatcher now. The reactor keeps ONE handle and forwards its four
      properties, so the public surface is unchanged. }
    FDispatcher: THttpDispatcher;
    { The handler the reactor was CONSTRUCTED with, kept because Phase 3
      creates an HTTP protocol for every connection and a protocol needs a
      handler - the dispatcher holds it too, but the factory is built before
      any connection and must be able to read it. }
    FDefaultHandler: TRequestHandler;
    { Per-request lifecycle, indexed by SLOT and nil between requests. Per slot
      because a slot is reused by many connections while a TSubject is one-shot:
      a lifecycle can serve exactly one request, so it is created at dispatch and
      freed at Finish.

      An array of pointers, not objects inline, so 10,000 idle slots cost 80 KB
      of pointers and no subjects at all. }
    { Per-request lifecycle and the two service scopes, keyed by slot.
      EXTRACTION STEP 2: this used to be three parallel arrays plus two config
      fields on the reactor. All five live in TRequestState now, so the reactor
      holds one object and the stage machine is testable without a socket. }
    FRequestState: TRequestState;

    { TLS sessions, per slot, in a PARALLEL array rather than a field of
      TConnection. An interface field in the record would make it managed, which
      would change every bulk copy and keep the record from being POD - the
      property the whole design rests on.

      Nil when TLS is off, so a plaintext server allocates nothing here. }
    FTlsSessions: array of ITlsSession;
    { Which family the listener actually got. Read-only, for a caller that wants
      to report it - and useful in a test that asserts dual-stack was achieved
      rather than silently fallen back from. }
    FListenFamily: TListenFamily;
    { Per-connection protocol, when a factory is set. A PARALLEL ARRAY for the
      same reason the TLS session is one: an interface field inside TConnection
      would make the record managed, breaking every bulk copy and memset in this
      unit. }
    FProtocols: array of IConnectionProtocol;
    { Streaming response state, keyed by slot: see the note in TConnection. }
    FStreamModes: array of TBodyMode;
    { HTTP's own per-connection state, keyed by slot. See TConnHttpState: the
      connection record itself is the core's now, so TLS state, file streaming
      and the three clocks live here. }
    FHttp: array of TConnHttpState;
    FStreamProducers: array of TBodyProduce;
    { THE PARKED RESULT, keyed by slot: what a worker or an outbound call
      produced for a connection whose protocol parked. The protocol picks it up
      through IProtocolHost.TakeParked when the reactor calls OnResume, so the
      outcome crosses the seam as a value (status + body) rather than the
      reactor building the response itself - which would bypass the protocol's
      serialiser and loss its framing. }
    FParkedStatus: array of Word;
    FParkedBody: array of string;
    FParkedReady: array of Boolean;
    { The reactor as an IProtocolHost, created on first use. Interface, so the
      reference is counted - and the host's back-pointer is a plain field, so
      there is no cycle. }
    FHost: IProtocolHost;
    FProtocolFactory: TProtocolFactory;
    { Bounce buffer for files served over TLS: sendfile is unusable there (it
      never enters user space, so it cannot be encrypted), so the body is read
      and written through here instead. 16 KiB matches the pool's large class. }
    FTlsFileBuf: array[0..16383] of Byte;
    { Credentials are fixed at boot. Empty CertPem with FTlsEnabled means
      generate a self-signed pair once, in-process. }
    FTlsEnabled: Boolean;
    FTlsCred: TTlsCredentials;
    { Owns the generated PEM for the reactor's life: FTlsCred's strings are copies,
      and the mbedTLS shim keeps its own parsed copy, so this exists only to make
      the ownership explicit. }
    FGeneratedCert: TSelfSignedCert;
    FOffload: TOffloadHook;
    { Outbound calls are driven by the CORE now (SubmitOutbound), so the reactor
      keeps no call table of its own. FOutbound is the hook that CREATES a call;
      the core owns it from there. }
    FOutbound: TOutboundHook;
    FFileHook: TFileHook;
    FWorkPool: TWorkPool;
    { The core-assigned index for the work pool's wake fd. -1 when unused. }
    FWorkExtIndex: Integer;
    { THE BUS. IBus, not TWorkerBus, because single-worker mode gets a LOCAL bus
      with no fd at all - and the FEATURE requires the same application code to
      work at `--workers 1` and `--workers N`. Nil in a plain test.
      FBusWorker is the same object when it IS a worker bus: only that kind has
      an fd to watch and an OnReadable to call. }
    FBus: IBus;
    FBusWorker: TWorkerBus;
    FBusExtIndex: Integer;
    { The scheduler the reactor drives. Work posted from any thread lands on the
      reactor thread at the start of each loop turn. Exposed to handlers via
      AsyncScheduler so futures can resolve onto the loop. }
    FBridge: TAsyncBridge;
    FOffloadThreads: Integer;
    FOffloadDirect: Boolean;
    FOnConn: TConnEvent;
    FTotalRequests: Int64;
    FRejected: Int64;
    { Requests whose handler raised. A non-zero count here means an app bug - or
      an oversize body - that was CONTAINED rather than allowed to kill the
      process. Worth exposing, because otherwise the only symptom is a closed
      connection. }
    FHandlerFailures: Int64;
    FRunning: Boolean;
    { Absolute millisecond deadline (GetTickCount64 base). 0 = run until Stop.
      Checked each loop turn, which the 100 ms Wait timeout already bounds. }
    FDeadlineMs: Int64;
    { Shutdown state. DrainedWhileActive counts connections closed with work in
      flight when the deadline expired, so an operator can tell a clean deploy
      from one that cut traffic off. }
    FShutdownPhase: TShutdownPhase;
    FShutdownDeadlineMs: Integer;
    FShutdownStartedMs: Int64;
    FDrainedWhileActive: Integer;
    { Set before Run. Settable rather than fixed so a test can use hundreds of
      milliseconds instead of ten seconds. }
    FHandshakeTimeoutMs: Integer;
    { Throttle for the sweep. Running it on every loop turn would be pointless
      work under load; running it only when the loop is idle would let a busy
      server never reap anything. Once a second is neither - and a test needs a
      short timeout to be observable in a short time, so the interval follows the
      timeout down. }
    FLastSweepMs: Int64;
    FSweepIntervalMs: Integer;
    FScratch: array[0..MaxHeaders - 1] of THeader;
    { ---- the hooks the core calls. HTTP's half of the loop. ---- }
    { A connection was accepted. Initialise HTTP's per-slot state, create the
      protocol, start TLS. The core has already set the fd, the slot index and
      TCP_NODELAY. }
    procedure CoreOnAccept(const AConn: PCoreConnection);
    { The connection is closing. Release HTTP's per-slot state; the core releases
      the buffers and pushes the slot back on the free list itself. }
    procedure CoreOnClose(const AConn: PCoreConnection);
    procedure CoreOnReadable(AConn: PCoreConnection);
    procedure CoreOnWritable(AConn: PCoreConnection);
    { Once per turn. False ends the loop. All of this unit's per-turn work. }
    function CoreOnTurn: Boolean;
    { Descriptors ran out or the table is full; the core closes the fd after
      this, so the reply is ours to write. }
    procedure CoreOnRefuse(AOwner: TReactorCore; AFd: Integer);
    { A registered external fd became ready - the offload pool's wake fd. }
    procedure CoreOnExternal(AIndex: Integer);
    { An outbound call finished; build its reply. }
    procedure CoreOnOutboundDone(ASlot: Integer; AState: TOutboundState;
      ATakeResultOk: Boolean; AStatus: Word; const ABody: string);
    procedure ReleaseSlot(ASlot: Integer);
    procedure CloseConnection(ASlot: Integer);
    { Reap connections that have gone quiet. Called only when Wait timed out with
      no events, so under load it costs nothing; at 10k idle connections it is
      one linear pass a few times a second. }
    procedure SweepTimeouts;
    procedure SetHandshakeTimeout(AValue: Integer);
    { One drain step while shutting down. Returns True when the reactor may exit.
      Splitting this out keeps Run readable and makes the policy testable in one
      place. }
    function DrainStep: Boolean;
    { Drive one turn of a protocol connection: read, hand the bytes over, queue
      whatever it wants to send. Used instead of the HTTP path when a factory is
      set - the reactor contributes no framing of its own. }
    procedure DriveProtocol(ASlot: Integer);
    { Act on what a protocol just returned: upgrade first, then queue its
      output, then close/park/keep reading. Shared by the read path and by the
      post-flush DRAIN, because both reach the same decision. }
    procedure ApplyProtocolAction(ASlot: Integer;
      const AAction: TProtocolAction);
    { The writable half: flush queued protocol output, then ask the protocol for
      more. Without this a protocol's SECOND response never reaches the socket -
      the first flushes and the connection then waits for a read that may never
      come. Found by the upgrade test, which saw the 101 but not the frame the
      replacement queued. }
    procedure DriveProtocolWritable(ASlot: Integer);
    { A connection that was PARKED (paPark) has something to say now: what it
      parked on completed. Ask the protocol to resume, queue whatever it
      produces, and re-arm interest. The mirror of DriveProtocol for a
      connection that is not being read. }
    procedure ResumeProtocol(ASlot: Integer);
    { Complete a paUpgrade: queue the OLD protocol's output, swap in the
      replacement, then queue the NEW protocol's output. Both must reach the
      socket and in that order - the 101 before the first frame. }
    procedure SwapProtocol(ASlot: Integer; const AOldOutput: TSlice);
    function QueueProtocolOutput(ASlot: Integer; const AOut: TSlice;
      ACloseAfter: Boolean): Boolean;
    function GetBridged: Int64;
    function GetWorkCompleted: Int64;
    function GetWorkRefused: Int64;
    { Drain finished offloaded work and answer the connections waiting on it. }
    procedure DrainWork;
    procedure OnReadable(ASlot: Integer);
    procedure OnWritable(ASlot: Integer);
    function ServeRequests(ASlot: Integer): Boolean;
    { THE DEFAULT PROTOCOL: an ordinary HTTP connection when the app set no
      ProtocolFactory. Phase 3 makes every connection a protocol - there is no
      built-in byte path left - so this is what an app that never mentions
      protocols gets. }
    function MakeHttpProtocol(AHost: IProtocolHost;
      ASlot: Integer): IConnectionProtocol;
    { Queue a file body for zero-copy streaming. Returns False when the file
      cannot be opened or its size overflows Content-Length. }
    function ServeFromFile(ASlot: Integer; const APath: string;
      AStatus: Word; const AContentType: string; AKeepAlive: Boolean): Boolean;
    function BuildResponse(ASlot: Integer; AStatus: Word; const ABody: string;
      AKeepAlive: Boolean): Boolean;
    { Serialise a TResponse. bmFixed writes head+body in one buffer (the measured
      fast path); bmStreaming queues the head and leaves the producer to be
      pulled by the write path. }
    function BuildResponseFrom(ASlot: Integer; var AResponse: TResponse;
      AKeepAlive: Boolean): Boolean;
    { Grow the read buffer one class, or False at the ceiling. }
    function GrowReadBuffer(P: PConnection): Boolean;
    { Create the slot's lifecycle if it has none. Per REQUEST, not per
      connection: TSubject is one-shot, so a lifecycle cannot serve two
      keep-alive requests and is freed at Finish instead of being reset. }
    function EnsureLifecycle(ASlot: Integer): TLifecycle;
    { Clear every field that describes a PENDING RESPONSE, before a new request
      is dispatched.

      This exists because FOUR bugs of one shape shipped: state initialised when
      a connection is accepted but not re-initialised when the connection is
      REUSED for the next keep-alive request. The signed WriteCap sentinel, the
      arena-exhausted crash, StreamDone never clearing, and a producer ignored
      unless Mode = bmStreaming were all this. Resetting in one named place
      makes the reuse contract explicit instead of relying on every branch of the
      response builder to remember. }
    procedure ResetResponseState(ASlot: Integer; P: PConnection);
    { Broadcast a stage if the slot still has a lifecycle. Null-safe so the
      default path costs one branch and a lifecycle is never a precondition for
      serving a request. }
    procedure AdvanceStage(ASlot: Integer; const AStage: TRequestStage);
    { Finish and release. Idempotent, so every close path can call it without
      checking first - which is what makes the completion invariant real. }
    procedure FinishLifecycle(ASlot: Integer);
    { Create/dispose the request's service scope. Both null-safe and idempotent. }
    function EnsureScope(ASlot: Integer): TServiceScope;
    procedure FinishScope(ASlot: Integer);
    { The connection scope above the request's. Lazily created. }
    { Start the TLS handshake for a freshly accepted connection. Nil/no-op when
      TLS is off, so the plaintext path allocates nothing. }
    procedure StartTls(ASlot: Integer);
    { Consult the outbound hook and, when it claims the request, register the
      call and arm its socket. Returns True when the connection has been parked
      in csWaiting - the caller must then stop touching it. }
    function TryOutbound(ASlot: Integer; const AReq: TRequest;
      const ARes: TParseResult): Boolean;
    { The outbound call itself is driven by the core; its completion arrives
      through CoreOnOutboundDone. }
    { Advance the handshake by exactly ONE step and re-arm interest accordingly.
      Returns True when the connection is ready (or plaintext) and the caller may
      continue; False when it has been parked, failed or closed. }
    function DriveTls(ASlot: Integer): Boolean;
    procedure CloseTls(ASlot: Integer);
    { TLS-AWARE I/O. Every read and write goes through these, which fall back to
      fpRecv/fpSend on a plaintext connection and to session.Read/Write once the
      handshake is done.

      This is the difference between TLS that works and TLS that merely
      negotiates: without it a connection completes a handshake and then sends
      PLAINTEXT, advertising encryption it does not provide. }
    function ConnRecv(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
    function ConnSend(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
    function EnsureConnScope(ASlot: Integer): TServiceScope;
    procedure FinishConnScope(ASlot: Integer);
    { Property accessors for the two handles that live in TRequestState now
      (EXTRACTION STEP 2). They forward, so the public surface is unchanged. }
    function GetOnStage: TStageObserver;
    procedure SetOnStage(const AValue: TStageObserver);
    function GetContainer: TServiceContainer;
    procedure SetContainer(const AValue: TServiceContainer);
    { Accessors for the four dispatch properties, which live on THttpDispatcher
      now (extraction step 3). They forward, so the public surface is unchanged. }
    function GetRouter: TRouter;
    procedure SetRouter(const AValue: TRouter);
    function GetMiddleware: TMiddlewareChain;
    procedure SetMiddleware(const AValue: TMiddlewareChain);
    function GetResponseHandler: TResponseHandler;
    procedure SetResponseHandler(const AValue: TResponseHandler);
    function GetContextHandler: TContextHandler;
    procedure SetContextHandler(const AValue: TContextHandler);
  public
    constructor Create(APort: Integer; AHandler: TRequestHandler);
    { HTTP's per-connection state for a slot. Never nil: the array is allocated
    with the table. }
  function HttpFor(P: PConnection): PConnHttp;
  { The connection record for a slot, from THE CORE's table. There is no second
    table: the core owns it, this unit only reads it. }
  function Conn(ASlot: Integer): PConnection;
  destructor Destroy; override;
    function Listen: Boolean;
    { Take over an ALREADY-BOUND, already-listening descriptor instead of
      creating one. Used by the cluster's shared-fd strategy, where the
      supervisor binds one socket before forking and every worker inherits it.
      The reactor does not own the descriptor; it only watches it. }
    function AdoptListener(AFd: Integer): Boolean;
    procedure Run;
    procedure Stop;
    { Attach the worker's bus. Its fd becomes an external the reactor watches, so
      a delivered event is dispatched by READINESS rather than polled, and its
      deferred queue is pumped once per turn.

      Optional: nil (the default, and the single-process case) costs one
      Assigned test per turn. The reactor does NOT take ownership - the caller
      owns the bus and must free it after Run returns. }
    procedure AttachBus(ABus: TWorkerBus);
    { Attach a LOCAL bus (single-worker mode): no fd, no readiness, just a deferred
      queue pumped once per turn. The same application code then works at
      --workers 1 and --workers N, which the FEATURE requires. }
    procedure AttachLocalBus(ABus: IBus);
    property Bus: IBus read FBus;
    property ConnCount: Integer read FConnCount;
    { The port actually bound. Differs from the requested port when 0 was given,
      in which case the kernel chose one - which is how tests avoid a fixed port. }
    property BoundPort: Integer read FBoundPort;
    { Dual-stack or the IPv4 fallback. Exposed so a test can assert the intended
      path rather than accept whatever happened. }
    property ListenFamily: TListenFamily read FListenFamily;
    property HighWater: Integer read FHighWater;
    property TotalRequests: Int64 read FTotalRequests;
    property Rejected: Int64 read FRejected;
    { Requests whose handler raised and were contained rather than allowed to
      kill the process. Exposed because otherwise the only symptom is a closed
      connection with no explanation. }
    property HandlerFailures: Int64 read FHandlerFailures;
    { Bytes of pooled buffer currently handed out. Properties cannot read
      another object's method directly, so these go through getters. }
    function GetBufferBytes: Int64;
    function GetBufferBlocks: Integer;
    property BufferBytes: Int64 read GetBufferBytes;
    property BufferBlocks: Integer read GetBufferBlocks;
    property OnConn: TConnEvent read FOnConn write FOnConn;
    { Observe each request's lifecycle. NIL on the default path, so a server that
      does not care pays one Assigned test per transition and no allocation. }
    property OnStage: TStageObserver read GetOnStage write SetOnStage;
    { The route table. NIL keeps the legacy direct-handler dispatch, so this is
      purely additive: an app that does not route is unaffected. When assigned,
      a route hit publishes rsMatched before rsHandling. }
    property Router: TRouter read GetRouter write SetRouter;
    { Middleware around the handler. Set BEFORE Listen: the chain is assembled
      once, and nil leaves the direct dispatch path untouched. }
    property Middleware: TMiddlewareChain read GetMiddleware write SetMiddleware;
    { Drive connections through an IConnectionProtocol instead of the built-in
      HTTP path. Set BEFORE Listen. Nil (the default) leaves every existing
      behaviour untouched, which is what makes this additive. }
    property ProtocolFactory: TProtocolFactory read FProtocolFactory
      write FProtocolFactory;
    { Optional service container. When assigned, each request gets its own scope,
      disposed at completion, and handlers receive it via TRequestContext.
      Nil keeps the no-DI path: no scope is created and nothing allocates. }
    property Container: TServiceContainer read GetContainer write SetContainer;
    { Enable TLS. Set BEFORE Run: credentials are read once at boot.
      A server with TLS enabled and an empty CertPem generates a self-signed pair
      in-process - supported, not a workaround. }
    property TlsEnabled: Boolean read FTlsEnabled write FTlsEnabled;
    property TlsCredentials: TTlsCredentials read FTlsCred write FTlsCred;
    { Set to route blocking work off the reactor thread. NIL means everything
      runs inline, which is the pre-offload behaviour. }
    property Offload: TOffloadHook read FOffload write FOffload;
    { Drive outbound calls without blocking. Consulted before Offload, so a route
      that wants the non-blocking path wins. }
    property Outbound: TOutboundHook read FOutbound write FOutbound;
    { When assigned, takes precedence over the string handler. }
    property ResponseHandler: TResponseHandler read GetResponseHandler
      write SetResponseHandler;
    { When assigned, takes precedence over ResponseHandler and receives the
      request's service scope plus any matched route params. }
    property ContextHandler: TContextHandler read GetContextHandler
      write SetContextHandler;
    { Set to serve static files with sendfile: the body goes from the page cache
      straight to the socket, so the file never enters process memory. }
    property FileHook: TFileHook read FFileHook write FFileHook;
    { Pool threads. Only consulted when Offload is set. }
    property OffloadThreads: Integer read FOffloadThreads write FOffloadThreads;
    { Read offloaded files with O_DIRECT, bypassing the page cache. Set before
      Run. Without it a warm-cache read measures memcpy rather than the disk. }
    property OffloadDirect: Boolean read FOffloadDirect write FOffloadDirect;
    { The scheduler to hand to any future or observable that must resolve ON THE
      REACTOR THREAD. Passing any other scheduler means continuations run on
      whichever thread settled them, mutating reactor state off-thread. }
    function AsyncScheduler: IAsyncScheduler;
    property AsyncBridged: Int64 read GetBridged;
    property WorkCompleted: Int64 read GetWorkCompleted;
    property WorkRefused: Int64 read GetWorkRefused;
    { Absolute GetTickCount64 deadline. 0 means run until Stop. }
    property DeadlineMs: Int64 read FDeadlineMs write FDeadlineMs;
    { How long in-flight requests may take to finish during shutdown. Set before
      Run; a policy, not a protocol constant. }
    property ShutdownDeadlineMs: Integer read FShutdownDeadlineMs
      write FShutdownDeadlineMs;
    property ShutdownPhase: TShutdownPhase read FShutdownPhase;
    { Connections closed with work in flight because the deadline expired. }
    property DrainedWhileActive: Integer read FDrainedWhileActive;
    { How long a TLS handshake may take before the connection is dropped. Set
      before Run; defaults to HandshakeTimeoutMs.

      Also drives the sweep interval, so a test can use hundreds of milliseconds
      and see the reaper act within a second rather than waiting ten. }
    property HandshakeTimeoutMs_: Integer read FHandshakeTimeoutMs
      write SetHandshakeTimeout;
  end;

{ Ask the running reactor to stop, and clear the request.

  Process-wide rather than per-instance because a SIGNAL HANDLER cannot reach an
  object: it needs a plain variable at a known address. The loop checks this once
  per turn, which the 100 ms Wait timeout bounds. }
procedure RequestStop;
procedure ClearStopRequest;

{ Usable size of a connection's write buffer, in bytes.

  UNIT-LEVEL and parameter-driven: it reads no reactor field, which is what the
  extraction's step 0 asks for
  (docs/design/server-http-reactor-extraction-plan.md). When the response
  serialiser moves to src/http, this travels with it.

  WriteCap stores a NEGATIVE value when the buffer was allocated directly
  rather than taken from the pool (a response larger than every pool class).
  Comparing that Integer against a PtrUInt byte count promotes it to a huge
  unsigned value and, under range checking, raises ERangeError - which killed
  the SECOND request on a connection while the first was fine, because the
  first short-circuited on WriteBuf = nil before the comparison ran. }
function WriteCapacity(P: PCoreConnection): PtrUInt;

implementation

var
  { Set from a signal handler, which runs on the reactor thread between bytecode
    instructions. A plain Boolean assignment is the only portable thing to do in
    a handler, and it is checked once per loop turn.

    The reactor owns this rather than the cluster because the reactor is what
    runs the loop: a stop flag the loop never reads is a stop flag that does
    nothing, which is exactly the bug that made SIGTERM hang. }
  GStopRequested: Boolean = False;

{ Ask the running reactor to stop. Safe to call from a signal handler. }
procedure RequestStop;
begin
  GStopRequested := True;
end;

procedure ClearStopRequest;
begin
  GStopRequested := False;
end;

constructor TReactor.Create(APort: Integer; AHandler: TRequestHandler);
var
  I: Integer;
begin
  inherited Create;
  FPort := APort;
  FBoundPort := APort;
  FHandshakeTimeoutMs := HandshakeTimeoutMs;
  FShutdownPhase := spRunning;
  FShutdownDeadlineMs := 5000;
  FShutdownStartedMs := 0;
  FDrainedWhileActive := 0;
  FSweepIntervalMs := 1000;
  FLastSweepMs := 0;
  { THE CORE OWNS THE LOOP: listener, table, free list, pool, multiplexer and
    the accept path. This unit registers hooks and owns HTTP. }
  FCore := TReactorCore.Create(APort);
  FCore.Config.AcceptBacklog := 4096;
  FCore.Config.ReserveFd := True;
  { Without Nagle disabled a small header segment waits for the peer's delayed
    ACK: measured on this codebase at 1,220 rps and 41 ms per request. }
  FCore.Config.TcpNoDelay := True;
  { 250 ms: at worst 4 wakeups a second while descriptors are exhausted, versus
    the 99% CPU busy-spin an immediate resume produced (measured twice). }
  FCore.Config.AcceptRetryMs := 250;
  FCore.OnAccept := CoreOnAccept;
  FCore.OnClose := CoreOnClose;
  FCore.OnReadable := CoreOnReadable;
  FCore.OnWritable := CoreOnWritable;
  FCore.OnTurn := CoreOnTurn;
  FCore.OnRefuse := CoreOnRefuse;
  FCore.OnExternal := CoreOnExternal;
  FCore.OnOutboundDone := CoreOnOutboundDone;
  { DELIBERATELY NOT FCore.ProtocolFactory. Protocols must stay behind this
    unit's TLS step; the core would drive them on raw ciphertext. }
  { -1: no external fd registered. An uninitialised 0 would compare equal to
    external index 0 if anything ever registered one, and dispatch the wrong
    event. Cheap to be explicit. }
  FWorkExtIndex := -1;
  FConnCount := 0;
  FHighWater := 0;
  FTotalRequests := 0;
  FRejected := 0;
  FHandlerFailures := 0;
  FRunning := False;
  FOffloadThreads := 4;
  FOffloadDirect := False;
  FWorkPool := nil;
  FOffload := nil;
  { Created eagerly: it is the scheduler every handler may need, and it costs one
    object. }
  FBridge := TAsyncBridge.Create;
  { One nil pointer per slot: 80 KB at 10,000 connections, and no subjects at
    all until a request actually arrives. }
  FRequestState := TRequestState.Create(ConnectionCount);
  { The dispatch cascade owns the handler shapes, the middleware chain and the
    response scratch, its 64 KiB arena included. Created here so the four
    properties can be set before Listen, which is where the chain is assembled. }
  FDispatcher := THttpDispatcher.Create(AHandler, FRequestState);
  FDefaultHandler := AHandler;
  SetLength(FTlsSessions, ConnectionCount);
  SetLength(FProtocols, ConnectionCount);
  SetLength(FHttp, ConnectionCount);
  SetLength(FStreamModes, ConnectionCount);
  SetLength(FStreamProducers, ConnectionCount);
  SetLength(FParkedStatus, ConnectionCount);
  SetLength(FParkedBody, ConnectionCount);
  SetLength(FParkedReady, ConnectionCount);
  for I := 0 to ConnectionCount - 1 do
  begin
    { fd 0 is STDIN: a zeroed FileFd would mean "stream standard input". }
    FHttp[I].FileFd := -1;
    FStreamModes[I] := bmEmpty;
    FStreamProducers[I] := nil;
    FParkedStatus[I] := 0;
    FParkedBody[I] := '';
    FParkedReady[I] := False;
  end;
  for I := 0 to ConnectionCount - 1 do
  begin
    FTlsSessions[I] := nil;
    FProtocols[I] := nil;
  end;
  FTlsEnabled := False;
end;

destructor TReactor.Destroy;
var
  I: Integer;
begin
  if FWorkPool <> nil then
    FWorkPool.Free;
  FBridge.Free;
  { Dropping the interface reference frees the host. Its back-pointer to this
    reactor is a plain field, so there is no cycle to leak. }
  FHost := nil;
  for I := 0 to ConnectionCount - 1 do
    if Conn(I)^.State <> csFree then
    begin
      if Conn(I)^.ReadBuf <> nil then
        FCore.Pool.Release(Conn(I)^.ReadBuf, Conn(I)^.ReadCap);
      if Conn(I)^.WriteBuf <> nil then
      begin
        { A NEGATIVE capacity means a direct allocation (a large response, or a
          protocol's output); anything else came from a pool class. }
        if Conn(I)^.WriteCap < 0 then
          FreeMem(Conn(I)^.WriteBuf)
        else
          FCore.Pool.Release(Conn(I)^.WriteBuf, Conn(I)^.WriteCap);
      end;
      fpClose(Conn(I)^.Fd);
      { CLEAR THE POINTERS. FCore.Free below walks the same table and calls its
        own ReleaseSlot, which returns any non-nil buffer to the pool again. Two
        releases of one block push the same address onto a free list twice, and
        the next two Acquires hand out the SAME memory to two connections - silent
        cross-connection corruption, not a crash. Clearing here is what makes the
        two passes independent. The leak gate cannot see this one: nothing is
        lost, it is double-freed. }
      Conn(I)^.ReadBuf := nil;
      Conn(I)^.WriteBuf := nil;
      Conn(I)^.ReadCap := 0;
      Conn(I)^.WriteCap := 0;
    end;
  { The listener and the EMFILE reserve belong to the core, which closes them in
    its own destructor. Closing them here would be a double close. }
  { PROTOCOLS FIRST, before the request state they ADOPT is freed. Since Phase
    2c a protocol's dispatcher and request state are the reactor's own (handed
    over by ApplyDispatch), so OnClosed - which calls FinishLifecycle - runs
    against FRequestState. Freeing it first was a use-after-free, which the
    range checker caught as ERangeError inside HttpRequestState.
    ReleaseSlot releases protocols on an ordinary close, but Destroy may run
    with connections still active - the leak gate caught exactly that: one
    protocol per unclosed connection, holding its own arena. Dropping the
    reference is what frees it, since this array owns it. }
  if FProtocols <> nil then
    for I := 0 to High(FProtocols) do
      if FProtocols[I] <> nil then
      begin
        FProtocols[I].OnClosed;
        FProtocols[I] := nil;
      end;
  { Lifecycles and scopes have their own backstops: TRequestState.Destroy
    finishes and disposes whatever a slot never closed. }
  FRequestState.Free;
  { The dispatcher owns the response scratch, and its destructor releases the
    last response's heap body - the same backstop this unit used to carry. }
  FDispatcher.Free;
  { The core owns the multiplexer, the pool, the listener and the table, so it
    frees them. LAST, after the per-slot interface arrays above are cleared, so a
    protocol's OnClosed never runs against a destroyed core. }
  FCore.Free;
  inherited;
end;

function TReactor.Listen: Boolean;
var
  Err: string;
  Fam: TListenFamily;
  Bound: Word;
begin
  Result := False;

  { DUAL-STACK, through the shared helper. The listener binds :: with V6ONLY
    off so it accepts IPv4 and IPv6 alike, and falls back to IPv4-only rather
    than refusing to start when IPv6 is unavailable. See NetListen for why the
    explicit V6ONLY matters: macOS defaults it the other way. }
  { BACKLOG 4096, not 1024. The accept queue is what absorbs a BURST: connections
    the kernel has completed but the reactor has not accepted yet. At 1024, a
    10,000-connection burst overflows it in the first tens of milliseconds and the
    kernel drops SYNs - which the client sees as a reset or a stall, and which
    looks exactly like a server that cannot cope even when it is only 70% busy.

    The kernel CLAMPS this to net.core.somaxconn (4096 here), so asking for more is
    pointless and asking for less is a self-inflicted limit. }
  { THE BIND IS THE CORE'S. It owns the listener and the multiplexer now, so it
    does the dual-stack bind, the set-non-blocking, the watch and the EMFILE
    reserve. The backlog is a policy, set through Config in the constructor.

    What stays here is HTTP's: the middleware chain and the TLS credentials,
    both of which are built once at boot rather than per request. }
  if not FCore.Listen then
  begin
    { The core cannot log - src/net is index 2 and src/log is index 5 - so it
      hands the reason up and this layer logs it once, with a level. }
    TLog.Error('bind failed', [LogField('port', IntToStr(FPort)),
      LogField('reason', FCore.LastError)]);
    Exit;
  end;
  FListenFamily := FCore.ListenFamily;
  FBoundPort := FCore.BoundPort;

  { BUILD THE MIDDLEWARE CHAIN ONCE, on the dispatcher. With no chain
    registered its call is nil and dispatch is a direct call, so the default
    path pays one Assigned test and nothing else. }
  FDispatcher.BuildChain;

  { SELF-SIGNED GENERATION, ONCE AT BOOT.

    Here rather than in StartTls because a 2048-bit key generation costs ~450 ms:
    doing it per connection would add half a second to every first request, and
    doing it lazily on first accept would stall the reactor thread it runs on. Boot
    is the only place where the cost is paid once and nobody is waiting.

    Generating here also turns a HARD FAILURE into a working server: previously
    enabling TLS with no certificate raised at Start and every connection died, so
    "just turn on TLS" - the common case for a developer - produced a server that
    accepted sockets and refused them all.

    An operator-supplied certificate always wins; this only fills a gap. }
  { A REACTOR IS A SERVER, always. Forcing the role here rather than trusting the
    caller fixes a bug whose symptom pointed nowhere near its cause: TTlsRole is
    (trClient, trServer), so Default(TTlsCredentials).Role is trClient. A reactor
    built with TlsEnabled := True and credentials left at their zero value ran a
    CLIENT session on an accepted socket and answered a TLS ClientHello with one
    of its own - "unexpected message" from curl AND from our own client, which
    looks exactly like a broken handshake or a bad certificate and is neither.
    ServerSettings already sets trServer, so only the direct construction path was
    affected; making it unconditional removes the distinction. }
  if FTlsEnabled then
    FTlsCred.Role := trServer;

  if FTlsEnabled and (FTlsCred.CertPem = '') then
  begin
    if not GenerateLocalhostCert(FGeneratedCert, Err) then
    begin
      TLog.Error('TLS: could not generate a self-signed certificate',
        [LogField('reason', Err)]);
      Exit;
    end;
    FTlsCred.CertPem := FGeneratedCert.CertPem;
    FTlsCred.KeyPem := FGeneratedCert.KeyPem;
    TLog.Warn('TLS: generated an EPHEMERAL self-signed certificate for '
      + 'localhost. It is not authenticated by anybody and changes on every '
      + 'restart - supply --tls-cert for anything a client must pin.');
  end;

  Result := True;
end;

function TReactor.AdoptListener(AFd: Integer): Boolean;
begin
  { The supervisor already bound and listened. Do not bind again: with N workers
    inheriting ONE descriptor, a second bind would fail (and, with SO_REUSEPORT,
    would create N separate listeners - the strategy we did NOT choose here).

    The core adopts it, so the listener and the reserve fd live in one place. }
  Result := FCore.AdoptListener(AFd);
  if not Result then
    Exit;
  FListenFamily := FCore.ListenFamily;
  FBoundPort := FCore.BoundPort;
end;

procedure TReactor.Stop;
begin
  { Idempotent by construction: the phase only moves forward, so a second
    SIGTERM (or a test calling Stop three times) changes nothing. }
  if FShutdownPhase <> spRunning then
    Exit;
  FShutdownPhase := spDraining;
  FShutdownStartedMs := Int64(GetTickCount64);
  { NOTHING ELSE HAPPENS HERE, and that is deliberate.

    Stop is called from a SIGNAL HANDLER and from other threads. Closing the
    listener here - which an earlier version did - is a data race: the reactor
    thread may be inside epoll_wait or AcceptAll, holding that fd in the event
    array it is walking. Closing the same fd concurrent with AcceptAll(2) is not
    "occasionally wrong", it is undefined: the fd can be reused by another
    accept, and the reactor then watches a descriptor it does not own.

    The symptom was intermittent and would have been miserable to diagnose from
    a bug report: 1 run in 5 hung, with no output. Found by repeating the leak
    gate five times.

    The listener is closed by the LOOP, on the reactor thread, the first turn it
    sees spDraining - which is the same rule the rest of this reactor follows:
    every reactor mutation happens on one thread. }
  { FRunning stays True: the loop must keep turning to finish what is in
    flight. Run exits on the phase, not on this flag. }
end;

procedure TReactor.SetHandshakeTimeout(AValue: Integer);
begin
  FHandshakeTimeoutMs := AValue;
  { The sweep must be able to observe a sub-second timeout; a fixed 1 s interval
    would make a 200 ms test take several seconds and look flaky. Bounded below
    so a pathological value cannot turn the sweep into a per-turn scan. }
  if AValue < 50 then
    FSweepIntervalMs := 50
  else if AValue > 1000 then
    FSweepIntervalMs := 1000
  else
    FSweepIntervalMs := AValue;
end;

procedure TReactor.DriveProtocolWritable(ASlot: Integer);
var
  P: PConnection;
  Sent: Integer;
  OutSlice: TSlice;
  Action: TProtocolAction;
begin
  P := Conn(ASlot);

  { Flush what is queued. }
  while P^.WriteLen > 0 do
  begin
    Sent := ConnSend(ASlot, P^.WriteBuf, P^.WriteLen);
    if Sent < 0 then
      Exit;   { would-block: come back on the next writable event }
    if Sent = 0 then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    if Sent < P^.WriteLen then
      Move((P^.WriteBuf + Sent)^, P^.WriteBuf^, P^.WriteLen - Sent);
    Dec(P^.WriteLen, Sent);
  end;

  { The buffer is drained, so ask the protocol for more. This is what makes a
    protocol able to answer more than once per connection. }
  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueProtocolOutput(ASlot, OutSlice, False) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    { Stay in csWriting and keep write interest armed for the next flush. }
    P^.State := csWriting;
    FCore.WantWrite(P);
    Exit;
  end;

  { CLOSE AFTER THE LAST BYTE IS FLUSHED. QueueProtocolOutput records the
    protocol's paClose decision in CloseAfterWrite, and without this check the
    connection would flush a "Connection: close" response and stay open for the
    next request the client never sends - an idle socket held until the reaper
    found it. The built-in path has the same check in OnWritable. }
  if HttpFor(P)^.CloseAfterWrite then
  begin
    CloseConnection(ASlot);
    Exit;
  end;

  { A PIPELINED REQUEST MAY ALREADY BE BUFFERED IN THE PROTOCOL. After the
    first response is flushed there may be a second complete request sitting in
    the protocol's own buffer, and no further readable event will arrive for
    bytes that were already read - so without this drain the second request sat
    there forever. Measured as one lifecycle for two pipelined requests.

    OnData with an EMPTY slice is the drain the seam's contract already
    promises ("may be called with no new bytes arriving"). paContinue means the
    protocol consumed what it had and wants more; anything else is a real
    action, which ApplyProtocolAction handles exactly as the read path does. }
  Action := FProtocols[ASlot].OnData(SliceEmpty);
  if Action <> paContinue then
  begin
    HttpFor(P)^.RequestStartMs := 0;
    ApplyProtocolAction(ASlot, Action);
    Exit;
  end;

  { Nothing left: back to reading. Re-arm read interest, which is what the
    protocol path needs after every flush. }
  P^.State := csReading;
  FCore.WantRead(P);
end;

procedure TReactor.SwapProtocol(ASlot: Integer; const AOldOutput: TSlice);
var
  P: PConnection;
  Next: IConnectionProtocol;
  NewOutput: TSlice;
begin
  P := Conn(ASlot);

  { The old protocol's parting output - a 101 response, for WebSocket. Queued
    through the write buffer so it is flushed before anything the replacement
    produces. }
  if AOldOutput.Len > 0 then
  begin
    if not QueueProtocolOutput(ASlot, AOldOutput, False) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
  end;

  { THE SWAP. TakeUpgrade already released the old protocol's reference, so the
    assignment below is the only owner; assigning over it frees the old one. }
  Next := FProtocols[ASlot].TakeUpgrade;
  FProtocols[ASlot].OnClosed;
  FProtocols[ASlot] := Next;

  if FProtocols[ASlot] = nil then
  begin
    { An upgrade with no replacement is a protocol that finished. Closing is
      correct; swapping in nil would crash on the next byte. }
    CloseConnection(ASlot);
    Exit;
  end;

  { The replacement may have output ready immediately - a greeting frame, for
    instance.

    DO NOT TAKE IT YET WHEN THE OLD OUTPUT IS STILL QUEUED. An earlier version
    called TakeOutput here and then returned without queueing it, which consumed
    the replacement's first frame and dropped it: the client saw the 101 and then
    nothing. TakeOutput is one-shot, so calling it "to see if there is anything"
    is destructive.

    With old output pending, DriveProtocolWritable asks on the next writable turn
    - after flushing - which is the right moment anyway. }
  if AOldOutput.Len = 0 then
  begin
    NewOutput := FProtocols[ASlot].TakeOutput;
    if NewOutput.Len > 0 then
    begin
      if not QueueProtocolOutput(ASlot, NewOutput, False) then
      begin
        CloseConnection(ASlot);
        Exit;
      end;
    end;
  end;

  P^.State := csWriting;
  FCore.WantWrite(P);

  { KNOWN GAP, stated rather than hidden: bytes that arrived in the SAME read as
    the upgrade request are held by the OLD protocol and are lost when it is
    freed. The seam has no "hand your unread bytes over" method, so a client
    that pipelines its first frame behind the upgrade request has that frame
    dropped. Real clients wait for the 101, so it is not hit in practice - but
    it is a seam defect, and the fix belongs on IConnectionProtocol, not here. }
end;

procedure TReactor.DriveProtocol(ASlot: Integer);
var
  P: PConnection;
  N: Integer;
  Action: TProtocolAction;
  OutSlice: TSlice;
  Buf: array[0..16383] of Byte;
begin
  P := Conn(ASlot);
  if FProtocols[ASlot] = nil then
    Exit;

  N := ConnRecv(ASlot, @Buf[0], SizeOf(Buf));
  if N = 0 then
  begin
    { EOF: the peer is gone. }
    CloseConnection(ASlot);
    Exit;
  end;
  if N < 0 then
    Exit;   { would-block; the next readable event continues }

  { THE TWO CLOCKS, on the protocol path too. SweepTimeouts reads them for
    every connection, and until now only the built-in read path set them - so a
    protocol-only server (which Phase 3 makes every server) would have had an
    idle reaper and a slowloris guard that never fired. LastActiveMs is when
    bytes last arrived; RequestStartMs is when the FIRST byte of the current
    request arrived and is cleared once the request is answered. }
  HttpFor(P)^.LastActiveMs := Int64(GetTickCount64);
  if HttpFor(P)^.RequestStartMs = 0 then
    HttpFor(P)^.RequestStartMs := HttpFor(P)^.LastActiveMs;

  Action := FProtocols[ASlot].OnData(SliceOf(@Buf[0], PtrUInt(N)));

  { The request is answered (or handed off): the slowloris clock stops until
    the next request's first byte. paContinue means the request is STILL
    ARRIVING, which is exactly the client the header budget exists to catch. }
  if Action <> paContinue then
    HttpFor(P)^.RequestStartMs := 0;

  ApplyProtocolAction(ASlot, Action);
end;

procedure TReactor.ApplyProtocolAction(ASlot: Integer;
  const AAction: TProtocolAction);
var
  P: PConnection;
  OutSlice: TSlice;
begin
  P := Conn(ASlot);

  { THE UPGRADE MUST BE HANDLED BEFORE THE GENERIC OUTPUT PATH.

    This is a bug I introduced and the socket test caught: taking output first
    and returning meant paUpgrade - which by definition also produces output, the
    101 response - never reached the swap. The client received "switching" and
    then sat on a connection still driven by the OLD protocol.

    Order here: queue the old protocol's output, swap, then queue the new
    protocol's output. Both have to reach the socket, in that order. }
  if AAction = paUpgrade then
  begin
    OutSlice := FProtocols[ASlot].TakeOutput;
    SwapProtocol(ASlot, OutSlice);
    Exit;
  end;

  { Output FIRST, whatever the action: a protocol that answers and then closes
    must have its answer flushed before the fd goes. }
  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueProtocolOutput(ASlot, OutSlice, AAction = paClose) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    P^.State := csWriting;
    FCore.WantWrite(P);
    Exit;
  end;

  { paUpgrade already returned above; the arm is listed so -Sew's exhaustive
    check passes and so a reader sees every action accounted for in one place. }
  case AAction of
    paClose:
      CloseConnection(ASlot);
    paPark:
      begin
        { Parked on a worker, an upstream call or a file: the reactor owns that
          completion, so it stops watching the socket until it wakes. }
        P^.State := csWaiting;
        FCore.Unwatch(P);
      end;
    paUpgrade, paContinue, paRespond:
      ;
  end;
end;

procedure TReactor.ResumeProtocol(ASlot: Integer);
var
  P: PConnection;
  R: IResumableProtocol;
  Action: TProtocolAction;
  OutSlice: TSlice;
begin
  P := Conn(ASlot);
  if (P = nil) or (P^.State = csFree) then
    Exit;
  if FProtocols[ASlot] = nil then
    Exit;

  { A PROTOCOL THAT NEVER PARKS has no resume entry point and nothing to say:
    the parked result belongs to a protocol that asked for the park. }
  if not Supports(FProtocols[ASlot], IResumableProtocol, R) then
    Exit;

  Action := R.OnResume;

  { A RESUMED PROTOCOL MAY UPGRADE OR CLOSE. The same order as DriveProtocol:
    the upgrade is completed before the generic output path, because paUpgrade
    also produces output (the response) and taking output first would consume it
    and never reach the swap. }
  if Action = paUpgrade then
  begin
    OutSlice := FProtocols[ASlot].TakeOutput;
    SwapProtocol(ASlot, OutSlice);
    Exit;
  end;

  { Output first, whatever the action: a protocol that answers and then closes
    must have its answer flushed before the fd goes. }
  OutSlice := FProtocols[ASlot].TakeOutput;
  if OutSlice.Len > 0 then
  begin
    if not QueueProtocolOutput(ASlot, OutSlice, Action = paClose) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    P^.State := csWriting;
    FCore.WantWrite(P);
    Exit;
  end;

  case Action of
    paClose:
      CloseConnection(ASlot);
    paPark:
      begin
        { It parked AGAIN - a streamed body that is not ready yet, for instance.
          Stay unwatched until whatever it waits for completes. }
        P^.State := csWaiting;
        FCore.Unwatch(P);
      end;
    paUpgrade, paContinue, paRespond:
      begin
        { Nothing more to say right now, and the connection was parked mid-
          request: re-arm the READ so the next pipelined request is served. }
        P^.State := csReading;
        FCore.WantRead(P);
      end;
  end;
end;

procedure TReactor.SweepTimeouts;
var
  I: Integer;
  Now64: Int64;
  P: PConnection;
begin
  Now64 := Int64(GetTickCount64);
  for I := 0 to ConnectionCount - 1 do
  begin
    P := Conn(I);
    if P^.State = csFree then
      Continue;
    { Never reap mid-write: an in-flight response must be flushed. }
    if P^.State <> csReading then
      Continue;

    { TLS HANDSHAKE DEADLINE. Checked FIRST, because a connection mid-handshake
      has not started a request: RequestStartMs is still 0, so the slowloris
      guard below cannot see it, and DriveTls keeps refreshing LastActiveMs so
      the idle reaper cannot either. Without this the connection is immortal,
      holding a descriptor and the session's buffers.

      HandshakeDeadlineMs is 0 for a plaintext connection and is cleared when the
      handshake completes, so this is one comparison on a path that is already
      walking every slot. }
    if (HttpFor(P)^.HandshakeDeadlineMs <> 0) and
       (HttpFor(P)^.TlsState = tlsHandshake) and
       (Now64 - HttpFor(P)^.HandshakeDeadlineMs > FHandshakeTimeoutMs) then
    begin
      CloseConnection(I);
      Continue;
    end;

    { Slowloris guard: a request that has STARTED but not completed within the
      header budget is dropped, however slowly it trickles. }
    if (HttpFor(P)^.RequestStartMs <> 0) and
       (Now64 - HttpFor(P)^.RequestStartMs > HeaderTimeoutMs) then
    begin
      CloseConnection(I);
      Continue;
    end;

    { Keep-alive idle reaper. }
    if Now64 - HttpFor(P)^.LastActiveMs > IdleTimeoutMs then
      CloseConnection(I);
  end;
end;

function TReactor.GetBufferBytes: Int64;
begin
  Result := FCore.Pool.Outstanding;
end;

function TReactor.AsyncScheduler: IAsyncScheduler;
begin
  Result := FBridge.Scheduler;
end;

function TReactor.GetBridged: Int64;
begin
  Result := FBridge.Drains;
end;

function TReactor.GetWorkCompleted: Int64;
begin
  if FWorkPool = nil then
    Result := 0
  else
    Result := FWorkPool.Completed;
end;

function TReactor.GetWorkRefused: Int64;
begin
  if FWorkPool = nil then
    Result := 0
  else
    Result := FWorkPool.Refused;
end;

procedure TReactor.DrainWork;
var
  Outcome: TWorkOutcome;
  P: PConnection;
begin
  if FWorkPool = nil then
    Exit;
  { Clear the eventfd first: it is level-triggered, so a completion that arrives
    while we are draining must re-arm it, and reading before draining achieves
    that. }
  FWorkPool.DrainWake;

  while FWorkPool.Take(Outcome) do
  begin
    { The slot may have been closed while the work was in flight (client gone,
      or the idle sweep reaped it). Answering a freed slot would corrupt
      whatever connection now owns it. }
    if (Outcome.Slot < 0) or (Outcome.Slot >= ConnectionCount) then
      Continue;
    P := Conn(Outcome.Slot);
    if P^.State <> csWaiting then
      Continue;

    { A PARKED PROTOCOL ANSWERS THROUGH ITSELF. Stow the outcome where the
      protocol's TakeParked will find it and let OnResume serialise it, so the
      response is framed by the ONE serialiser - building it here would bypass
      the protocol's sink and lose its framing entirely. }
    if FProtocols[Outcome.Slot] <> nil then
    begin
      FParkedStatus[Outcome.Slot] := Outcome.Status;
      FParkedBody[Outcome.Slot] := Outcome.Body;
      FParkedReady[Outcome.Slot] := True;
      ResumeProtocol(Outcome.Slot);
      Continue;
    end;

    { Only now is the lifecycle certainly the one that submitted this work: a
      slot in csWaiting cannot have begun a new request, because ServeRequests is
      not called while waiting. Advancing before the state guard would publish a
      stage onto a recycled slot's lifecycle. }
    if BuildResponse(Outcome.Slot, Outcome.Status, Outcome.Body, True) then
    begin
      AdvanceStage(Outcome.Slot, rsResponded);
      P^.State := csWriting;
      FCore.WantWrite(P);
    end
    else
    begin
      { The derived body did not fit the write buffer. Close rather than send a
        truncated response that lies about its Content-Length. }
      CloseConnection(Outcome.Slot);
    end;
  end;
end;

function TReactor.GetBufferBlocks: Integer;
begin
  Result := FCore.Pool.BlocksLive;
end;

procedure TReactor.ResetResponseState(ASlot: Integer; P: PConnection);
begin
  { EXTRACTION STEP 1: the connection/HTTP-state half is in HttpRespond. The
    per-slot stream arrays are the reactor's, so they are cleared here. }
  HttpRespond.ResetResponseState(P, HttpFor(P));
  FStreamProducers[ASlot] := nil;
  FStreamModes[ASlot] := bmEmpty;
end;

function TReactor.EnsureLifecycle(ASlot: Integer): TLifecycle;
begin
  Result := FRequestState.EnsureLifecycle(ASlot);
end;

procedure TReactor.AdvanceStage(ASlot: Integer; const AStage: TRequestStage);
begin
  FRequestState.AdvanceStage(ASlot, AStage);
end;

procedure TReactor.FinishLifecycle(ASlot: Integer);
begin
  FRequestState.FinishLifecycle(ASlot);
end;

{ Create the request's service scope if a container is configured.

  Nil when it is not: an app that uses no DI must pay nothing, the same rule
  EnsureLifecycle follows for the observer. The scope is per SLOT because a slot
  is reused by many connections and a scope serves exactly one request. }
{ Begin TLS on a freshly accepted connection.

  Does NOT handshake here: it creates the session and arms read interest. The
  handshake advances one step per readiness event in DriveTls, because a blocking
  handshake on a non-blocking fd is a CPU spin (see NetTls). }
{ The outbound call is driven by the core from here on; the reactor only supplies
  the hook that creates it. }
function TReactor.TryOutbound(ASlot: Integer; const AReq: TRequest;
  const ARes: TParseResult): Boolean;
var
  Call: IOutboundCall;
  Idx: Integer;
  P: PConnection;
  Start, Left: Integer;
begin
  Result := False;
  if not Assigned(FOutbound) then
    Exit;

  Call := nil;
  if not FOutbound(AReq, Call) then
    Exit;
  if Call = nil then
    Exit;

  { Consume the request NOW, exactly as the offload path does: the answer comes
    back later and must not be re-parsed when the next bytes arrive. }
  P := Conn(ASlot);
  Start := Integer(ARes.Consumed);
  Left := P^.ReadLen - Start;
  if Left > 0 then
    Move((P^.ReadBuf + Start)^, P^.ReadBuf^, Left);
  P^.ReadLen := Left;
  HttpFor(P)^.RequestStartMs := 0;

  { THE CORE DRIVES IT. SubmitOutbound claims an outbound slot, parks the
    connection in ccWaiting, un-watches the inbound socket, steps the call once
    so it has a descriptor, and arms that descriptor. All of that used to be
    hand-rolled here - and the hand-rolled version shipped a bug where a
    freshly created call had no socket yet, so nothing was watched and the client
    hung until it timed out. The core's version does the Step first.

    False means the outbound table is full: fail closed with 503 rather than
    growing, because an unbounded queue of pending upstream calls is an OOM with
    a nicer name. }
  if not FCore.SubmitOutbound(ASlot, Call) then
  begin
    P^.WaitingOutbound := False;
    if BuildResponse(ASlot, Status503ServiceUnavailable,
      'Service Unavailable' + #10, False) then
    begin
      AdvanceStage(ASlot, rsResponded);
      P^.State := csWriting;
      FCore.WantWrite(P);
    end
    else
      FCore.Close(ASlot);
  end;
  Result := True;
end;


{ ---- the protocol host ----------------------------------------------------

  The loop's machinery, reached through IProtocolHost. Each method is a LIFT of
  what ServeRequests already did inline, so the behaviour is unchanged while the
  caller becomes a protocol instead of the built-in path. }

function TReactorHost.ParkOnWork(ASlot: Integer; const APath: string;
  ABusyMs: Integer): Boolean;
var
  P: PConnection;
begin
  Result := False;
  if (Reactor = nil) or (Reactor.FWorkPool = nil) then
    Exit;
  P := Reactor.Conn(ASlot);
  if P = nil then
    Exit;
  if not Reactor.FWorkPool.Submit(ASlot, APath, ABusyMs) then
    Exit;
  { csWaiting is what tells the sweep and OnReadable to leave this connection
    alone until DrainWork has the outcome. }
  P^.State := csWaiting;
  Result := True;
end;

function TReactorHost.ParkOnOutbound(ASlot: Integer;
  ACall: IOutboundCall): Boolean;
var
  P: PConnection;
begin
  Result := False;
  if (Reactor = nil) or (ACall = nil) then
    Exit;
  P := Reactor.Conn(ASlot);
  if P = nil then
    Exit;
  { The core claims an outbound slot, parks the connection, steps the call once
    and arms its descriptor. False means the outbound table is full. }
  if not Reactor.FCore.SubmitOutbound(ASlot, ACall) then
  begin
    P^.WaitingOutbound := False;
    Exit;
  end;
  Result := True;
end;

function TReactorHost.ParkOnFile(ASlot: Integer; const APath: string;
  AStatus: Word; const AContentType: string): Boolean;
begin
  { NOT YET - Phase 2c step 4. The file body becomes a bounded-buffer producer
    driven through the protocol's TakeOutput, which is what removes sendfile
    and FTlsFileBuf. Until then a protocol asking to park on a file is refused
    and answers 503 rather than parking on something nobody drives. }
  Result := False;
end;

function TReactorHost.TakeParked(ASlot: Integer; out AStatus: Word;
  out ABody: string): Boolean;
begin
  { ONE TAKE PER PARK. The flag is cleared here so a second OnResume cannot
    answer the same parked request twice - the reactor would then have sent two
    responses for one request on a keep-alive connection. }
  AStatus := 0;
  ABody := '';
  Result := False;
  if Reactor = nil then
    Exit;
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit;
  if not Reactor.FParkedReady[ASlot] then
    Exit;
  Reactor.FParkedReady[ASlot] := False;
  AStatus := Reactor.FParkedStatus[ASlot];
  ABody := Reactor.FParkedBody[ASlot];
  Reactor.FParkedBody[ASlot] := '';
  Result := True;
end;

procedure TReactorHost.CountRequest(ASlot: Integer; ARejected: Boolean);
var
  P: PConnection;
begin
  if Reactor = nil then
    Exit;
  if ARejected then
  begin
    { A rejected request is counted and NOT served: it never reached a handler,
      so only the rejection counter moves. }
    Inc(Reactor.FRejected);
    Exit;
  end;
  Inc(Reactor.FTotalRequests);
  P := Reactor.Conn(ASlot);
  if P <> nil then
    Inc(Reactor.HttpFor(P)^.RequestsServed);
end;

procedure TReactorHost.NoteHandlerFailure;
begin
  { The protocol already contained the exception - one connection's handler must
    not take the process down. The COUNT is the loop's, because that is where an
    operator (and the test suite) reads it. }
  if Reactor <> nil then
    Inc(Reactor.FHandlerFailures);
end;


procedure TReactor.StartTls(ASlot: Integer);
var
  P: PConnection;
  St: TTlsStep;
begin
  P := Conn(ASlot);
  if not FTlsEnabled then
  begin
    HttpFor(P)^.TlsState := tlsPlain;
    Exit;
  end;
  FTlsSessions[ASlot] := NewTlsSession;
  HttpFor(P)^.TlsState := tlsHandshake;
  try
    St := FTlsSessions[ASlot].Start(FTlsCred, P^.Fd);
  except
    { A session that cannot even start is a per-connection failure, not a reason
      to take the server down. Close it and count it. }
    HttpFor(P)^.TlsState := tlsFailed;
    CloseTls(ASlot);
    CloseConnection(ASlot);
    Exit;
  end;
  case St of
    tsDone:
      begin
        HttpFor(P)^.TlsState := tlsReady;
        { Usable: the budget no longer applies. }
        HttpFor(P)^.HandshakeDeadlineMs := 0;
      end;
    tsWantRead, tsWantWrite: HttpFor(P)^.TlsState := tlsHandshake;
    tsFailed:
      begin
        HttpFor(P)^.TlsState := tlsFailed;
        CloseTls(ASlot);
        CloseConnection(ASlot);
      end;
  end;
end;

{ One handshake step, then re-arm interest to match what it asked for.

  Returns False when the caller must STOP touching the connection: it has been
  parked for more handshake, closed, or failed. True means the connection is
  usable and the caller may proceed with the read/write it was going to do. }
function TReactor.DriveTls(ASlot: Integer): Boolean;
var
  P: PConnection;
  St: TTlsStep;
begin
  Result := False;
  P := Conn(ASlot);
  if HttpFor(P)^.TlsState = tlsPlain then
    Exit(True);
  if HttpFor(P)^.TlsState = tlsReady then
    Exit(True);
  if HttpFor(P)^.TlsState <> tlsHandshake then
    Exit(False);
  if FTlsSessions[ASlot] = nil then
    Exit(False);

  St := FTlsSessions[ASlot].Step;   { ONE call. Never a loop. }

  case St of
    tsDone:
      begin
        HttpFor(P)^.TlsState := tlsReady;
        HttpFor(P)^.LastActiveMs := Int64(GetTickCount64);
        { Usable: the budget no longer applies. }
        HttpFor(P)^.HandshakeDeadlineMs := 0;
        Result := True;
      end;
    tsWantRead:
      begin
        HttpFor(P)^.LastActiveMs := Int64(GetTickCount64);
        FCore.WantRead(P);
      end;
    tsWantWrite:
      begin
        HttpFor(P)^.LastActiveMs := Int64(GetTickCount64);
        FCore.WantWrite(P);
      end;
    tsFailed:
      begin
        if FTlsSessions[ASlot] <> nil then
          TLog.Error('TLS step failed',
            [LogField('reason', FTlsSessions[ASlot].LastError)]);
        HttpFor(P)^.TlsState := tlsFailed;
        CloseTls(ASlot);
        CloseConnection(ASlot);
      end;
  end;
end;

procedure TReactor.CloseTls(ASlot: Integer);
begin
  if FTlsSessions = nil then
    Exit;
  if FTlsSessions[ASlot] <> nil then
  begin
    { Best effort: the peer may already be gone. }
    try
      FTlsSessions[ASlot].Close;
    except
    end;
    FTlsSessions[ASlot] := nil;
  end;
end;

{ The only place a connection's bytes are read.

  Plaintext takes the direct path and costs one comparison. Under TLS the session
  owns the framing, so there is no raw socket access at all once it is ready.

  Returns the same shape as fpRecv: >0 bytes, 0 on clean EOF, -1 on would-block
  or error, with fpgeterrno set so the caller's existing branches still work. }
function TReactor.GetOnStage: TStageObserver;
begin
  Result := FRequestState.Observer;
end;

procedure TReactor.SetOnStage(const AValue: TStageObserver);
begin
  FRequestState.Observer := AValue;
end;

function TReactor.GetContainer: TServiceContainer;
begin
  Result := FRequestState.Container;
end;

procedure TReactor.SetContainer(const AValue: TServiceContainer);
begin
  FRequestState.Container := AValue;
end;

{ The four dispatch properties forward to the dispatcher (extraction step 3).
  The public surface of this class is unchanged by the extraction. }

function TReactor.GetRouter: TRouter;
begin
  Result := FDispatcher.Router;
end;

procedure TReactor.SetRouter(const AValue: TRouter);
begin
  FDispatcher.Router := AValue;
end;

function TReactor.GetMiddleware: TMiddlewareChain;
begin
  Result := FDispatcher.Middleware;
end;

procedure TReactor.SetMiddleware(const AValue: TMiddlewareChain);
begin
  FDispatcher.Middleware := AValue;
end;

function TReactor.GetResponseHandler: TResponseHandler;
begin
  Result := FDispatcher.ResponseHandler;
end;

procedure TReactor.SetResponseHandler(const AValue: TResponseHandler);
begin
  FDispatcher.ResponseHandler := AValue;
end;

function TReactor.GetContextHandler: TContextHandler;
begin
  Result := FDispatcher.ContextHandler;
end;

procedure TReactor.SetContextHandler(const AValue: TContextHandler);
begin
  FDispatcher.ContextHandler := AValue;
end;

function TReactor.MakeHttpProtocol(AHost: IProtocolHost;
  ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  { The ordinary HTTP protocol, for an app that never set a ProtocolFactory.

    NO HANDLER IS PASSED. The protocol's own dispatcher is only a placeholder:
    ApplyDispatch in CoreOnAccept replaces it with the reactor's SHARED one,
    which already carries every handler shape the app configured - so the
    dispatcher the protocol actually runs on has the real handlers. The default
    reactor handler (FDefaultHandler, a TRequestHandler) is a different shape
    from the response handler the constructor expects, and passing it would be
    a type error rather than a behaviour. }
  P := THttpProtocol.Create(DefaultParseLimits, nil);
  { Host and slot, so a park/count request names its own connection - the same
    binding the test makers do. }
  P.Host := AHost;
  P.Slot := ASlot;
  Result := P;
end;

function TReactor.HttpFor(P: PConnection): PConnHttp;
begin
  { Keyed on the slot index, which the accept path sets. Guarded because a
    zeroed record would read slot 0 and silently share another connection's
    state - worse than a crash. }
  if (P = nil) or (P^.Slot < 0) or (P^.Slot >= ConnectionCount) then
    Exit(@FHttp[0]);
  Result := @FHttp[P^.Slot];
end;

function TReactor.Conn(ASlot: Integer): PConnection;
begin
  { One funnel for every table access in this unit. Today it points at the local
    table; the migration's last step changes this one line to ask the core. }
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit(nil);
  Result := FCore.ConnectionAt(ASlot);
end;

function TReactor.ConnRecv(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
var
  P: PConnection;
  St: TTlsStep;
  Count: Integer;
begin
  P := Conn(ASlot);
  if HttpFor(P)^.TlsState <> tlsReady then
  begin
    { Plaintext, OR not yet handshaken. A caller that reaches here mid-handshake
      is a bug, but reading raw bytes then would be worse than refusing. }
    if HttpFor(P)^.TlsState <> tlsPlain then
      Exit(0);
    Exit(fpRecv(P^.Fd, ABuf, ALen, 0));
  end;

  Count := 0;
  St := FTlsSessions[ASlot].Read(ABuf, ALen, Count);
  case St of
    tsDone: Result := Count;
    tsWantRead, tsWantWrite:
      begin
        { Report would-block the way the plaintext path does, so the caller's
          EAGAIN branch needs no special case. }
        Result := -1;
        errno := ESysEAGAIN;
      end;
  else
    Result := 0;   { failure reads as EOF: the caller closes }
  end;
end;

function TReactor.ConnSend(ASlot: Integer; ABuf: Pointer; ALen: Integer): Integer;
var
  P: PConnection;
  St: TTlsStep;
  Count: Integer;
begin
  P := Conn(ASlot);
  if HttpFor(P)^.TlsState <> tlsReady then
  begin
    if HttpFor(P)^.TlsState <> tlsPlain then
      Exit(-1);
    Exit(fpSend(P^.Fd, ABuf, ALen, 0));
  end;

  Count := 0;
  St := FTlsSessions[ASlot].Write(ABuf, ALen, Count);
  case St of
    tsDone: Result := Count;
    tsWantRead, tsWantWrite:
      begin
        Result := -1;
        errno := ESysEAGAIN;
      end;
  else
    Result := -1;   { a write failure must not look like success }
  end;
end;

function TReactor.EnsureConnScope(ASlot: Integer): TServiceScope;
begin
  Result := FRequestState.EnsureConnScope(ASlot);
end;

procedure TReactor.FinishConnScope(ASlot: Integer);
begin
  FRequestState.FinishConnScope(ASlot);
end;

function TReactor.EnsureScope(ASlot: Integer): TServiceScope;
begin
  Result := FRequestState.EnsureScope(ASlot);
end;

procedure TReactor.FinishScope(ASlot: Integer);
begin
  FRequestState.FinishScope(ASlot);
end;

procedure TReactor.ReleaseSlot(ASlot: Integer);
begin
  { The close funnel is the CORE's now: it unwatches the fd, closes it, calls
    CoreOnClose (HTTP's per-slot cleanup), releases the pooled buffers and pushes
    the slot back on the free list. Doing any of that here as well would be a
    double free. }
  FCore.Close(ASlot);
end;

procedure TReactor.CloseConnection(ASlot: Integer);
begin
  { Idempotent in the core: a slot already free is a no-op. CoreOnClose fires
    FOnConn(False), so it must not be fired again here. }
  FCore.Close(ASlot);
end;


procedure TReactor.CoreOnAccept(const AConn: PCoreConnection);
var
  Slot: Integer;
  Host: TReactorHost;
  Hooks: IHttpHooks;
begin
  Slot := AConn^.Slot;

  { The core has already accepted the fd, set it non-blocking, applied
    TCP_NODELAY from Config, assigned the slot and adopted the record. What is
    left is HTTP's: the per-slot state, the protocol, and TLS. }
  FHttp[Slot] := Default(TConnHttpState);
  { -1, not 0. fd 0 is STDIN, and a zeroed FileFd would mean "stream standard
    input". }
  FHttp[Slot].FileFd := -1;
  FHttp[Slot].LastActiveMs := Int64(GetTickCount64);
  { The handshake budget starts HERE, at accept, and is never refreshed: a TLS
    connection gets a fixed window to become usable. 0 means TLS is off, so the
    comparison in the sweep never fires. }
  if FTlsEnabled then
    FHttp[Slot].HandshakeDeadlineMs := FHttp[Slot].LastActiveMs
  else
    FHttp[Slot].HandshakeDeadlineMs := 0;
  FStreamProducers[Slot] := nil;
  FStreamModes[Slot] := bmEmpty;

  Inc(FConnCount);
  if FConnCount > FHighWater then
    FHighWater := FConnCount;

  { A PROTOCOL, ALWAYS. Phase 3: there is no built-in byte path left, so every
    connection is a protocol - the app's factory if it set one, and an ordinary
    HTTP protocol if it did not. Created after the fd is known and before any
    byte arrives.

    The HOST is the reactor's own, created on first use: it is what a protocol
    asks for a worker, an outbound call or a file, and it is the only surface
    the loop exposes (IProtocolHost, declared in src/net). }
  if FHost = nil then
  begin
    Host := TReactorHost.Create;
    Host.Reactor := Self;
    FHost := Host;
  end;
  if Assigned(FProtocolFactory) then
    FProtocols[Slot] := FProtocolFactory(FHost, Slot)
  else
    FProtocols[Slot] := MakeHttpProtocol(FHost, Slot);

  { APPLY THE THREE HOOKS the reactor owns. A protocol that can consult them
    (IHttpHooks) gets the same hooks the built-in path used, so a route that
    offloads, proxies or serves a static file behaves identically on either
    path. A protocol that does not implement the interface pays one Supports
    per accept and never parks. }
  if Supports(FProtocols[Slot], IHttpHooks, Hooks) then
  begin
    Hooks.ApplyHooks(FOffload, FOutbound, FFileHook);
    { ADOPT THE SHARED CASCADE AND REQUEST STATE. One dispatcher and one
      request state serve every connection on this thread - that is what
      gives the protocol path the router, the middleware chain, the lifecycle
      observer and the container the reactor was configured with. Without
      this a protocol would answer from a bare handler and every one of those
      settings would be silently absent on the protocol path. }
    Hooks.ApplyDispatch(FDispatcher, FRequestState);
  end;

  { TLS FIRST, before any byte is read. StartTls may close the connection
    itself, in which case State is already ccFree and the core will not re-arm
    it. }
  StartTls(Slot);
  if AConn^.State = ccFree then
    Exit;

  if Assigned(FOnConn) then
    FOnConn(True);
end;

procedure TReactor.CoreOnClose(const AConn: PCoreConnection);
var
  Slot: Integer;
begin
  Slot := AConn^.Slot;
  if (Slot < 0) or (Slot >= ConnectionCount) then
    Exit;

  { CAUTION, and it has bitten before: fd 0 is STDIN. }
  if FHttp[Slot].FileFd >= 0 then
    fpClose(FHttp[Slot].FileFd);
  FHttp[Slot] := Default(TConnHttpState);
  FHttp[Slot].FileFd := -1;

  { The parallel arrays are released AS A SET. A connection that dies mid-stream
    leaves bmStreaming in a slot about to be recycled, and the next occupant
    would inherit it. }
  FStreamProducers[Slot] := nil;
  FStreamModes[Slot] := bmEmpty;

  { THE COMPLETION FUNNEL. Every path that ends a connection passes through
    here, so finishing unconditionally is what makes rsCompleted an invariant
    rather than a habit. Finish is idempotent, so a request already completed
    when its response was flushed is not completed twice. }
  FinishLifecycle(Slot);
  FinishScope(Slot);
  { The connection scope dies with the SOCKET, not with a request - the only
    place in the funnel that matches its lifetime. After the request scope, so a
    request service shuts down before the connection service it may depend on. }
  FinishConnScope(Slot);
  { The TLS session holds the same fd, so it goes before the slot is reused.
    Close, not free: the interface refcount frees it when the last reference
    goes. }
  CloseTls(Slot);

  if FProtocols[Slot] <> nil then
  begin
    FProtocols[Slot].OnClosed;
    FProtocols[Slot] := nil;
  end;

  { The core releases the buffers and pushes the slot onto the free list; doing
    either here would double-free. }
  Dec(FConnCount);
  if Assigned(FOnConn) then
    FOnConn(False);
end;

procedure TReactor.CoreOnReadable(AConn: PCoreConnection);
begin
  OnReadable(AConn^.Slot);
end;

procedure TReactor.CoreOnWritable(AConn: PCoreConnection);
begin
  OnWritable(AConn^.Slot);
end;

{ Once per turn, before the core waits. All of this unit's time-based work lives
  here; the core deliberately knows none of it. Returning False ends the loop,
  which is how a drain finishes without polling. }
function TReactor.CoreOnTurn: Boolean;
var
  Now64: Int64;
begin
  Result := True;
  Now64 := Int64(GetTickCount64);

  { BEFORE ANYTHING ELSE, deliver whatever the application logged last turn.

    This call is the OTHER HALF of fire-and-forget: Emit only enqueues, so
    without a drain per turn the queue fills and records are dropped and nothing
    is ever written - which is precisely the bug that shipped in the first
    version of this wiring. BOUNDED (64) because an unbounded drain would let a
    log flood extend one turn without limit, which is the same stall in a
    different shape. Whatever is left waits for the noise to pass.

    TLog is a no-op when no service is registered, so a test that builds a
    reactor without a container pays one nil test. }
  TLog.Drain(64);

  { THEN THE BUS. OnReadable only decoded events into the bus's deferred queue;
    this is where the listeners actually run, once per turn and bounded, so a
    burst of events cannot extend one turn without limit - the same rule the log
    drain follows, for the same reason. }
  if FBus <> nil then
    FBus.Pump(64);

  { SHUTDOWN FIRST, so no new work is taken on once Stop has been called.
    DrainStep returns True only when it is safe to leave; breaking any earlier is
    what used to truncate in-flight responses. }
  if FShutdownPhase = spDraining then
    if DrainStep then
      Exit(False);

  { A deadline makes --once-ms real. }
  if (FDeadlineMs <> 0) and (Now64 >= FDeadlineMs) then
    Exit(False);

  { The process-wide stop request, set by a signal handler. Routing it through
    Stop - rather than breaking here - is what puts SIGTERM on the same phase
    transition as an explicit shutdown, so there is one exit path. }
  if GStopRequested then
    Stop;

  { THE BRIDGE: every continuation posted from any thread runs here, on this
    thread. One call per turn drains to quiescence, so a chained stage resolves
    in this turn rather than one per turn. }
  FBridge.DrainOnce;

  { The timeout sweep, at most once a second. It must NOT run only on idle
    turns: a client that trickles bytes keeps events arriving, and that is
    exactly the client the handshake and header deadlines exist to catch. }
  if (Now64 - FLastSweepMs >= FSweepIntervalMs) or (FLastSweepMs = 0) then
  begin
    FLastSweepMs := Now64;
    SweepTimeouts;
  end;
end;

{ Descriptors ran out, or the table is full, and a connection is still pending.
  The core has accepted the fd and closes it afterwards; the reply is ours
  because a 503 is HTTP and the core does not speak it. }
procedure TReactor.CoreOnRefuse(AOwner: TReactorCore; AFd: Integer);
var
  Msg: AnsiString;
begin
  Msg := 'HTTP/1.1 503 Service Unavailable'#13#10 +
    'Content-Length: 0'#13#10 +
    'Connection: close'#13#10#13#10;
  fpSend(AFd, PAnsiChar(Msg), Length(Msg), 0);
end;

{ A registered external fd became ready. There is one: the offload pool's wake
  fd, which the core dispatches by index so a worker's completion arrives as an
  ordinary readiness event on this thread. }
procedure TReactor.CoreOnExternal(AIndex: Integer);
begin
  if AIndex = FWorkExtIndex then
    DrainWork
  else if (AIndex = FBusExtIndex) and (FBusWorker <> nil) then
  begin
    { Events arrived from the supervisor. Read them into the bus's deferred
      queue; the listeners run on Pump, so a listener never runs inside the
      readiness handler - the same rule as the log drain.

      FBusWorker, not FBus: OnReadable exists only on the IPC transport. A local
      bus has no fd and is never dispatched here. }
    FBusWorker.OnReadable;
  end;
end;

{ An outbound call finished. The core cannot answer - a 502 is HTTP - so the
  reply is built here and queued for the core to flush. }
procedure TReactor.CoreOnOutboundDone(ASlot: Integer; AState: TOutboundState;
  ATakeResultOk: Boolean; AStatus: Word; const ABody: string);
var
  P: PConnection;
begin
  if (ASlot < 0) or (ASlot >= ConnectionCount) then
    Exit;
  P := Conn(ASlot);
  if (P = nil) or (P^.State = ccFree) then
    Exit;

  P^.WaitingOutbound := False;

  { A PARKED PROTOCOL ANSWERS THROUGH ITSELF. Stow the outcome for TakeParked
    and let OnResume serialise it, so the response is framed by the ONE
    serialiser rather than by BuildResponse here, which would bypass the
    protocol's sink entirely. }
  if FProtocols[ASlot] <> nil then
  begin
    if ATakeResultOk then
    begin
      FParkedStatus[ASlot] := AStatus;
      FParkedBody[ASlot] := ABody;
    end
    else
    begin
      { Not a stowed 502: the protocol answers its OWN 502 when TakeParked
        reports nothing, so the framing stays its own. }
      FParkedStatus[ASlot] := 0;
      FParkedBody[ASlot] := '';
    end;
    FParkedReady[ASlot] := ATakeResultOk;
    if not ATakeResultOk then
    begin
      { There is no result to take. Resume anyway so the protocol answers 502
        through its own serialiser - TakeParked returning False is exactly the
        signal it uses. }
      ResumeProtocol(ASlot);
      Exit;
    end;
    ResumeProtocol(ASlot);
    Exit;
  end;

  if not ATakeResultOk then
  begin
    { A failed call, or a result that could not be taken, is a 502 - never a
      silent close, which would leave the client guessing. }
    if BuildResponse(ASlot, Status502BadGateway, 'Bad Gateway' + #10, False) then
    begin
      AdvanceStage(ASlot, rsResponded);
      P^.State := csWriting;
      FCore.WantWrite(P);
    end
    else
      FCore.Close(ASlot);
    Exit;
  end;

  if BuildResponse(ASlot, AStatus, ABody, True) then
  begin
    AdvanceStage(ASlot, rsResponded);
    P^.State := csWriting;
    FCore.WantWrite(P);
  end
  else
    FCore.Close(ASlot);
end;

function WriteCapacity(P: PCoreConnection): PtrUInt;
begin
  { Negative means a direct allocation sized -WriteCap; positive means a pooled
    class size. Normalise to a byte count so every comparison is unsigned and
    well defined. }
  if P^.WriteCap < 0 then
    Result := PtrUInt(-Int64(P^.WriteCap))
  else
    Result := PtrUInt(P^.WriteCap);
end;

function TReactor.GrowReadBuffer(P: PConnection): Boolean;
var
  NewBuf: Pointer;
  NewCap: Integer;
begin
  Result := False;
  { Bounded growth: one class up, never beyond the largest. At the ceiling the
    caller answers 431 rather than allocating without limit. }
  if P^.ReadCap = 0 then
    NewCap := BufClassSmall
  else if P^.ReadCap < BufClassMedium then
    NewCap := BufClassMedium
  else if P^.ReadCap < BufClassLarge then
    NewCap := BufClassLarge
  else
    Exit(False);

  NewBuf := FCore.Pool.Acquire(NewCap);
  if NewBuf = nil then
    Exit(False);

  if (P^.ReadBuf <> nil) and (P^.ReadLen > 0) then
    Move(P^.ReadBuf^, NewBuf^, P^.ReadLen);
  if P^.ReadBuf <> nil then
    FCore.Pool.Release(P^.ReadBuf, P^.ReadCap);

  P^.ReadBuf := NewBuf;
  P^.ReadCap := FCore.Pool.ClassSize(NewCap);
  Result := True;
end;

function TReactor.BuildResponse(ASlot: Integer; AStatus: Word;
  const ABody: string; AKeepAlive: Boolean): Boolean;
var
  P: PConnection;
  CloseAfterWrite: Boolean;
begin
  { EXTRACTION STEP 1: the serialiser itself is in src/http/HttpRespond.pas and
    takes the connection, the HTTP state and the pool as parameters. This method
    is the reactor-side adapter for the ~10 call sites that still address a slot;
    it adds nothing but the lookup. The remaining work of the step is to move
    those call sites onto the pure routine and delete this. }
  P := Conn(ASlot);
  Result := HttpRespond.BuildResponse(P, HttpFor(P), FCore.Pool,
    AStatus, ABody, AKeepAlive, CloseAfterWrite);
end;

{ Hand the protocol bytes to the socket's write queue.

  A raw byte queue, not an HTTP response: the reactor must not add framing here.
  CloseAfterWrite is set from the action, so the option to close is a protocol
  decision the reactor merely executes. }
function TReactor.QueueProtocolOutput(ASlot: Integer; const AOut: TSlice;
  ACloseAfter: Boolean): Boolean;
var
  P: PConnection;
begin
  Result := False;
  if AOut.Len = 0 then
    Exit(True);
  if AOut.Len > PtrUInt(HttpMaxResponseBytes) then
    Exit;
  P := Conn(ASlot);

  { RELEASE ANY EXISTING BUFFER FIRST. A flush empties WriteLen but leaves the
    allocation in place, so a second response on the same connection would
    otherwise overwrite the pointer and leak the first buffer. The leak gate
    caught exactly that: one 10-byte protocol response per connection, which is
    the size of the first frame the upgrade test sends.

    Same capacity convention as ReleaseSlot: positive means pooled, negative
    means a direct allocation. }
  if P^.WriteBuf <> nil then
  begin
    if P^.WriteCap > 0 then
      FCore.Pool.Release(P^.WriteBuf, P^.WriteCap)
    else
      FreeMem(P^.WriteBuf);
    P^.WriteBuf := nil;
    P^.WriteCap := 0;
  end;

  { POOLED WHEN IT FITS A CLASS, direct otherwise - the same convention the
    reactor's own sink and BuildResponse use. PPooled/ViaPool carries which
    happened into the capacity: positive means pooled, negative means direct. }
  if Integer(AOut.Len) <= BufClassLarge then
  begin
    P^.WriteBuf := FCore.Pool.Acquire(Integer(AOut.Len));
    if P^.WriteBuf = nil then
      Exit;
    P^.WriteCap := FCore.Pool.ClassSize(Integer(AOut.Len));
  end
  else
  begin
    P^.WriteBuf := GetMem(AOut.Len);
    if P^.WriteBuf = nil then
      Exit;
    P^.WriteCap := -Integer(AOut.Len);
  end;
  Move(AOut.P^, P^.WriteBuf^, AOut.Len);
  P^.WriteLen := Integer(AOut.Len);
  HttpFor(P)^.CloseAfterWrite := ACloseAfter;
  Result := True;
end;

function TReactor.BuildResponseFrom(ASlot: Integer; var AResponse: TResponse;
  AKeepAlive: Boolean): Boolean;
var
  P: PConnection;
  CloseAfterWrite, StreamBody: Boolean;
  StreamMode: TBodyMode;
  Producer: TBodyProduce;
begin
  { EXTRACTION STEP 1: the serialiser is in src/http/HttpRespond.pas. This is
    the reactor-side adapter: it resolves the slot and then writes the streaming
    dispositions into the per-slot arrays, which stay the reactor's. }
  P := Conn(ASlot);
  Result := HttpRespond.BuildResponseFrom(P, HttpFor(P), FCore.Pool,
    AResponse, AKeepAlive, CloseAfterWrite, StreamBody, StreamMode, Producer);
  if Result and StreamBody then
  begin
    FStreamModes[ASlot] := StreamMode;
    FStreamProducers[ASlot] := Producer;
  end;
end;

function TReactor.ServeFromFile(ASlot: Integer; const APath: string;
  AStatus: Word; const AContentType: string; AKeepAlive: Boolean): Boolean;
var
  Head: string;
  Fd: cint;
  Size: Int64;
  P: PConnection;
  ConnHdr: string;
begin
  Result := False;
  P := Conn(ASlot);

  Fd := fpOpen(APath, O_RDONLY);
  if Fd < 0 then
    Exit;

  { Size the body. lseek to end then back: works for any file type, unlike a
    stat() that some filesystems fill inconsistently. }
  Size := Int64(fpLSeek(Fd, 0, SEEK_END));
  if Size < 0 then
  begin
    fpClose(Fd);
    Exit;
  end;
  if Int64(fpLSeek(Fd, 0, SEEK_SET)) <> 0 then
  begin
    fpClose(Fd);
    Exit;
  end;

  if AKeepAlive then
    ConnHdr := 'keep-alive'
  else
    ConnHdr := 'close';

  { Content-Length is the FILE size, known before a single body byte is read.
    That is the point of sendfile: no buffering, so no need to know the body up
    front. }
  Head := 'HTTP/1.1 ' + IntToStr(AStatus) + ' ' + ReasonPhrase(AStatus) + #13#10
    + 'Date: ' + HttpDateNow + #13#10
    + 'Content-Length: ' + IntToStr(Size) + #13#10
    + 'Content-Type: ' + AContentType + #13#10
    + 'Connection: ' + ConnHdr + #13#10
    + #13#10;

  { Headers only in the write buffer; the body streams straight from Fd. }
  if (P^.WriteBuf = nil) or (Length(Head) > WriteCapacity(P)) then
  begin
    if P^.WriteBuf <> nil then
    begin
      if P^.WriteCap > 0 then
        FCore.Pool.Release(P^.WriteBuf, P^.WriteCap)
      else
        FreeMem(P^.WriteBuf);
      P^.WriteBuf := nil;
      P^.WriteCap := 0;
    end;
    P^.WriteBuf := FCore.Pool.Acquire(Length(Head));
    if P^.WriteBuf = nil then
    begin
      fpClose(Fd);
      Exit;
    end;
    P^.WriteCap := FCore.Pool.ClassSize(Length(Head));
  end;

  Move(Head[1], P^.WriteBuf^, Length(Head));
  P^.WriteLen := Length(Head);
  HttpFor(P)^.CloseAfterWrite := not AKeepAlive;

  { Queue the body. FileFd is now a REAL descriptor, which is what makes the
    streaming branch in OnWritable reachable. }
  HttpFor(P)^.FileFd := Fd;
  HttpFor(P)^.FileOffset := 0;
  HttpFor(P)^.FileRemaining := Size;

  P^.State := csWriting;
  FCore.WantWrite(P);
  Result := True;
end;

function TReactor.ServeRequests(ASlot: Integer): Boolean;
var
  P: PConnection;
  Bytes: TSlice;
  Res: TParseResult;
  Req: TRequest;
  Status: Word;
  Body: string;
  Start, Left: Integer;
  KeepAlive: Boolean;
  OffloadPath: string;
  BusyMs: Integer;
  FilePath: string;
  FileType: string;
  FileStatus: Word;
  Ctx: TRequestContext;
  SinkCtx: TReactorSinkCtx;
  Ok: Boolean;
begin
  Result := True;
  P := Conn(ASlot);
  if (P^.ReadBuf = nil) or (P^.ReadLen = 0) then
    Exit(True);

  Bytes := SliceOf(P^.ReadBuf, PtrUInt(P^.ReadLen));
  Res := ParseRequest(Bytes, DefaultParseLimits, @FScratch[0], MaxHeaders, Req);

  if Res.Outcome = poIncomplete then
    Exit(True);

  if Res.Outcome = poRejected then
  begin
    Inc(FRejected);
    { A rejected request still has a lifecycle: its response goes through the
      same write path, and a request that never completes leaks its subject. }
    EnsureLifecycle(ASlot);
    EnsureScope(ASlot);
    AdvanceStage(ASlot, rsReceived);
    BuildResponse(ASlot, Res.Status, ReasonPhrase(Res.Status) + #10, False);
    P^.State := csWriting;
    Exit(True);
  end;

  Inc(FTotalRequests);
  Inc(HttpFor(P)^.RequestsServed);
  KeepAlive := Req.KeepAlive;
  { Clear the previous response's description BEFORE this one is built. On a
    reused connection the fields below otherwise carry over, which is the shape
    of four separate bugs: a stream that never drains because StreamDone was
    still set, and a producer ignored because the leftover mode was wrong. }
  ResetResponseState(ASlot, P);
  { Headers are parsed, so the request is real. Create the lifecycle here and
    nowhere earlier: an incomplete request (poIncomplete) is not a request yet,
    and giving it a lifecycle would leave one dangling on every slow trickle. }
  EnsureLifecycle(ASlot);
  { The scope is created alongside the lifecycle and disposed alongside it, so a
    request-scoped service dies with the REQUEST rather than with the socket. }
  EnsureScope(ASlot);
  AdvanceStage(ASlot, rsReceived);

  { OUTBOUND FIRST. A call the app wants to drive without blocking is claimed
    here, before the file and offload hooks: it costs no thread at all, so it is
    the cheapest way to answer, and a route that wants it should get it. }
  if TryOutbound(ASlot, Req, Res) then
  begin
    Result := True;
    Exit;
  end;

  { FILE NEXT. Serving a static file needs no worker at all: the body goes from
    the page cache straight to the socket. Cheaper than offloading, so it is
    checked before the offload hook. }
  if Assigned(FFileHook) then
  begin
    FilePath := '';
    FileStatus := 200;
    FileType := 'application/octet-stream';
    if FFileHook(Req, FilePath, FileStatus, FileType) then
    begin
      if ServeFromFile(ASlot, FilePath, FileStatus, FileType, KeepAlive) then
      begin
        AdvanceStage(ASlot, rsResponded);
        { Consume the request; the response is now queued. }
        Start := Integer(Res.Consumed);
        Left := P^.ReadLen - Start;
        if Left > 0 then
          Move((P^.ReadBuf + Start)^, P^.ReadBuf^, Left);
        P^.ReadLen := Left;
        HttpFor(P)^.RequestStartMs := 0;
        Exit(True);
      end;
      { The hook claimed it but the file could not be opened. Fall through to the
        inline handler rather than closing: a 404 for a missing asset is the
        handler's decision, not the reactor's. }
    end;
  end;

  { OFFLOAD NEXT. If the hook claims this request, the blocking work moves to
    the pool and this connection parks in csWaiting — so the reactor is free to
    serve everything else while the pool blocks. This is the whole point: a
    blocking handler must not stop the loop. }
  if Assigned(FOffload) and Assigned(FWorkPool) then
  begin
    OffloadPath := '';
    BusyMs := 0;
    if FOffload(Req, OffloadPath, BusyMs) then
    begin
      if not FWorkPool.Submit(ASlot, OffloadPath, BusyMs) then
      begin
        { The pool is full: fail closed with 503 rather than queueing without
          limit. A bounded queue is what stops a slow disk becoming an OOM. }
        if not BuildResponse(ASlot, Status503ServiceUnavailable,
          'Service Unavailable' + #10, False) then
        begin
          Result := False;
          Exit;
        end;
        AdvanceStage(ASlot, rsResponded);
        P^.State := csWriting;
        Exit(True);
      end;
      { Consume the request now; the answer comes back via DrainWork. }
      Start := Integer(Res.Consumed);
      Left := P^.ReadLen - Start;
      if Left > 0 then
        Move((P^.ReadBuf + Start)^, P^.ReadBuf^, Left);
      P^.ReadLen := Left;
      HttpFor(P)^.RequestStartMs := 0;
      { rsFollowup, NOT rsResponded: the work has been handed off and now
        outlives the response. The response is published from DrainWork when the
        answer actually exists, which is what makes this stage mean something. }
      AdvanceStage(ASlot, rsFollowup);
      P^.State := csWaiting;
      Exit(True);
    end;
  end;

  { rsHandling: the handler is about to run. Published AFTER the offload branch,
    because offloaded work is not handled here - it publishes rsFollowup instead,
    and claiming rsHandling for it would misdescribe where the time went. This is
    the stage a latency observer measures "handler time" from; routing is what
    will separate it from rsMatched. }
  AdvanceStage(ASlot, rsHandling);

  { A HANDLER'S FAILURE IS ITS OWN CONNECTION'S PROBLEM. An exception escaping
    from here unwinds out of Run and kills the process - every other connection
    with it. A remote client could do it deliberately: /big?n=65536 asks for a
    body larger than the 64 KiB request arena, EArenaExhausted is raised, and the
    whole server dies. Measured against the pre-lifecycle commit as well, so this
    is not a lifecycle regression; it is the reactor's error boundary being
    absent.

    The response is abandoned and the connection closed, which is what the caller
    already does for any other ServeRequests failure. Not a 500: the response
    object may be half-built, and a partial response that lies about its
    Content-Length is worse than a closed socket. }
  { DISPATCH. The cascade lives in THttpDispatcher now (extraction step 3): the
    handler shapes, the middleware chain, the response scratch and the parked
    link fields all moved there, and it binds the scope and initialises the
    response itself. What stays HERE is the error boundary — an exception raised
    in a handler is its own connection's problem, and this is where the counter
    that records it lives. }
  { ZEROED, then the dispatcher fills it in: the dispatcher binds the scope and
    the terminal fills the params, so what the reactor passes is an empty
    context rather than an uninitialised stack record. }
  Ctx := Default(TRequestContext);
  try
    Ok := FDispatcher.Run(ASlot, ReactorSink(SinkCtx, P, FCore.Pool),
      HttpFor(P), Req, KeepAlive, Ctx);
  except
    on E: Exception do
    begin
      TLog.Error('dispatch failed', [LogField('reason', E.Message)]);
      Inc(FHandlerFailures);
      Result := False;
      Exit;
    end;
  end;
  if not Ok then
  begin
    Result := False;
    Exit;
  end;

  { THE STREAMING DISPOSITION, read off the dispatcher after Run: it REPORTS a
    producer response's mode and producer instead of pushing them through a
    per-connection callback, because one dispatcher now serves every
    connection. The per-slot arrays stay the reactor's - the write path reads
    them. }
  if FDispatcher.StreamBody then
  begin
    FStreamModes[ASlot] := FDispatcher.StreamMode;
    FStreamProducers[ASlot] := FDispatcher.StreamProducer;
  end;

  Start := Integer(Res.Consumed);
  Left := P^.ReadLen - Start;
  if Left > 0 then
    Move((P^.ReadBuf + Start)^, P^.ReadBuf^, Left);
  P^.ReadLen := Left;
  { The request completed, so the slowloris clock stops until the next one. }
  HttpFor(P)^.RequestStartMs := 0;

  { Bytes are queued, which is all rsResponded claims. It is NOT the end: the
    flush (OnWritable), a follow-up, or a failure still lie ahead. }
  AdvanceStage(ASlot, rsResponded);
  P^.State := csWriting;
  Result := True;
end;

procedure TReactor.OnReadable(ASlot: Integer);
var
  P: PConnection;
  N, Space: Integer;
begin
  P := Conn(ASlot);

  { TLS HANDSHAKE FIRST. While it is in progress there are no HTTP bytes to read:
    the readiness IS the next handshake message. DriveTls advances exactly one
    step and re-arms interest; False means do not touch the connection.

    This guard was MISSING from OnReadable and present only in OnWritable, so the
    very first readable event went straight to ConnRecv, which refuses mid-
    handshake by returning 0 - indistinguishable from EOF - and the connection
    was closed before a single handshake step ran. }
  if HttpFor(P)^.TlsState <> tlsReady then
  begin
    if not DriveTls(ASlot) then
      Exit;
  end;

  { PROTOCOL PATH. When a factory is set, the reactor transports bytes and does
    not interpret them: no HTTP parse, no response framing, no routing. This is
    the seam made live for a connection. }
  if FProtocols[ASlot] <> nil then
  begin
    DriveProtocol(ASlot);
    Exit;
  end;

  { Lazy acquisition: the first byte is what causes the first allocation. }
  if P^.ReadBuf = nil then
    if not GrowReadBuffer(P) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;

  while True do
  begin
    Space := P^.ReadCap - P^.ReadLen;
    if Space <= 0 then
    begin
      { Buffer full and the request is still incomplete. Grow one class, or 431
        at the ceiling. This is the bounded-growth policy from the spec. }
      if not GrowReadBuffer(P) then
      begin
        BuildResponse(ASlot, Status431RequestHeaderFieldsTooLarge,
          'Request Header Fields Too Large' + #10, False);
        P^.State := csWriting;
        FCore.WantWrite(P);
        Exit;
      end;
      Space := P^.ReadCap - P^.ReadLen;
    end;

    N := ConnRecv(ASlot, P^.ReadBuf + P^.ReadLen, Space);

    if N > 0 then
    begin
      Inc(P^.ReadLen, N);
      HttpFor(P)^.LastActiveMs := Int64(GetTickCount64);
      if HttpFor(P)^.RequestStartMs = 0 then
        HttpFor(P)^.RequestStartMs := HttpFor(P)^.LastActiveMs;
      if not ServeRequests(ASlot) then
      begin
        CloseConnection(ASlot);
        Exit;
      end;
      { csWaiting means the request was handed to the offload pool: the answer
        arrives later via DrainWork, so stop watching this connection entirely
        rather than switching to write interest. Switching to write was the bug -
        the socket never became writable, so the connection hung forever and
        DrainWork found the state no longer csWaiting and dropped the result. }
      if P^.State = csWaiting then
      begin
        FCore.Unwatch(P);
        Exit;
      end;
      if P^.State <> csReading then
      begin
        FCore.WantWrite(P);
        Exit;
      end;
      Continue;
    end;

    if N = 0 then
    begin
      CloseConnection(ASlot);
      Exit;
    end;

    if (fpgeterrno = ESysEAGAIN) or (fpgeterrno = ESysEWOULDBLOCK) then
      Exit;
    CloseConnection(ASlot);
    Exit;
  end;
end;

procedure TReactor.OnWritable(ASlot: Integer);
var
  P: PConnection;
  N: Integer;
  Sent: Integer;
  Produced: Integer;
  WireLen: PtrUInt;
  Streamed: TBodyState;
  WantClose: Boolean;
  StreamChunk: array[0..16383] of Byte;
  WireBuf: array[0..16415] of Byte;
begin
  P := Conn(ASlot);

  { PROTOCOL PATH, before the TLS handshake block: a protocol connection has its
    own write/flush cycle and none of the HTTP response machinery below applies. }
  if FProtocols[ASlot] <> nil then
  begin
    DriveProtocolWritable(ASlot);
    Exit;
  end;

  { A handshake step may want to WRITE (tsWantWrite), which re-armed write
    interest on the socket. Without this the reactor would try to flush an empty
    write buffer and never advance the handshake.

    RETURNS after handling it. Falling through would run the response-completion
    logic below on a connection that has not served a request yet: it would mark
    the state csReading, finish a lifecycle that does not exist, and race the read
    that is about to arrive. That is what reset the connection when curl - which
    pipelines its Finished and HTTP request - connected, while openssl s_client
    (interactive, so the two arrive separately) worked. }
  { PLAINTEXT FALLS THROUGH. Only a non-plain, non-ready connection is parked
    here. The earlier version exited unconditionally for anything other than
    tlsReady, which meant a plaintext connection NEVER flushed its response -
    the request was served and the bytes were never written. }
  if (HttpFor(P)^.TlsState <> tlsReady) and (HttpFor(P)^.TlsState <> tlsPlain) then
  begin
    if not DriveTls(ASlot) then
      Exit;
    { Handshake finished on this writable event. If mbedTLS already holds
      decrypted application data, READ IT NOW: epoll is level-triggered on the
      socket, and mbedTLS consumed the whole segment during the handshake, so no
      further readable event will ever fire for it. curl pipelines its Finished
      and its HTTP request into one segment, which is exactly this case - without
      the drain the request sits in mbedTLS's buffer forever. }
    if HttpFor(P)^.TlsState = tlsReady then
    begin
      FCore.WantRead(P);
      if (FTlsSessions[ASlot] <> nil) and
         (FTlsSessions[ASlot].BytesAvailable > 0) then
        OnReadable(ASlot);
      Exit;
    end;
    Exit;
  end;
  WantClose := HttpFor(P)^.CloseAfterWrite;

  while P^.WriteLen > 0 do
  begin
    N := ConnSend(ASlot, P^.WriteBuf, P^.WriteLen);
    if N > 0 then
    begin
      if N < P^.WriteLen then
        Move((P^.WriteBuf + N)^, P^.WriteBuf^, P^.WriteLen - N);
      Dec(P^.WriteLen, N);
      Continue;
    end;
    if N < 0 then
    begin
      if (fpgeterrno = ESysEAGAIN) or (fpgeterrno = ESysEWOULDBLOCK) then
        Exit;
      CloseConnection(ASlot);
      Exit;
    end;
    CloseConnection(ASlot);
    Exit;
  end;

  { A streamed body. Pull one bounded chunk at a time; AMax is capped by the
    write buffer, so the producer cannot overrun it - that bound is what replaces
    "await writer.ready" in a world without async/await. }
  if HttpFor(P)^.StreamBody and not HttpFor(P)^.StreamDone then
  begin
    while True do
    begin
      Streamed := FStreamProducers[ASlot](@StreamChunk[0], SizeOf(StreamChunk), Produced);
      if Streamed = bsNotReady then
      begin
        { Park: unwatch until something wakes us. The bridge is the wake path. }
        FCore.Unwatch(P);
        Exit;
      end;
      if Streamed = bsError then
      begin
        CloseConnection(ASlot);
        Exit;
      end;
      if (Streamed = bsDone) and (Produced = 0) then
      begin
        HttpFor(P)^.StreamDone := True;
        Break;
      end;
      if Produced > 0 then
      begin
        if FStreamModes[ASlot] = bmStreaming then
        begin
          WireLen := EncodeChunkWire(@WireBuf[0], SizeOf(WireBuf),
            @StreamChunk[0], Produced);
          if WireLen = 0 then Exit;   { cannot frame this chunk }
          Sent := ConnSend(ASlot, @WireBuf[0], WireLen);
          if Sent < 0 then Exit;
        end
        else
        begin
          Sent := ConnSend(ASlot, @StreamChunk[0], Produced);
          if Sent < 0 then Exit;
        end;
      end;
      if Streamed = bsDone then
      begin
        HttpFor(P)^.StreamDone := True;
        Break;
      end;
    end;
    if FStreamModes[ASlot] = bmStreaming then
    begin
      WireLen := EncodeLastChunkWire(@WireBuf[0], SizeOf(WireBuf));
      if WireLen > 0 then
        ConnSend(ASlot, @WireBuf[0], WireLen);
    end;
    HttpFor(P)^.StreamBody := False;
  end;

  { Headers are flushed. If a file is queued, stream its body straight from the
    descriptor: the kernel moves bytes from the page cache to the socket without
    copying them into user space, so a large static file costs no process memory.
    sendfile advances the offset itself on a partial send, so re-entering here
    after EAGAIN resumes exactly where it stopped. }
  if (HttpFor(P)^.FileFd >= 0) and (HttpFor(P)^.TlsState <> tlsPlain) then
  begin
    { SENDFILE CANNOT BE USED UNDER TLS. sendfile(2) moves bytes kernel-to-kernel:
      they never enter user space, so they can never be encrypted. Using it on a
      TLS connection would put the file's PLAINTEXT on the wire after a valid
      handshake - the worst possible failure, because everything else about the
      connection looks secure.

      The file is read through user space instead and written via ConnSend. That
      costs the copy sendfile exists to avoid, which is the honest price of
      encrypting: zero-copy and end-to-end encryption are mutually exclusive. }
    while HttpFor(P)^.FileRemaining > 0 do
    begin
      if HttpFor(P)^.FileRemaining > SizeOf(FTlsFileBuf) then
        N := SizeOf(FTlsFileBuf)
      else
        N := Integer(HttpFor(P)^.FileRemaining);

      { SEEK TO FileOffset BEFORE EVERY READ. Without this a file served over TLS
        is silently CORRUPTED two different ways, both of which lose bytes:

          - a would-block (Sent < 0) returns after the read has already advanced
            the file, but FileOffset did not move - so the next iteration reads
            PAST those bytes and they are gone;
          - a PARTIAL send advances FileOffset by Sent only, and the unsent
            remainder of this buffer is discarded.

        Both make the body short of its Content-Length, which is what a client
        sees as a broken response: measured with BENCH_TLS=1, /static 64 KiB and
        1 MiB returned 0 req/s with 121 read errors, and curl reported 65532 of
        65536 bytes.

        The buffer is also per-REACTOR, not per-connection, so a connection
        parked on would-block has its bytes overwritten by any other connection.
        Re-seeking and re-reading is what makes the shared buffer safe. }
      { fpLSeek RETURNS THE NEW OFFSET, not 0 on success. The first version of
        this check was borrowed from the lseek-to-0 call in ServeFromFile, where
        "result <> 0" happens to be right because the target is 0 - here the
        target is FileOffset, so the second iteration got 16384 back, treated it
        as an error, and closed the connection. Measured: /static 64 KiB over TLS
        returned 16383 of 65536 bytes. Check for a NEGATIVE result. }
      if fpLSeek(HttpFor(P)^.FileFd, HttpFor(P)^.FileOffset, SEEK_SET) < 0 then
      begin
        CloseConnection(ASlot);
        Exit;
      end;

      N := fpRead(HttpFor(P)^.FileFd, FTlsFileBuf[0], N);
      if N <= 0 then
      begin
        { EOF before Content-Length: the file shrank. Close rather than lie. }
        CloseConnection(ASlot);
        Exit;
      end;
      Sent := ConnSend(ASlot, @FTlsFileBuf[0], N);
      if Sent < 0 then
        Exit;   { would-block: come back writable }
      if Sent = 0 then
      begin
        CloseConnection(ASlot);
        Exit;
      end;
      Inc(HttpFor(P)^.FileOffset, Sent);
      Dec(HttpFor(P)^.FileRemaining, Sent);
    end;
    fpClose(HttpFor(P)^.FileFd);
    HttpFor(P)^.FileFd := -1;
  end
  else if HttpFor(P)^.FileFd >= 0 then
  begin
    while HttpFor(P)^.FileRemaining > 0 do
    begin
      N := Integer(SendFileTo(P^.Fd, HttpFor(P)^.FileFd, HttpFor(P)^.FileOffset, HttpFor(P)^.FileRemaining));
      if N > 0 then
      begin
        Inc(HttpFor(P)^.FileOffset, N);
        Dec(HttpFor(P)^.FileRemaining, N);
        Continue;
      end;
      if N = 0 then
      begin
        { EOF before the declared Content-Length: the file shrank under us. The
          client is already promised those bytes, so the only honest move is to
          close rather than send a short body that lies about its length. }
        CloseConnection(ASlot);
        Exit;
      end;
      { N < 0 }
      if (SendFileCErrno = ESysEAGAIN) or (SendFileCErrno = ESysEWOULDBLOCK) then
        Exit;   { come back on the next writable event }
      CloseConnection(ASlot);
      Exit;
    end;
    { Done: close the file. The slot release also does this defensively. }
    fpClose(HttpFor(P)^.FileFd);
    HttpFor(P)^.FileFd := -1;
  end;

  { Flushed. "Connection: close" ends the conversation; otherwise release the
    write buffer back to its class so the next response can reuse it. }
  if WantClose then
  begin
    CloseConnection(ASlot);
    Exit;
  end;

  { A keep-alive request ENDS here, not at CloseConnection: the socket stays open
    for the next request, so ReleaseSlot is not reached. Finishing at the flush
    keeps the lifecycle per REQUEST - which is what the completion invariant
    means - instead of per connection, where a request would sit unfinished for
    as long as the client kept the socket alive. The next request creates its own
    because TSubject is one-shot. }
  FinishLifecycle(ASlot);
  FinishScope(ASlot);

  P^.State := csReading;
  FCore.WantRead(P);

  { A pipelined request may already be sitting in the read buffer. }
  if P^.ReadLen > 0 then
  begin
    if not ServeRequests(ASlot) then
    begin
      CloseConnection(ASlot);
      Exit;
    end;
    if P^.State = csWaiting then
      FCore.Unwatch(P)
    else if P^.State = csWriting then
      FCore.WantWrite(P);
  end;
end;

function TReactor.DrainStep: Boolean;
var
  I: Integer;
  Now64: Int64;
  Active: Integer;
  P: PConnection;
begin
  Result := False;
  Now64 := Int64(GetTickCount64);
  Active := 0;

  { STOP ACCEPTING, on THIS thread - the core closes the listener itself, on the
    loop's thread, because closing it from Stop would race the accept path. }
  FCore.StopAccepting;

  for I := 0 to ConnectionCount - 1 do
  begin
    P := Conn(I);
    if P^.State = csFree then
      Continue;

    { IDLE: nothing queued to write, no request in progress and no buffered
      bytes. Closing it now is free - a keep-alive connection between requests
      has nothing to lose. Without this, every idle browser socket would hold
      the deploy open for the whole deadline.

      RequestStartMs IS PART OF THE PREDICATE. On the protocol path a half-sent
      request lives inside the protocol's own buffer, not in P^.ReadBuf - so
      ReadLen is 0 and the connection looked idle. A protocol connection with a
      request in flight was closed as idle and never counted, which read as "a
      clean deploy" in DrainedWhileActive. The clock is the path-independent
      signal: it is set when the first byte of a request arrives and cleared
      when that request is answered. }
    if (P^.WriteLen = 0) and (P^.State = csReading) and (P^.ReadLen = 0) and
       (HttpFor(P)^.RequestStartMs = 0) then
    begin
      CloseConnection(I);
      Continue;
    end;

    { NOT IDLE: a response is being written, a request is half-read, work is
      offloaded, or TLS is handshaking. Those are allowed to finish. }
    Inc(Active);
  end;

  if Active = 0 then
  begin
    FShutdownPhase := spDone;
    Exit(True);
  end;

  if (Now64 - FShutdownStartedMs) > FShutdownDeadlineMs then
  begin
    { THE DEADLINE. Whatever is left is closed here, counted so an operator can
      tell a clean deploy from one that cut a request off. A stalled peer must
      not be able to hold the process open indefinitely - that is the same
      problem as a stalled TLS handshake, and it gets the same answer. }
    for I := 0 to ConnectionCount - 1 do
    begin
      P := Conn(I);
      if P^.State = csFree then
        Continue;
      Inc(FDrainedWhileActive);
      CloseConnection(I);
    end;
    FShutdownPhase := spDone;
    Exit(True);
  end;

  { Still draining. Return False so the loop turns again and the stragglers get
    another chance to finish. }
  Result := False;
end;

procedure TReactor.AttachBus(ABus: TWorkerBus);
begin
  FBus := ABus;
  FBusWorker := ABus;
  FBusExtIndex := -1;
  if (ABus = nil) or (ABus.Fd < 0) then
    Exit;
  { Registered with the CORE, so a delivered event is a readiness event on this
    thread rather than something polled. The index is remembered because the
    core dispatches externals by index, not by fd. }
  FBusExtIndex := FCore.AddExternal(ABus.Fd);
  if FBusExtIndex < 0 then
    TLog.Error('bus: no external slot; events will not be received');
end;

procedure TReactor.AttachLocalBus(ABus: IBus);
begin
  { NO FD, so no external to register and no readiness to dispatch: a local bus
    delivers to its own deferred queue and Pump runs the listeners once a turn.
    This is what makes `--workers 1` work with the same application code as
    `--workers N`. }
  FBus := ABus;
  FBusWorker := nil;
  FBusExtIndex := -1;
end;

procedure TReactor.Run;
begin
  { The offload pool's completion descriptor is registered with the CORE as an
    external fd, so a worker's completion arrives as an ordinary readiness event
    on the reactor thread. A worker never touches reactor state. }
  if Assigned(FOffload) and (FWorkPool = nil) then
  begin
    FWorkPool := TWorkPool.Create(FOffloadThreads);
    FWorkPool.Direct := FOffloadDirect;
    FWorkExtIndex := FCore.AddExternal(FWorkPool.WakeFd);
  end;

  FRunning := True;
  { THE LOOP IS THE CORE'S. It owns the listener, the table, the event array and
    the wait; this unit's per-turn work is CoreOnTurn and its per-event work is
    the hooks. Everything the old loop did by hand - accept, tag dispatch,
    outbound completion, the accept-pause backoff - now lives on the other side
    of the seam. }
  FCore.Run;
  FRunning := False;
end;

end.
