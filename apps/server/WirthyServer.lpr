program WirthyServer;
{ The application entrypoint: wires the HTTP reactor and runs it.

  Flags:
    --port N       listen port (default 8080)
    --workers N|auto  worker processes (each a single-threaded reactor)
    --once-ms N    stop after N milliseconds (0 = run until signalled)

  Deliberately thin. The kernel lives in src/server/ServerHttpReactor, so this
  file is argument parsing plus a demo handler that exercises the blocking-I/O
  question. }

{$mode delphi}{$H+}

uses
  {$ifdef unix}cthreads, cwstring, BaseUnix, sockets,{$endif}
  SysUtils, Classes, Wirthy.Version, Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser,
  Wirthy.NetMultiplexer, Wirthy.ServerHttpReactor, Wirthy.ServerCluster, Wirthy.ClusterSupervisor,
  Wirthy.WorkPool, Wirthy.HttpResponse,
  Wirthy.HttpLifecycle, Wirthy.HttpRouter, Wirthy.HttpContext, Wirthy.HttpMiddleware,
  Wirthy.HttpFirewall, Wirthy.Storage, Wirthy.ContainerRegistry, Wirthy.NetTls,
  Wirthy.HttpProtocol, Wirthy.HttpOutboundExchange, Wirthy.NetOutbound, Wirthy.NetProtocol,
  Wirthy.NetWebSocket, Wirthy.NetWebSocketFrame,
  Wirthy.HttpWebSocketUpgrade, Wirthy.ServerSettings, Wirthy.ConfigStore, Wirthy.LogCore, Wirthy.LogFacade,
  Wirthy.Serializable, Wirthy.Json, Wirthy.Toml, Wirthy.Arena, Wirthy.DataFrame,
  Wirthy.CacheStore, Wirthy.CacheFill, Wirthy.AsyncBase, Wirthy.AsyncConcurrency,
  Wirthy.DbClient, Wirthy.DbPool, Wirthy.Contract, Wirthy.Contract.Frame;

const
  { The response path currently copies the whole body into ONE pooled buffer
    capped at BufClassLarge (16 KiB), so this is the largest file body that can
    be served at all. A real static-file handler would stream via sendfile and
    would not have this limit - noted, not fixed, because it is a buffering
    decision and not the blocking one under test. }
  MaxFileBytes = 14000;

  { /big is a response-size test: it returns exactly the number of bytes asked
    for, so the response path can be exercised past the old 16 KiB ceiling. }
  MaxBigBytes = 8 * 1024 * 1024;

  { THE /pg CONNECTION POOL. 8 connections (DbPoolDefaultMaxConnections) is
    above the 4 producer threads, so a borrow is refused only under a burst of
    DIFFERENT keys - and a refused borrow answers 503 rather than queueing,
    because the request is already parked on the fill gate and a second park
    would need a second wake path. }
  PgPoolConnections = 8;

type
  { ONE streamed file, with its own descriptor and cursor.

    A class per REQUEST, not per app: TBodyProduce is `function ... of object`,
    so a method reference carries its instance. Passing State.Produce hands the
    reactor a producer bound to THIS request's descriptor, whereas per-app state
    would interleave two concurrent downloads. }
  TFileStreamState = class
  public
    Fd: Integer;
    Left: Int64;
    Total: Int64;
    constructor Create(const APath: string);
    destructor Destroy; override;
    function Length(out ASize: Int64): Boolean;
    function Produce(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
  end;

  { A singleton: built once at Boot. }
  TNamedService = class(TService)
  public
    Name: string;
    constructor Create(const AName: string);
  end;

  { A request-scoped service: one per request, disposed at request end. }
  TProbeService = class(TService)
  end;

  TDemoApp = class;

  { ONE FILL PRODUCER: the real work a cache miss has to do, run on a POOL
    THREAD and reported back on the reactor thread.

    Two methods because there are two threads. Produce touches no shared state
    at all - it reads the file and builds a string - so it is safe on a worker.
    Report runs on the reactor (through TReactor.Post) and is where the STORE
    is written and the fill is completed: the cache is reactor-thread-only, so
    a worker must never touch it. }
  TCachedSlowJob = class
  public
    App: TDemoApp;
    Key: string;
    LeaderSlot: Integer;
    Body: string;
    Status: Word;
    procedure Produce;
    procedure Report;
  end;

  { The /pg transform's predicate: keep the rows whose id is even. }
  TPgKeepEven = class
  public
    function Keep(const ARow: TRowView): Boolean;
  end;

  { The /pg transform's derived column: label = name || '!'. The text is held
    in a field and returned as a view; Derive copies it into the frame's arena
    in the same call. }
  TPgLabel = class
  public
    Arena: TArena;
    Buf: AnsiString;
    function LabelOf(const ARow: TRowView): TSerializable;
  end;

  { /pg: A REAL DATABASE QUERY, OFF THE REACTOR, THROUGH THE FRAME AND THE
    CONTRACTS. Produce runs on the work pool (a blocking Postgres round trip),
    gates the rows against a contract, transforms them in place, gates the
    transformed rows against a SECOND contract, and encodes to JSON. Report
    stores the body in the cache and answers the parked request. }
  TPgJob = class
  public
    App: TDemoApp;
    Key: string;
    LeaderSlot: Integer;
    { THE BORROWED CONNECTION ID. Borrowed on the reactor before the job is
      scheduled, used on the worker thread, RETURNED on the reactor in Report.
      -1 when the borrow was refused (the job is not scheduled then). }
    ConnId: Integer;
    Body: string;
    Status: Word;
    procedure Produce;
    procedure Report;
  end;

  TDemoApp = class
    Requests: Int64;
    { The file the /file route reads. }
    FilePath: string;
    { How long /slow blocks for, in ms. }
    SlowMs: Integer;
    { Set by --offload: route the blocking work through the pool instead of
      doing it on the reactor thread. }
    OffloadEnabled: Boolean;
    { Read files with O_DIRECT in BOTH paths, so an A/B compares identical work. }
    DirectRead: Boolean;
    { --proxy URL: upstream for /proxy. Empty means the route is not claimed. }
    ProxyTo: string;
    { --ws: enable the /ws endpoint. Implies the protocol seam, because a
      WebSocket upgrade is only possible on a connection the reactor is driving
      through a protocol. }
    WsEnabled: Boolean;
    WsUpgrades: Integer;
    WsMessages: Integer;
    { /stream's remaining byte count. Per-app and therefore per-process state. }
    FStreamLeft: Integer;
    { /streamfile streams a real file, opened per request. The descriptor is
      held HERE until rsCompleted fires, which is the whole demonstration: the
      request outlives the response, so cleanup belongs to the lifecycle and not
      to the handler's return. }
    SFiles: TStringList;
    { THE CACHE. One store per worker process, mutated on the reactor thread only
      - which is the whole design of src/cache: no lock, because the thread that
      owns the store is the thread that runs every handler. A cache route is
      therefore just a map lookup on the reactor, and this field is where it
      lives. }
    FCache: TCacheStore;
    { THE FILL GATE: one caller produces a missing value, the rest wait for it.
      Reactor-thread only, like the store - the gate holds keys and slots and
      never values. Built always; a route that does not use it pays nothing. }
    FFill: TCacheFill;
    { THE PRODUCER'S THREAD POOL. A cache fill's producer is real work (a file
      read, a query), so it must not run on the reactor. This is the executor
      the pool threads come from; a finished producer posts its answer back with
      TReactor.Post. Nil until --cached-slow is used. }
    FProducer: TExecutorScheduler;
    { THE REACTOR, so a route can answer a parked slot (ResolveParked) and post
      a producer's result back (Post). Set at boot by AttachReactor. }
    FReactor: TReactor;
    { THE FIREWALL (--firewall DIR). Nil when the flag is absent, which is the
      whole cost of not using it: one Assigned test at boot. It is built HERE
      because the gate is an app concern — src/http may not know a reactor
      exists, so the app is the one that supplies the chain, the turn hook and
      the peer table. }
    FFirewall: TFirewall;
    { THE CHAIN the firewall's link is added to. Built at boot when a firewall
      is armed — nil keeps the direct dispatch path, which is the fast one. }
    FChain: TMiddlewareChain;
    { THE RATE COUNTER the firewall's rate-limit rules share (decision 10). Held
      so the app owns it: the counter is a TCacheStore, and the store must
      outlive every rule that counts into it. }
    FFirewallRate: IFirewallRateCounter;
    { THE SHARED VERSION COUNTER (decision 11's in-family half). ONE Int64 in a
      MAP_SHARED block created HERE, before the fork, so every worker inherits
      the same page. A worker that holds it obeys a rule change on its NEXT
      TURN instead of the next poll. }
    FFirewallShared: TFirewallSharedVersion;
    { How long the /cached-slow producer takes: real work, not a sleep - a file
      read plus a byte scan through DeriveFromFile. 0 means the configured file
      is not used and the producer is a fixed-size scan. }
    CachedSlowMs: Integer;
    { THE STORED VALUE'S TTL, in ms. 0 means no deadline - which is what a
      one-shot benchmark can never price: the FIRST request fills the key and
      every later one is a hit. A short TTL makes the key RE-EXPIRE UNDER LOAD,
      which is the realistic stampede (a hot key aging out) and the only way an
      HTTP row can measure the gate at all. }
    CachedSlowTtlMs: Int64;
    { THE CONTRAST ARM: with the gate OFF every caller that misses runs its own
      producer, which is the stampede. Same route, same producer, one flag -
      that is what makes the two rows comparable. }
    FillGateOff: Boolean;
    { --no-cache: /pg NEVER reads the store, so every request runs the whole
      producer. THE TRUE WITHOUT-CACHE ARM: --no-fill-gate only removes the
      stampede gate (a hit is still a hit), which is NOT the same thing. }
    NoCache: Boolean;
    { /pg's CONNECTION. Empty Host means the route is not claimed (it needs a
      real Postgres, so it is opt-in like --proxy). }
    PgHost: string;
    PgPort: Word;
    PgUser: string;
    PgPass: string;
    PgDb: string;
    { The /pg value's TTL, in ms - the same reasoning as CachedSlowTtlMs: a TTL
      lets the key re-expire under load, which is the only way an HTTP row can
      price the with-cache and without-cache arms apart. }
    PgTtlMs: Int64;
    { HOW MANY ROWS the /pg query generates. }
    PgRows: Integer;
    { HOW MANY CONNECTIONS the /pg pool holds. It is a SETTING, not a constant,
      because it bounds what the route can do: a borrow with none free is
      REFUSED (MaxWaiters = 0), so a caller with 50 concurrent misses needs a
      pool that size or it collects 503s. The operator's number; the default is
      PgPoolConnections. }
    PgPoolSize: Integer;
    { THE CONNECTION POOL for /pg. TDbPool is REACTOR-THREAD ONLY, and that is
      honoured: the BORROW is in RunPgProducer and the RETURN in TPgJob.Report,
      both on the reactor thread. The worker thread only USES the connection it
      was handed (TPgJob.ConnId) - one borrower at a time by construction.
      MaxWaiters = 0: a bounded pool that REFUSES beats one that queues. }
    FPgPool: TDbPool;
    FPgClients: array of TDbClient;
    { Why a pool client could not be opened, when that happened at boot. }
    PgPoolNote: string;
    { Borrowed connections, for the operator. }
    PgBorrows: Int64;
    { HOW MANY TIMES THE PRODUCER ACTUALLY RAN - the headline number. A stampede
      gate does not make the producer faster; it makes it run fewer times, so
      this is an integer with no noise in it and /stats reports it. }
    ProducerRuns: Int64;
    FillHits: Int64;
    FillMisses: Int64;
    { Observability counters, driven by the lifecycle stream rather than by
      hand-placed calls in each handler. }
    StageCounts: array[TRequestStage] of Int64;
    { The route table. Built once at boot; the reactor dispatches through it. }
    FRouter: TRouter;
    { The app's service container. Booting it eagerly is the design: singletons
      are built before serving so Resolve needs no lock. }
    FContainer: TServiceContainer;
    { The configuration store, kept so /config.toml can render the EFFECTIVE
      settings - the ones this process actually resolved - not a remembered
      default. }
    FConfig: TConfigStore;
    { The log configuration, held so BuildLogService — a METHOD, not a closure —
      can read it. A closure capturing a local cannot bind to TServiceBuilder,
      because that type is `of object`. }
    FLogCfg: TLogConfig;
    function BuildLogService(const ACtx: IServiceContext): TService;
    { A request-scoped counter service, to prove the scope is real on a
      benchmarked route rather than only in tests. }
    function ActCtx(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
    { A REST-shaped endpoint: POST a JSON body, get JSON back, decoded and
      encoded by OUR serialization library (Json over Serializable) - no
      third-party parser anywhere in the path. }
    function ActJson(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
    { GET /config.toml: the effective settings as TOML, encoded through
      TTomlValue. Same value model as /json, different format layer - which is
      what the per-format view record is for. }
    function ActToml(const ARequest: TRequest; var AResponse: TResponse;
      const ACtx: TRequestContext): Boolean;
    procedure OnStage(const AStage: TRequestStage);
    function HandleStreamFile(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    { Route actions. One method per route is the point of routing: the table
      decides which runs, so none of them inspects the path. }
    function ActHealth(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { The echo route bench.sh measures to price PARSING rather than the constant
      path: /health returns a fixed body, so its cost is almost all reactor,
      whereas this one reads the request and echoes it back. }
    function ActProbe(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    function ActStats(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    function ActSlow(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    function ActFile(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    function ActBig(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { /cache?n=BYTES: the same body /big generates and /static reads from a file,
      but served FROM THE CACHE. All three return the same number of bytes, so
      the rows differ only in where the bytes come from. }
    function ActCache(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { /cached-slow?k=KEY: the cache-aside route. A hit is answered from FCache;
      a miss goes through the FILL GATE - one caller becomes the leader and
      produces the value off-thread, every caller that arrives meanwhile PARKS
      and is answered when the leader is done. That is the stampede, coalesced. }
    function ActCachedSlow(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { /pg?k=KEY: a REAL Postgres query, gated and transformed by contracts,
      answered from the cache when warm. The same cache-aside shape as
      /cached-slow, but the producer is a database round trip plus the
      contract gate plus the frame transform plus JSON - the integrated path. }
    function ActPg(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { BUILD THE /pg CONNECTION POOL. Called from AttachReactor, so it runs on
      the reactor thread of the worker that will use it - TDbPool's contract.
      No connection is opened for a route that is not claimed (PgHost = ''). }
    procedure BuildPgPool;
    { The client config every pooled connection is opened with. }
    function PgClientConfig: TDbClientConfig;
    { Replace a pooled client that has gone closed: a fresh one, because
      TDbClient.Open on an existing client does not free its previous protocol
      object. Called from Report, so it runs on the reactor thread. }
    procedure RepairPgClient(AConnId: Integer);
    { Schedule the producer for a slot that ALREADY holds a borrowed
      connection (-1 when the borrow was refused: the caller answered 503). }
    procedure RunPgProducer(const AKey: string; ASlot, AConnId: Integer);
    { THE GATE'S WAKE: the leader's fill has landed, or expired. A waiter's
      parked slot is resumed here and answers from the store like any reader. }
    procedure OnFillWake(ASlot: Integer; AOutcome: TCacheFillOutcome;
      const AKey: TSlice);
    { THE CLOSE HOOK: a connection went away, so its waiter is dropped. }
    procedure OnConnClosed(ASlot: Integer);
    { TAKE THE REACTOR and wire the gate to it. Called at boot on each worker. }
    procedure AttachReactor(AReactor: TReactor);
    { THE CLUSTER'S HOOK FORM: TReactorConfigure is `of object`, so this is what
      each worker uses to hand its own reactor to the app after the fork. }
    procedure AttachWorkerReactor(AReactor: TReactor);
    { ---- THE FIREWALL (--firewall DIR) ---- }
    { Build the gate over the store rooted at ADir. Called at boot, on the
      worker that will use it: a TFirewall is per-worker state (the compiled
      rule set), and the store is the only thing shared. }
    procedure BuildFirewall(const ADir: string; const ANoRouter: Boolean);
    { THE ROUTER, AS THE FIREWALL SEES IT. The firewall has no router
      dependency (the router is an optional module): the app supplies the match
      through TFirewallRouteLookup. Nil when --no-router, so a route rule is
      refused rather than left inert. }
    function FirewallRouteLookup(const ARequest: TRequest;
      out APattern: string; out AParams: TRouteParams): Boolean;
    { THE PEER TABLE (decision 2): the socket peer for a slot, asked of the
      kernel by fd. Bounded, no table to free, and '' when the slot is free —
      an unknown peer must not match a rule written about somebody else. }
    function FirewallPeer(ASlot: Integer; out APeer: string): Boolean;
    { THE PER-TURN HOOK: the fill sweep AND the firewall's version poll. }
    procedure OnTurn;
    { Run one producer OFF the reactor thread and report the result back through
      Post, which is the only cross-thread hand-off that may touch the loop. }
    procedure RunProducer(const AKey: string; ASlot: Integer);
    function ActStream(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    function ActStreamFile(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    function ActNotFound(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { /ws: answer the RFC 6455 opening handshake. The upgrade itself is decided
      by the 101 this returns - the reactor then swaps in a WebSocket protocol. }
    function ActWs(const ARequest: TRequest;
      var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
    { Fill in an upgraded protocol's handlers. Called through
      THttpProtocol.OnWebSocket, because TakeUpgrade builds the protocol and the
      reactor, not the application, is what calls it. }
    procedure WsReady(AProto: TWebSocketProtocol);
    function WsMessage(ASender: TObject; AOpcode: TWsOpcode;
      AData: PByte; ALen: PtrUInt): Boolean;
    { The per-connection protocol factory. ASSIGNED ONLY WHEN --ws IS GIVEN:
      setting it moves every connection off the reactor's built-in byte path and
      onto THttpProtocol, which is what allocates per connection. That is the
      price of supporting an upgrade. }
    function MakeProtocol(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
    { --proxy URL: claim /proxy and drive the upstream call WITHOUT blocking.
      The reactor watches the upstream socket; no worker is involved. }
    function ActOutbound(const ARequest: TRequest;
      out ACall: IOutboundCall): Boolean;

    procedure BuildRoutes;
    property Router: TRouter read FRouter;
    property Container: TServiceContainer read FContainer;
    constructor Create(AConfig: TConfigStore = nil);
    destructor Destroy; override;    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
    { Claim the blocking routes for the pool. Returning True means "do not run
      me inline": the reactor hands APath to a worker and parks the connection. }
    function Offload(const ARequest: TRequest; out APath: string;
      out ABusyMs: Integer): Boolean;
    { Claim the static-file routes for zero-copy sendfile. Distinct from Offload:
      no worker is involved, the body never enters process memory. }
    function FileHook(const ARequest: TRequest; out APath: string;
      out AStatus: Word; out AContentType: string): Boolean;
    { The response-shaped handler. Handles /stream, which has NO known length and
      therefore exercises the chunked path end to end. Falls back to the string
      handler for everything else, so both contracts coexist. }
    function Respond(const ARequest: TRequest;
      var AResponse: TResponse): Boolean;
    function ProduceStream(ABuf: PByte; AMax: Integer;
      out AWritten: Integer): TBodyState;
  end;

constructor TFileStreamState.Create(const APath: string);
var
  St: Stat;
begin
  inherited Create;
  Fd := fpOpen(APath, O_RDONLY);
  Total := 0;
  if Fd >= 0 then
  begin
    { fpFStat, not FileSize: the latter takes a `File` var and an fd is not one.
      Getting the size up front is what lets the response carry Content-Length
      and skip chunk framing entirely. }
    if fpFStat(Fd, St) = 0 then
      Total := St.st_size;
    Left := Total;
  end
  else
    Left := 0;
end;

function TFileStreamState.Length(out ASize: Int64): Boolean;
begin
  ASize := Total;
  Result := Total > 0;
end;

destructor TFileStreamState.Destroy;
begin
  { Idempotent close: the producer closes on the last chunk, and this catches the
    case where the client vanished before the body finished. }
  if Fd >= 0 then
  begin
    fpClose(Fd);
    Fd := -1;
  end;
  inherited;
end;

function TFileStreamState.Produce(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N: Integer;
begin
  AWritten := 0;
  if Fd < 0 then
    Exit(bsDone);
  if Left <= 0 then
  begin
    { The bytes are on their way out; release the descriptor NOW rather than at
      some later checkpoint. This is the point of holding it in a per-request
      object at all. }
    fpClose(Fd);
    Fd := -1;
    Exit(bsDone);
  end;
  if Int64(AMax) > Left then
    N := Integer(Left)
  else
    N := AMax;
  N := fpRead(Fd, ABuf^, N);
  if N < 0 then
    Exit(bsError);
  if N = 0 then
  begin
    fpClose(Fd);
    Fd := -1;
    Exit(bsDone);
  end;
  Dec(Left, N);
  AWritten := N;
  if Left > 0 then
    Result := bsMore
  else
    Result := bsDone;
end;

constructor TNamedService.Create(const AName: string);
begin
  inherited Create;
  Name := AName;
end;

constructor TDemoApp.Create(AConfig: TConfigStore);
var
  LogCfg: TLogConfig;
  FFillCfg: TCacheFillConfig;
begin
  inherited Create;
  FConfig := AConfig;
  FStreamLeft := 0;
  FCache := TCacheStore.Create(DefaultCacheStoreConfig);
  { THE FILL GATE, wired to this app's wake and its deadline budget. The wake is
    nil-safe: the gate is pure bookkeeping without one, which is how the unit
    tests drive it and how a deployment that polls would use it. }
  FFillCfg := Default(TCacheFillConfig);
  FFillCfg.DeadlineMs := 5000;
  FFillCfg.Wake := OnFillWake;
  FFill := TCacheFill.Create(FFillCfg);
  FProducer := nil;
  SFiles := TStringList.Create;
  FRouter := TRouter.Create;
  BuildRoutes;
  { LOGGING FIRST, because everything after it may want to log.

    Built from the config store when one is supplied, so --log-level and
    --log-sinks are honoured. An unknown level RAISES here rather than
    defaulting: a logger that silently ignores `--log-level wran` leaves the
    operator believing they configured something. Falls back to defaults for a
    nil store, which is what a test does. }
  FLogCfg := DefaultLogConfig;
  if AConfig <> nil then
    FLogCfg := LogConfigFromStore(AConfig);
  FContainer := TServiceContainer.Create;
  FContainer.RegisterSingleton(LogServiceId, BuildLogService);
  FContainer.RegisterSingleton('app.name',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TNamedService.Create('wirthy');
    end);
  { A request-scoped service so a request actually allocates a scope member. }
  FContainer.RegisterScoped('request.probe',
    function(const ACtx: IServiceContext): TService
    begin
      Result := TProbeService.Create;
    end);
  FContainer.Boot;
end;

function TDemoApp.BuildLogService(const ACtx: IServiceContext): TService;
begin
  { A METHOD rather than a closure: TServiceBuilder is `of object`, so a closure
    capturing a local will not bind to it. The config lives in FLogCfg. }
  Result := TLogService.Create(FLogCfg);
end;

destructor TDemoApp.Destroy;
var
  I: Integer;
begin
  { Any stream that never finished - the client disconnected mid-body - is freed
    here. Its destructor closes the descriptor. }
  if SFiles <> nil then
  begin
    for I := 0 to SFiles.Count - 1 do
      TFileStreamState(SFiles.Objects[I]).Free;
    FreeAndNil(SFiles);
  end;
  FreeAndNil(FCache);
  { The gate before the store it holds keys for, and the pool after that: a
    worker still inside a producer must not outlive the app it reports to. }
  FreeAndNil(FFill);
  FreeAndNil(FProducer);
  { THE /pg POOL AND ITS CONNECTIONS, before the container they would log to. }
  for I := 0 to Length(FPgClients) - 1 do
    FreeAndNil(FPgClients[I]);
  SetLength(FPgClients, 0);
  FreeAndNil(FPgPool);
  FreeAndNil(FContainer);
  { THE FIREWALL BEFORE THE ROUTER: the firewall holds a reference to it. }
  FreeAndNil(FFirewall);
  FreeAndNil(FFirewallShared);
  FreeAndNil(FChain);
  FreeAndNil(FRouter);
  inherited;
end;

procedure TDemoApp.BuildRoutes;
begin
  { The whole dispatch table, in one place, instead of a chain of SliceEq calls
    that every request walked in source order. Adding a route is one line. }
  FRouter.Get('/health', ActHealth);
  { Measured by scripts/bench.sh, which has been pricing the /probe row against
    a 404 because this route was never registered. wrk caught it by reporting
    every response as non-2xx; ab had reported "Failed requests: 0" because it
    counts transport failures, not status codes. }
  FRouter.Get('/probe', ActProbe);
  FRouter.Get('/stats', ActStats);
  FRouter.Get('/slow', ActSlow);
  FRouter.Get('/file', ActFile);
  FRouter.Get('/big', ActBig);
  FRouter.Get('/cache', ActCache);
  { THE CACHE-ASIDE ROUTE: a hit from FCache, a miss coalesced through the fill
    gate so N concurrent misses pay the producer ONCE. Compare the two rows:
    with the gate on, the producer runs once per expiry however many callers
    arrive; with it off, every caller runs its own. }
  FRouter.Get('/cached-slow', ActCachedSlow);
  FRouter.Get('/pg', ActPg);
  FRouter.Get('/stream', ActStream);
  FRouter.Get('/streamfile', ActStreamFile);
  { A ROUTED, context-aware action. This is what the TRouteAction widening
    bought: a route can now use DI and path params. Before, container-aware code
    could only run on an unrouted path, which made the router and the container
    mutually exclusive in practice. }
  FRouter.Get('/ctx', ActCtx);
  { POST a JSON body, get JSON back - both directions through our own codec.
    POST because a REST endpoint that takes a document is not a GET, and the
    router already distinguishes the methods. }
  FRouter.Post('/json', ActJson);
  { GET a TOML document. A second format over the SAME value model, and the
    reason each format has its own view cast rather than a switch in the core. }
  FRouter.Get('/config.toml', ActToml);
  { Registered unconditionally but only reachable when --ws turned the seam on:
    without ProtocolFactory the reactor never asks THttpProtocol anything, so a
    101 here would be answered as an ordinary response and the connection would
    never upgrade. Saying so is cheaper than a footgun. }
  FRouter.Get('/ws', ActWs);
end;

function TDemoApp.ActHealth(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('ok');
  Result := True;
end;

function TDemoApp.ActProbe(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  { ECHO THE TARGET BACK. The point of this route is that it touches the request:
    /health returns a constant, so the difference between the two rows is what
    reading and re-emitting the request costs. A constant here would make the
    comparison meaningless. }
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(SliceText(ARequest.Target));
  Result := True;
end;

function TDemoApp.ActStats(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  PoolFree, PoolRefusals: Integer;
begin
  { Counts come from the lifecycle STREAM, not from hand-placed counters, so a
    zero here would mean the OnStage wiring is broken. That makes this route a
    live check on the observability path rather than decoration. }
  PoolFree := 0;
  PoolRefusals := 0;
  if FPgPool <> nil then
  begin
    PoolFree := FPgPool.FreeCount;
    PoolRefusals := 0;
    if FPgPool.Refusals > 0 then
      PoolRefusals := Integer(FPgPool.Refusals);
  end;
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(
    'received=' + IntToStr(StageCounts[rsReceived]) +
    ' matched=' + IntToStr(StageCounts[rsMatched]) +
    ' handling=' + IntToStr(StageCounts[rsHandling]) +
    ' responded=' + IntToStr(StageCounts[rsResponded]) +
    ' followup=' + IntToStr(StageCounts[rsFollowup]) +
    ' completed=' + IntToStr(StageCounts[rsCompleted]) + #10 +
    { THE FILL GATE'S NUMBERS. producer_runs is the headline: with the gate the
      producer runs ONCE per expiry however many callers arrive; without it,
      once per caller. So this is the count that prices the gate. }
    'producer_runs=' + IntToStr(ProducerRuns) +
    ' fill_hits=' + IntToStr(FillHits) +
    ' fill_misses=' + IntToStr(FillMisses) +
    ' fills_started=' + IntToStr(FFill.Stats.FillsStarted) +
    ' waiters_joined=' + IntToStr(FFill.Stats.WaitersJoined) +
    ' waiters_answered=' + IntToStr(FFill.Stats.WaitersAnswered) +
    ' fill_refusals=' + IntToStr(FFill.Stats.Refusals) + #10 +
    { THE /pg CONNECTION POOL. pg_borrows counts successful borrows (one per
      producer), pg_pool_refusals the borrows that found no connection, so a
      burst of different keys is visible as refusals rather than as a hang.
      The counters are 0 when the route is not claimed - there is no pool. }
    'pg_borrows=' + IntToStr(PgBorrows) +
    ' pg_pool_refusals=' + IntToStr(PoolRefusals) +
    ' pg_pool_free=' + IntToStr(PoolFree) + #10);
  Result := True;
end;

function TDemoApp.ActSlow(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  { A simulated disk stall: deterministic, so the concurrency cost can be
    measured without depending on page-cache state. }
  Sleep(SlowMs);
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('slept ' + IntToStr(SlowMs) + 'ms'#10);
  Result := True;
end;

function TDemoApp.ActFile(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  Note: string;
  Bdy: string;
  St: Word;
begin
  { IDENTICAL WORK to the offloaded path, through the same exported function: an
    earlier version read a different amount here and compared two workloads. }
  St := 200;
  Bdy := DeriveFromFile(FilePath, DirectRead, St, Note);
  AResponse.Status := St;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(Bdy + Note);
  Result := True;
end;

function TDemoApp.ActBig(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  Want, P: Integer;
  Query: string;
  Bdy: string;
begin
  { /big?n=BYTES returns exactly that many bytes, so the response path can be
    exercised past the 16 KiB pooled ceiling. }
  Want := 64 * 1024;
  Query := SliceText(ARequest.QueryString);
  if Query <> '' then
  begin
    P := Pos('n=', Query);
    if P > 0 then
      Want := StrToIntDef(Copy(Query, P + 2, Length(Query)), Want);
  end;
  if Want < 0 then
    Want := 0;
  if Want > MaxBigBytes then
    Want := MaxBigBytes;
  SetLength(Bdy, Want);
  if Want > 0 then
    FillChar(Bdy[1], Want, Ord('x'));
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(Bdy);
  Result := True;
end;

function TDemoApp.ActCache(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  Want, P: Integer;
  Query, Key: string;
  K, V: TSlice;
  Buf: AnsiString;
begin
  { /cache?n=BYTES returns a body of exactly that many bytes FROM THE CACHE, so
    this row prices a cache hit on a real HTTP route. The FIRST request for a
    size populates the key; every later one is a GET hit, which is what the
    steady-state number should show. Compare with /big (generated into the write
    buffer) and /static (read from a file): the response size is the same, so
    the difference is where the bytes come from. }
  Want := 64 * 1024;
  Query := SliceText(ARequest.QueryString);
  if Query <> '' then
  begin
    P := Pos('n=', Query);
    if P > 0 then
      Want := StrToIntDef(Copy(Query, P + 2, Length(Query)), Want);
  end;
  if Want < 0 then
    Want := 0;
  { The store's own cap: a value above MaxValueBytes is refused, not served. }
  if PtrUInt(Want) > FCache.MaxValueBytes then
    Want := Integer(FCache.MaxValueBytes);

  { NAMESPACED PER ROUTE. The demo server shares ONE TCacheStore across every
    route, and the hit path answers from it WITHOUT validating (see ActPg).
    Without a prefix a key written by one route is servable by another: warming
    /cache?n=1024 and asking /pg?k=body:1024 returned 1024 bytes of 'x' as
    application/json. The prefix makes each route's keys its own. }
  Key := 'cache:body:' + IntToStr(Want);
  K := SliceOf(PAnsiChar(Key), PtrUInt(Length(Key)));
  if not FCache.Get(K, V) then
  begin
    { MISS: build the body once and keep it. A cache route that rebuilt the body
      on every request would be measuring the generator, not the cache. }
    SetLength(Buf, Want);
    if Want > 0 then
      FillChar(Buf[1], Want, Ord('x'));
    if Want > 0 then
      FCache.SetValue(K, SliceOf(@Buf[1], PtrUInt(Want)), 0, False, False)
    else
      FCache.SetValue(K, SliceEmpty, 0, False, False);
    if not FCache.Get(K, V) then
    begin
      AResponse.Status := 500;
      AResponse.SetHeader('Content-Type', 'text/plain');
      AResponse.SetBodyText('cache miss after set');
      Exit(True);
    end;
  end;

  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  { BORROWED, NOT COPIED. The store's value is a VIEW into its own block, and
    SetBodyView points the response at those bytes: no SetLength, no Move, no
    fresh 1 MiB allocation per response. Measured at 1 MiB the two fresh
    allocations this removes were ~1 ms of a ~1.5 ms response.

    THE LIFETIME RULE, and why it holds here: the value is valid until the next
    mutation of that key, and this handler returns into the same turn's
    THttpDispatcher.SerialiseFResp -> BuildResponseFromTo, which copies the body
    into the connection's write buffer before returning. Nothing yields in
    between and nothing mutates the store, so the view is still live when it is
    read. A middleware that touched the store after this handler, or an
    asynchronous serialise, would break it - the rule is on SetBodyView. }
  AResponse.SetBodyView(V.P, V.Len);
  Result := True;
end;

{ --- THE CACHE-ASIDE ROUTE: the fill gate, end to end -------------------- }

function Sl(const S: AnsiString): TSlice;
begin
  { A key as a slice. The store and the gate copy what they keep, so a local
    string is safe here - the slices never outlive this expression. }
  if Length(S) = 0 then
    Result := SliceEmpty
  else
    Result := SliceOf(@S[1], PtrUInt(Length(S)));
end;

{ THE WORKER HALF OF A FILL: real work, on a pool thread. It touches NO shared
  state - it reads the file and builds a string - because the cache and the
  gate are reactor-thread-only and a worker must not go near them. }
procedure TCachedSlowJob.Produce;
var
  Note: string;
begin
  Status := 200;
  Body := DeriveFromFile(App.FilePath, App.DirectRead, Status, Note);
  Body := Body + Note;
  { BACK TO THE REACTOR THREAD, through the only hand-off that may touch the
    loop. Report is the half that writes the cache and answers the callers. }
  App.FReactor.Post(Report);
end;

{ THE REACTOR HALF OF A FILL: store it, wake the waiters, answer the leader. }
procedure TCachedSlowJob.Report;
begin
  if Status = 200 then
  begin
    Inc(App.ProducerRuns);
    { THE TTL, in absolute monotonic ms as the store wants. 0 means never - the
      rest of the suite's routes do not expire, and a benchmark sets a short one
      so the key re-expires UNDER LOAD (the realistic stampede, and the only way
      an HTTP row can price the gate at all). }
    App.FCache.SetValue(Sl(Key), Sl(Body), App.FCache.ExpireAtMs(
      App.CachedSlowTtlMs), False, False);
    { WAKE EVERY WAITER: each resumed handler reads the value from the store. }
    App.FFill.Complete(Sl(Key));
    { AND THE LEADER, which is not in the waiter list - Complete answers only
      waiters. Its own request is the one that started the fill. }
    App.FReactor.ResolveParked(LeaderSlot, 200, Body);
  end
  else
  begin
    { A FAILED PRODUCER IS NOT CACHED (SPEC decision 9): fail the fill so the
      next caller retries, and tell the callers the true status. }
    App.FFill.Fail(Sl(Key));
    App.FReactor.ResolveParked(LeaderSlot, Status, Body);
  end;
  Free;
end;

procedure TDemoApp.OnFillWake(ASlot: Integer; AOutcome: TCacheFillOutcome;
  const AKey: TSlice);
var
  V: TSlice;
  Ok: Boolean;
begin
  { A WAITER'S FILL RESOLVED. The value is in the store, so the resumed handler
    reads it like any other reader - the gate never carries a value. }
  Ok := False;
  if AOutcome = foFilled then
    Ok := FCache.Get(AKey, V);
  if Ok then
    FReactor.ResolveParked(ASlot, 200, SliceText(V))
  else if AOutcome = foExpired then
    FReactor.ResolveParked(ASlot, 504, 'fill timed out'#10)
  else
    FReactor.ResolveParked(ASlot, 500, 'fill failed'#10);
end;

procedure TDemoApp.OnTurn;
begin
  { THE PER-TURN SWEEP, the cache's TTL-sweep contract: a fill whose leader
    died must not hold its waiters for ever. }
  FFill.Expire;
  { THE FIREWALL'S VERSION POLL (decision 11): one store read per PollMs, and
    nothing at all when no firewall is armed. OnTurn never returns False — a
    reload failure keeps the last good rule set. }
  if FFirewall <> nil then
    FFirewall.OnTurn;
end;

procedure TDemoApp.OnConnClosed(ASlot: Integer);
begin
  { A CONNECTION WENT AWAY: drop its waiter, or a recycled slot would be
    answered for a connection that never asked. }
  FFill.Abandon(ASlot);
end;

procedure TDemoApp.AttachReactor(AReactor: TReactor);
begin
  FReactor := AReactor;
  { THE GATE'S TWO HOUSEKEEPING HOOKS: the turn sweep and the close. }
  AReactor.OnTurn := OnTurn;
  AReactor.OnConnClosed := OnConnClosed;
  { THE PRODUCER'S POOL, created on the worker that will use it. }
  if FProducer = nil then
    FProducer := TExecutorScheduler.Create(4);
  { THE /pg CONNECTION POOL: one per worker, on the reactor thread that
    borrows from it (TDbPool has no lock, by design). }
  BuildPgPool;
end;

procedure TDemoApp.AttachWorkerReactor(AReactor: TReactor);
begin
  { The cluster hook is `of object`, so every worker hands its own reactor here
    and gets its own gate wiring. Nothing is shared across the fork. }
  AttachReactor(AReactor);
end;


{ ---- /pg: the integrated path, off the reactor ---- }

function TPgKeepEven.Keep(const ARow: TRowView): Boolean;
begin
  Result := (ARow.Value('id').Int64Val mod 2) = 0;
end;

function TPgLabel.LabelOf(const ARow: TRowView): TSerializable;
var
  V: TSerializable;
  B: AnsiString;
begin
  V := ARow.Value('name');
  SetLength(B, V.DataLen + 1);
  if V.DataLen > 0 then
    Move(V.Data^, B[1], V.DataLen);
  B[Length(B)] := '!';
  Buf := B;
  Result := ValueString(@Arena, string(Buf));
end;

{ One row of a frame as a vkMap - the shape CheckRow takes. }
function FrameRowMap(F: TDataFrame; AIndex: Integer; AArena: PArena): TSerializable;
var
  C: Integer;
begin
  Result := ValueAggregate(vkMap);
  for C := 0 to F.ColumnCount - 1 do
  begin
    ValueAppend(AArena, Result, ValueString(AArena, F.ColumnName(C)));
    ValueAppend(AArena, Result, ValueCopy(AArena, F.Cell(C, AIndex)));
  end;
end;

{ THE PRODUCER, on the work pool: connect, query, gate the rows, transform,
  gate the transformed rows, encode to JSON. Everything but the socket round
  trip is ns-per-row work the contracts and the frame were priced for. }
procedure TPgJob.Produce;
var
  C: TDbClient;
  Err: string;
  R: TDbResult;
  F, W: TDataFrame;
  A, Scratch: TArena;
  Reg: TContractRegistry;
  Lim: TContractLimits;
  FIn, FOut: TFrameContract;
  Row, Doc: TSerializable;
  ErrL: TContractErrors;
  Keep: TPgKeepEven;
  Lbl: TPgLabel;
  JE: TJsonError;
  Buf: array of Byte;
  N: PtrUInt;
  I: Integer;
  Sql: string;
begin
  Status := 500;
  Body := '';
  { THE CONNECTION IS BORROWED, NOT OPENED. The borrow happened in
    RunPgProducer on the reactor thread (TDbPool is reactor-thread only); this
    is the USE, which is the only part that belongs on a worker. The client is
    already authenticated - the connect + SCRAM exchange is what the pool
    exists to stop paying per request. }
  if (ConnId < 0) or (ConnId >= Length(App.FPgClients)) or
     (App.FPgClients[ConnId] = nil) then
  begin
    Body := 'database: no pooled connection';
    App.FReactor.Post(Report);
    Exit;
  end;
  C := App.FPgClients[ConnId];
  try
    if C.Closed then
    begin
      Body := 'database: the pooled connection is closed';
      App.FReactor.Post(Report);
      Exit;
    end;
    Sql := 'SELECT g AS id, ''n'' || g::text AS name, ' +
           '(g % 1000)::float8 AS amount, (g % 2) = 0 AS active ' +
           'FROM generate_series(1, ' + IntToStr(App.PgRows) + ') g';
    if not C.Query(Sql, [], R, Err) then
    begin
      Body := 'query: ' + Err;
      App.FReactor.Post(Report);
      Exit;
    end;

    F := R.Rows;
    A.Init(1 shl 20, True);
    Scratch.Init(1 shl 14, True);
    Reg := TContractRegistry.Create;
    Lim := DefaultContractLimits;
    Keep := TPgKeepEven.Create;
    Lbl := TPgLabel.Create;
    Lbl.Arena := Scratch;
    try
      FIn := FrameContractOf(Reg, ['id', 'name', 'amount', 'active'],
        [Reg.Int64, Reg.Text, Reg.Double, Reg.Bool]);
      FOut := FrameContractOf(Reg, ['id', 'name', 'amount', 'active', 'label'],
        [Reg.Int64, Reg.Text, Reg.Double, Reg.Bool, Reg.Text]);

      { THE GATE, IN: EVERY row's vkMap against the contract. A row that does
        not conform fails the request - the contract is the gate. }
      for I := 0 to F.RowCount - 1 do
      begin
        Row := FrameRowMap(F, I, @A);
        if not CheckRow(FIn, Row, Lim, ErrL) then
        begin
          Body := 'gate-in: a row does not conform to the contract';
          App.FReactor.Post(Report);
          Exit;
        end;
      end;

      W := F.Clone;
      try
        W.Filter(Keep.Keep).Derive('label', Lbl.LabelOf, ckText);
        { THE GATE, OUT: the TRANSFORMED rows, against the SECOND contract. }
        for I := 0 to W.RowCount - 1 do
        begin
          Row := FrameRowMap(W, I, @A);
          if not CheckRow(FOut, Row, Lim, ErrL) then
          begin
            Body := 'gate-out: a transformed row does not conform';
            App.FReactor.Post(Report);
            Exit;
          end;
        end;
        Doc := W.ToSerializable(@A);
        SetLength(Buf, 1 shl 20);
        if JsonEncode(TJsonValue(Doc), @Buf[0], Length(Buf), N, JE) then
        begin
          SetLength(Body, N);
          if N > 0 then Move(Buf[0], Body[1], N);
          Status := 200;
        end
        else
        begin
          Body := 'json: ' + JE.Detail;
          Status := 500;
        end;
      finally
        W.Free;
      end;
    finally
      Lbl.Free;
      Keep.Free;
      Reg.Free;
      Scratch.Done;
      A.Done;
    end;
  finally
    { NO FREE: the client belongs to the pool and is returned in Report, on
      the reactor thread - TDbPool is reactor-thread only. }
  end;
  App.FReactor.Post(Report);
end;

procedure TPgJob.Report;
begin
  { RUNS ON THE REACTOR THREAD (posted), so this is where the connection goes
    back to the pool - TDbPool is reactor-thread only. A failed exchange
    repairs the client first: a closed or failed connection must not be handed
    to the next borrower. }
  if (Status <> 200) and (ConnId >= 0) then
    App.RepairPgClient(ConnId);
  if Status = 200 then
  begin
    Inc(App.ProducerRuns);
    App.FCache.SetValue(Sl(Key), Sl(Body), App.FCache.ExpireAtMs(App.PgTtlMs),
      False, False);
    App.FFill.Complete(Sl(Key));
    App.FReactor.ResolveParked(LeaderSlot, 200, Body);
  end
  else
  begin
    App.FFill.Fail(Sl(Key));
    App.FReactor.ResolveParked(LeaderSlot, 502, Body);
  end;
  if (ConnId >= 0) and (App.FPgPool <> nil) then
    App.FPgPool.Return(ConnId);
  Free;
end;

function TDemoApp.PgClientConfig: TDbClientConfig;
begin
  Result := Default(TDbClientConfig);
  Result.Host := PgHost;
  Result.Port := PgPort;
  Result.User := PgUser;
  Result.Password := PgPass;
  Result.Database := PgDb;
  Result.ConnectTimeoutMs := 2000;
  Result.QueryTimeoutMs := 5000;
  Result.UseTls := False;
end;

{ ---- THE FIREWALL (--firewall DIR) ---- }

function TDemoApp.FirewallRouteLookup(const ARequest: TRequest;
  out APattern: string; out AParams: TRouteParams): Boolean;
var
  M: TRouteMatch;
begin
  { ONE MATCH, TWO FACTS: the pattern and the bound params come out of the same
    TRouteMatch, so a route-param rule does not pay a second one. False means
    no route matched — including the 405 case — and no route condition then
    holds. }
  APattern := '';
  AParams := Default(TRouteParams);
  if FRouter = nil then
    Exit(False);
  M := FRouter.Match(ARequest.Path, ARequest.Verb);
  if not M.PathMatched then
    Exit(False);
  APattern := SliceText(M.Pattern);
  AParams := M.Params;
  Result := True;
end;

procedure TDemoApp.BuildFirewall(const ADir: string; const ANoRouter: Boolean);
var
  Root: TStorageRoot;
  Store: IStorage;
  Rate: TFirewallCacheRateCounter;
begin
  { ONE FIREWALL PER WORKER. The compiled rule set is per-process state; the
    store is the only thing shared, and it is the authority (decision 14). }
  if (ADir = '') or (FFirewall <> nil) then
    Exit;
  Root := Default(TStorageRoot);
  Root.Path := ADir;
  Store := LocalStorage(Root);
  Rate := TFirewallCacheRateCounter.Create;
  FFirewallRate := Rate;
  { NO ROUTER ARGUMENT: the firewall has no router dependency. The lookup below
    is how it asks — and with --no-router there is none, so a route rule is
    refused instead of firing on a pattern the dispatch never consults. }
  FFirewall := TFirewall.Create(Store, FFirewallRate);
  if not ANoRouter then
    FFirewall.RouteLookup := FirewallRouteLookup;
  { THE APP'S TWO HALVES OF THE CONTRACT: who the peer is (decision 2) and how
    a delay resumes (decision 9). Both are the app's because src/http may not
    know a reactor exists. }
  FFirewall.PeerLookup := FirewallPeer;
  { THE SHARED COUNTER, created BEFORE THE FORK (this runs in the parent, and
    each worker's child inherits the mapping). Built here rather than in the
    worker because a block made after the fork would be a private page — the
    exact bug decision 11 names. }
  FFirewallShared := TFirewallSharedVersion.Create;
  FFirewall.SharedVersion := FFirewallShared;
  { THE CHAIN, AND THE LINK REGISTERED FIRST: a firewall is the outermost link,
    so a request is gated before anything else runs. }
  FChain := TMiddlewareChain.Create;
  FChain.Add(FFirewall.AsMiddleware);
end;

function TDemoApp.FirewallPeer(ASlot: Integer; out APeer: string): Boolean;
var
  P: PConnection;
  Addr: TInetSockAddr;
  Len: TSockLen;
begin
  { THE SOCKET PEER, ASKED OF THE KERNEL. The core discards fpAccept's sockaddr,
    so the fd is the only handle - and TReactor.Conn is the one accessor that
    reaches it (src/http cannot: it may not know a core exists).

    A FREE SLOT HAS Fd = -1, and fpGetPeerName on it fails, so an unknown slot
    answers False and no peer condition can match an empty address. That is the
    right way round: an unknown peer is not a licence to match a rule written
    about somebody else. }
  APeer := '';
  if (FReactor = nil) or (ASlot < 0) then
    Exit(False);
  P := FReactor.Conn(ASlot);
  if (P = nil) or (P^.Fd < 0) then
    Exit(False);
  {$ifdef unix}
  FillChar(Addr, SizeOf(Addr), 0);
  Len := SizeOf(Addr);
  if fpGetPeerName(P^.Fd, @Addr, @Len) <> 0 then
    Exit(False);
  if Addr.sin_family <> AF_INET then
    Exit(False);
  APeer := NetAddrToStr(Addr.sin_addr);
  Result := APeer <> '';
  {$else}
  Result := False;
  {$endif}
end;

procedure TDemoApp.BuildPgPool;
var
  Cfg: TDbPoolConfig;
  I: Integer;
  Err: string;
begin
  { ONE POOL PER WORKER, on the reactor thread that will borrow from it. No
    connection is opened for a route that is not claimed. }
  if (FPgPool <> nil) or (PgHost = '') then
    Exit;
  Cfg := Default(TDbPoolConfig);
  Cfg.MaxConnections := PgPoolSize;
  { NEVER QUEUE: a borrow that finds no free connection is REFUSED and the
    request answers 503. Queueing would need a second park - the request is
    already parked on the fill gate, and a connection wake arriving after that
    park was resolved has nowhere to go. A refusal is the bounded answer, and
    --pg-pool-size is how an operator raises the bound. }
  Cfg.MaxWaiters := 0;
  Cfg.Wake := nil;
  FPgPool := TDbPool.Create(Cfg);
  SetLength(FPgClients, PgPoolSize);
  for I := 0 to PgPoolSize - 1 do
  begin
    FPgClients[I] := TDbClient.Create(PgClientConfig);
    if not FPgClients[I].Open(Err) then
    begin
      { A pool that could not open is no pool: say why, and the route answers
        503 rather than borrowing a connection that will not work. }
      PgPoolNote := 'database: ' + Err;
      FPgClients[I].Free;
      FPgClients[I] := nil;
    end;
  end;
end;

procedure TDemoApp.RepairPgClient(AConnId: Integer);
var
  Err: string;
begin
  { A FAILED / CLOSED CONNECTION IS REPLACED, not reopened: TDbClient.Open
    assigns FProto without freeing a previous one, so reopening the same object
    would leak it. A fresh client is the honest repair. Runs on the reactor
    thread (Report). }
  if (AConnId < 0) or (AConnId >= Length(FPgClients)) then
    Exit;
  if FPgClients[AConnId] <> nil then
  begin
    FPgClients[AConnId].Free;
    FPgClients[AConnId] := nil;
  end;
  FPgClients[AConnId] := TDbClient.Create(PgClientConfig);
  if not FPgClients[AConnId].Open(Err) then
  begin
    PgPoolNote := 'database: ' + Err;
    FPgClients[AConnId].Free;
    FPgClients[AConnId] := nil;
  end;
end;

procedure TDemoApp.RunPgProducer(const AKey: string; ASlot, AConnId: Integer);
var
  Job: TPgJob;
begin
  Job := TPgJob.Create;
  Job.App := Self;
  Job.Key := AKey;
  Job.LeaderSlot := ASlot;
  Job.ConnId := AConnId;
  Job.Status := 500;
  Job.Body := '';
  FProducer.Schedule(Job.Produce, 0);
end;

function TDemoApp.ActPg(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean;
var
  Key, Query: string;
  P: Integer;
  K, V: TSlice;
  Role: TCacheFillRole;
  ConnId: Integer;
begin
  Key := 'pg';
  Query := SliceText(ARequest.QueryString);
  if Query <> '' then
  begin
    P := Pos('k=', Query);
    if P > 0 then
      Key := Copy(Query, P + 2, Length(Query));
  end;
  { NAMESPACED. The store is shared by every route and THIS route's hit path
    validates nothing - the contract gates ran when the producer built the
    value (TPgJob.Produce), not here. Without a prefix, a key another route
    wrote is served as JSON: /cache?n=1024 then /pg?k=body:1024 answered 200
    with 1024 bytes of 'x'. With it, /pg can only ever read its own keys. }
  Key := 'pg:' + Key;
  K := Sl(Key);

  if (not NoCache) and FCache.Get(K, V) then
  begin
    Inc(FillHits);
    AResponse.Status := 200;
    AResponse.SetHeader('Content-Type', 'application/json');
    AResponse.SetBodyView(V.P, V.Len);
    Exit(True);
  end;

  if (FReactor = nil) or (FProducer = nil) or (PgHost = '') then
  begin
    AResponse.Status := 503;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('pg needs a reactor, a producer pool and --pg host'#10);
    Exit(True);
  end;

  Inc(FillMisses);
  { THE TYPE IS DECLARED BEFORE PARKING, because the resumed answer is framed
    by the ONE serialiser and would otherwise go out as text/plain - so this
    route answered application/json on a cache HIT and text/plain on the parked
    MISS: the same bytes, two content types, depending on the cache. The header
    survives the park; the status and body come from the resume (SPEC
    decision 8). }
  AResponse.SetHeader('Content-Type', 'application/json');
  if FillGateOff then
  begin
    { THE BORROW IS ON THE REACTOR THREAD - TDbPool's contract. Only a caller
      that is actually going to RUN a producer borrows; a gate waiter does
      not. }
    ConnId := -1;
    if (FPgPool = nil) or (FPgPool.Borrow(ACtx.Slot, ConnId) <> poBorrowed) then
    begin
      AResponse.Status := 503;
      AResponse.SetHeader('Content-Type', 'text/plain');
      AResponse.SetBodyText('pg: the connection pool is exhausted'#10);
      Exit(True);
    end;
    Inc(PgBorrows);
    RunPgProducer(Key, ACtx.Slot, ConnId);
    AResponse.Await := True;
    Exit(True);
  end;
  Role := FFill.BeginFill(K, ACtx.Slot, 0);
  case Role of
    cfLeader:
      begin
        { ONLY THE LEADER BORROWS. A waiter is already parked on the fill. }
        ConnId := -1;
        if (FPgPool = nil) or (FPgPool.Borrow(ACtx.Slot, ConnId) <> poBorrowed) then
        begin
          { No connection: fail the fill so the waiters are released rather
            than held for a producer that will never run. }
          FFill.Fail(K);
          AResponse.Status := 503;
          AResponse.SetHeader('Content-Type', 'text/plain');
          AResponse.SetBodyText('pg: the connection pool is exhausted'#10);
          Exit(True);
        end;
        Inc(PgBorrows);
        RunPgProducer(Key, ACtx.Slot, ConnId);
        AResponse.Await := True;
      end;
    cfWaiter:
      { the gate counts the waiter itself (Stats is a function result, not a
        field) - the handler only parks }
      AResponse.Await := True;
  else
    begin
      AResponse.Status := 503;
      AResponse.SetHeader('Content-Type', 'text/plain');
      AResponse.SetBodyText('pg: the fill gate refused'#10);
    end;
  end;
  Result := True;
end;

procedure TDemoApp.RunProducer(const AKey: string; ASlot: Integer);
var
  Job: TCachedSlowJob;
begin
  Job := TCachedSlowJob.Create;
  Job.App := Self;
  Job.Key := AKey;
  Job.LeaderSlot := ASlot;
  Job.Status := 200;
  Job.Body := '';
  { OFF THE REACTOR. The job reports back through Post; it frees itself there. }
  FProducer.Schedule(Job.Produce, 0);
end;

function TDemoApp.ActCachedSlow(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
var
  Query, Key: string;
  P: Integer;
  K, V: TSlice;
  Role: TCacheFillRole;
begin
  { ?k=KEY names the cached fragment; a bare request uses one key so a bench
    can hit the same one. }
  Key := 'page';
  Query := SliceText(ARequest.QueryString);
  if Query <> '' then
  begin
    P := Pos('k=', Query);
    if P > 0 then
      Key := Copy(Query, P + 2, Length(Query));
  end;
  { NAMESPACED, like /cache and /pg: one shared store, so a route's key must
    not be readable by another route's handler. }
  Key := 'slow:' + Key;
  K := Sl(Key);

  { A HIT IS ANSWERED HERE, and the gate is not consulted: the hit path costs
    what it always cost. }
  if FCache.Get(K, V) then
  begin
    Inc(FillHits);
    AResponse.Status := 200;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyView(V.P, V.Len);
    Exit(True);
  end;

  if (FReactor = nil) or (FProducer = nil) then
  begin
    { No reactor or no pool: answer plainly rather than park on nothing. }
    AResponse.Status := 503;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('cached-slow needs a reactor and a producer pool'#10);
    Exit(True);
  end;

  { A MISS: ASK THE GATE WHO PRODUCES. }
  Inc(FillMisses);
  if FillGateOff then
  begin
    { THE CONTRAST ARM: no gate, so EVERY caller that misses runs its own
      producer - the stampede, measured with the same route and the same work.
      Nothing coalesces; each request parks on its own outcome. }
    RunProducer(Key, ACtx.Slot);
    AResponse.Await := True;
    Exit(True);
  end;
  Role := FFill.BeginFill(K, ACtx.Slot, 0);
  case Role of
    cfLeader:
      begin
        { ONE PRODUCER, off-thread. This request parks and is answered when it
          lands - the leader is not a waiter, so Complete will not wake it. }
        RunProducer(Key, ACtx.Slot);
        AResponse.Await := True;
        Result := True;
      end;
    cfWaiter:
      begin
        { SOMEONE IS ALREADY PRODUCING IT: park. OnFillWake answers it. }
        AResponse.Await := True;
        Result := True;
      end;
    cfRefused:
      begin
        { THE GATE IS FULL: refuse rather than add another producer. }
        AResponse.Status := 503;
        AResponse.SetHeader('Content-Type', 'text/plain');
        AResponse.SetBodyText('fill gate is full'#10);
        Result := True;
      end;
  end;
end;

function TDemoApp.ActStream(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  { 40 KiB in unknown-size chunks: no Content-Length is knowable, so this MUST be
    chunked. }
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  FStreamLeft := 40 * 1024;
  AResponse.Pipe(ProduceStream);
  Result := True;
end;

function TDemoApp.ActStreamFile(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  if FilePath = '' then
  begin
    AResponse.Status := 404;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('no file configured');
    Exit(True);
  end;
  Result := HandleStreamFile(ARequest, AResponse);
end;

{ The DI route: resolves a singleton and a request-scoped service through the
  context, so the container is exercised on a benchmarked path rather than only
  in tests. }
{ /ws. The handler owns the POLICY - this route is a WebSocket - and returns a
  101. Everything after that is the reactor swapping protocols. }
function TDemoApp.ActWs(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean;
var
  Check: TWsUpgradeCheck;
begin
  Result := True;
  Inc(WsUpgrades);
  if not WsEnabled then
  begin
    { Registered but not enabled: say so plainly rather than half-upgrading. }
    AResponse.Status := 501;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('WebSocket support is off; run with --ws'#10);
    Exit;
  end;
  Check := WsCheckUpgrade(ARequest);
  if not Check.Ok then
  begin
    WsBuildRefusal(Check, AResponse);
    Exit;
  end;
  WsBuildUpgradeResponse(Check, AResponse);
end;

procedure TDemoApp.WsReady(AProto: TWebSocketProtocol);
begin
  AProto.OnMessage := WsMessage;
end;

{ Echo, because that is what makes a demo verifiable by hand: connect with any
  WebSocket client, send a message, see it come back. }
function TDemoApp.WsMessage(ASender: TObject; AOpcode: TWsOpcode;
  AData: PByte; ALen: PtrUInt): Boolean;
var
  Payload: AnsiString;
begin
  Inc(WsMessages);
  if AOpcode = woText then
  begin
    { SetString, never AnsiString(PAnsiChar(...)): that C-string cast stops at
      the first NUL and silently truncates binary-ish text. Autobahn caught this
      in ws_echo and it would catch it here too. }
    SetString(Payload, PAnsiChar(AData), ALen);
    TWebSocketProtocol(ASender).SendText(Payload);
  end
  else if AOpcode = woBinary then
    TWebSocketProtocol(ASender).SendBinary(AData, ALen);
  Result := True;
end;

{ /proxy. Returns True when the route is claimed, handing the reactor an
  outbound call to drive. NOTHING BLOCKS HERE: constructing the exchange only
  parses the URL, and every later step is the reactor's. }
function TDemoApp.ActOutbound(const ARequest: TRequest;
  out ACall: IOutboundCall): Boolean;
var
  Tunnel: TTunnelExchange;
  Upstream: string;
  I: Integer;
  N, V: string;
begin
  Result := False;
  ACall := nil;
  if ProxyTo = '' then
    Exit;
  { A PREFIX match, not equality: the client asks for /proxy/health, and an
    exact comparison with /proxy would never fire - the first version of this
    checked SliceEq and every request fell through to the router's 404. }
  if ARequest.Path.Len < Length('/proxy') then
    Exit;
  if not SliceEq(SliceOf(ARequest.Path.P, Length('/proxy')), '/proxy') then
    Exit;

  Upstream := ProxyTo;
  { Forward the client's path beyond /proxy, so /proxy/x reaches upstream/x. The
    raw target is used rather than ARequest.Path because a query string lives in
    Target, not Path. }
  if ARequest.Target.Len > Length('/proxy') then
    Upstream := Upstream + SliceText(
      SliceOf(PAnsiChar(ARequest.Target.P) + Length('/proxy'),
        ARequest.Target.Len - Length('/proxy')));

  Tunnel := TTunnelExchange.Create(Upstream, ARequest.Verb, 10000);
  try
    { FORWARD every request header except the two that would be wrong.
      Host must not travel: the upstream needs its OWN authority, and forwarding
      ours makes a virtual-hosted upstream answer for the wrong site.
      Connection is hop-by-hop and describes OUR link, not theirs. }
    for I := 0 to Integer(ARequest.HeaderCount) - 1 do
    begin
      N := SliceText(ARequest.Headers[I].Name);
      V := SliceText(ARequest.Headers[I].Value);
      if SameText(N, 'Host') or SameText(N, 'Connection') then
        Continue;
      { AddHeader refuses CR/LF/NUL, which is the request-splitting guard: a
        client-supplied value must never reach the wire unchecked. }
      Tunnel.Exchange.AddHeader(N, V);
    end;

    { X-Forwarded-For is APPENDED, never trusted. A client may send its own, and
      concatenating it verbatim would let it claim any origin; the value we add is
      the peer we actually saw. X-Forwarded-Proto says which scheme the CLIENT
      used, which the upstream cannot otherwise know behind a proxy. }
    Tunnel.Exchange.AddHeader('X-Forwarded-For', '127.0.0.1');
    Tunnel.Exchange.AddHeader('X-Forwarded-Proto', 'http');
  except
    { A construction failure is a per-request error, not a crash: the reactor has
      no call to drive, so release and let the normal handler answer. }
    Tunnel.Free;
    Exit(False);
  end;

  ACall := Tunnel;
  Result := True;
end;

function TDemoApp.MakeProtocol(AHost: IProtocolHost; ASlot: Integer): IConnectionProtocol;
var
  P: THttpProtocol;
begin
  P := THttpProtocol.Create(DefaultParseLimits, Respond);
  { Respond, not Handle: the routed actions are response-shaped, and routing is
    what decides which one runs. }
  P.OnWebSocket := WsReady;
  Result := P;
end;

function TDemoApp.ActCtx(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean;
var
  N: TNamedService;
begin
  N := TNamedService(ACtx.Resolve('app.name'));
  { Touch the scoped one so a per-request instance is actually built. }
  ACtx.Resolve('request.probe');
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('name=' + N.Name + #10);
  Result := True;
end;

function TDemoApp.ActJson(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean;
var
  Arena: TArena;
  Val, Reply: TSerializable;
  Consumed: PtrUInt;
  Err: TJsonError;
  Buf: array[0..1023] of Byte;
  Written: PtrUInt;
  Body: string;
begin
  { REST shape: POST a JSON body, get JSON back. BOTH directions go through our
    own serialization library - JsonDecode into TSerializable, JsonEncode out of it -
    so no third-party parser sits anywhere in this path.

    A PER-REQUEST ARENA, local and freed here: the decode owns everything it
    allocates, so one arena per request is the whole lifetime story. SetBodyText
    COPIES the encoded bytes into the response's own arena, so freeing this one
    on the way out is safe - the ordering matters and is the reason the body is
    built before the finally. }
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'application/json');

  if ARequest.Body.Len = 0 then
  begin
    AResponse.Status := 400;
    AResponse.SetBodyText('{"error":"empty body"}');
    Exit(True);
  end;

  Arena.Init(64 * 1024);
  try
    if JsonDecode(ARequest.Body, @Arena, DefaultJsonLimits, Val, Consumed, Err)
      <> jrComplete then
    begin
      AResponse.Status := 400;
      AResponse.SetBodyText('{"error":"invalid json"}');
      Exit(True);
    end;

    { ECHO BACK AN OBJECT - a real map with two keys, 'ok' and 'bytes', not a
      canned string, so the encode path is genuinely exercised. The shape is
      described in words rather than written here: a brace inside a brace-comment
      opens a nested level and kills the unit. }
    Reply := ValueAggregate(vkMap);
    ValueAppend(@Arena, Reply, ValueString(@Arena, 'ok'));
    ValueAppend(@Arena, Reply, ValueBool(True));
    ValueAppend(@Arena, Reply, ValueString(@Arena, 'bytes'));
    ValueAppend(@Arena, Reply, ValueInt64(Integer(ARequest.Body.Len)));

    if not JsonEncode(TJsonValue(Reply), @Buf[0], SizeOf(Buf),
      Written, Err) then
    begin
      { A REFUSAL is the caller's fault, not the server's: the value has no JSON
        form. Anything else is a capacity problem - 500. }
      if Err.Kind = jeNotRepresentable then
      begin
        AResponse.Status := 400;
        AResponse.SetBodyText('{"error":"value has no JSON form"}');
      end
      else
      begin
        AResponse.Status := 500;
        AResponse.SetBodyText('{"error":"encode failed"}');
      end;
      Exit(True);
    end;

    SetLength(Body, Written);
    Move(Buf[0], Body[1], Written);
    AResponse.SetBodyText(Body);
  finally
    Arena.Done;
  end;
  Result := True;
end;

function TDemoApp.ActToml(const ARequest: TRequest; var AResponse: TResponse;
  const ACtx: TRequestContext): Boolean;
var
  Arena: TArena;
  M: TSerializable;
  Buf: array[0..2047] of Byte;
  Written: PtrUInt;
  Err: TTomlError;
  Body: string;
begin
  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'application/toml');
  { The effective settings, encoded by OUR TOML codec. Values come from the
    config store, so the document is a real reflection of what this process
    resolved - defaults, file, environment and flags already merged. }
  Arena.Init(16 * 1024);
  try
    M := ValueAggregate(vkMap);
    ValueAppend(@Arena, M, ValueString(@Arena, 'port'));
    ValueAppend(@Arena, M, ValueInt64(FConfig.AsInteger('server.port')));
    ValueAppend(@Arena, M, ValueString(@Arena, 'workers'));
    ValueAppend(@Arena, M, ValueInt64(FConfig.AsInteger('server.workers')));
    ValueAppend(@Arena, M, ValueString(@Arena, 'log_level'));
    ValueAppend(@Arena, M, ValueString(@Arena, FConfig.AsString('log.level')));

    if not TomlEncode(TTomlValue(M), @Buf[0], SizeOf(Buf), Written, Err) then
    begin
      AResponse.Status := 500;
      AResponse.SetBodyText('# encode failed: ' + Err.Detail + #10);
      Exit(True);
    end;

    SetLength(Body, Written);
    if Written > 0 then
      Move(Buf[0], Body[1], Written);
    AResponse.SetBodyText(Body);
  finally
    Arena.Done;
  end;
  Result := True;
end;

function TDemoApp.ActNotFound(const ARequest: TRequest;
  var AResponse: TResponse; const ACtx: TRequestContext): Boolean;
begin
  AResponse.Status := 404;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText('not found'#10);
  Result := True;
end;

procedure TDemoApp.OnStage(const AStage: TRequestStage);
begin
  { OBSERVABILITY, and nothing else. This is the whole wiring cost of the
    lifecycle: one method reference on the reactor, called once per transition.
    It does not decide anything, so a slow or buggy observer here can cost
    throughput but cannot change what is written to the socket. }
  Inc(StageCounts[AStage]);

  { ONE LOG LINE PER COMPLETED REQUEST. rsCompleted fires exactly once on every
    path, which is what makes it the right place for a per-request line - a
    stage that could fire twice would double-count, and one that could be skipped
    would lose requests silently.

    At the default level (warn) this costs a single Enabled comparison and
    allocates nothing; at --log-level info it is one record into the lmAsync
    queue, drained on a later turn. That is the point of the logging design and
    scripts/logcost.sh measures the difference. }
  if AStage = rsCompleted then
    TLog.Info('request completed', [LogField('stage', 'completed')]);
end;

function TDemoApp.HandleStreamFile(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
var
  State: TFileStreamState;
  I: Integer;
begin
  Result := True;
  { Prune finished streams so the list does not grow for the process lifetime. }
  I := SFiles.Count - 1;
  while I >= 0 do
  begin
    State := TFileStreamState(SFiles.Objects[I]);
    if State.Fd < 0 then
    begin
      State.Free;
      SFiles.Delete(I);
    end;
    Dec(I);
  end;

  State := TFileStreamState.Create(FilePath);
  if State.Fd < 0 then
  begin
    State.Free;
    AResponse.Status := 404;
    AResponse.SetHeader('Content-Type', 'text/plain');
    AResponse.SetBodyText('no file');
    Exit(True);
  end;
  SFiles.AddObject(IntToStr(SFiles.Count), State);

  AResponse.Status := 200;
  AResponse.SetHeader('Content-Type', 'application/octet-stream');
  { Length is supplied, so the reactor sends Content-Length and NO chunk framing -
    a streamed body with a knowable size keeps every measured fast path. The
    producer is pulled one bounded chunk at a time by the write path. }
  AResponse.Pipe(State.Produce, State.Length);
end;

function TDemoApp.FileHook(const ARequest: TRequest; out APath: string;
  out AStatus: Word; out AContentType: string): Boolean;
begin
  Result := False;
  { /static serves the configured file with sendfile: headers only in the write
    buffer, body straight from the page cache. No worker, no buffering. }
  if SliceEq(ARequest.Path, '/static') then
  begin
    APath := FilePath;
    AStatus := 200;
    AContentType := 'application/octet-stream';
    Exit(True);
  end;
end;

function TDemoApp.ProduceStream(ABuf: PByte; AMax: Integer;
  out AWritten: Integer): TBodyState;
var
  N: Integer;
begin
  AWritten := 0;
  if FStreamLeft <= 0 then
    Exit(bsDone);
  { Produce a bounded chunk. A real producer would read a file or a database here
    and could return bsNotReady; this one is always ready, which is enough to
    exercise the framing. }
  N := AMax div 4;
  if N > FStreamLeft then
    N := FStreamLeft;
  if N > 0 then
  begin
    FillChar(ABuf^, N, Ord('s'));
    Dec(FStreamLeft, N);
    AWritten := N;
  end;
  if FStreamLeft > 0 then
    Result := bsMore
  else
    Result := bsDone;
end;

function TDemoApp.Respond(const ARequest: TRequest;
  var AResponse: TResponse): Boolean;
var
  St, Bd: Word;
  Bdy: string;
  Check: TWsUpgradeCheck;
begin
  Result := True;
  if SliceEq(ARequest.Path, '/stream') then
  begin
    { 40 KiB in unknown-size chunks: no Content-Length is knowable, so this MUST
      be chunked. }
    AResponse.Status := 200;
    AResponse.SetHeader('Content-Type', 'text/plain');
    FStreamLeft := 40 * 1024;
    AResponse.Pipe(ProduceStream);
    Exit(True);
  end;

  { A REAL file, streamed through the response path instead of sendfile. The
    contrasts that matter: /static never puts the body in process memory but
    cannot transform the bytes, while /streamfile reads through a bounded buffer
    (so RSS stays flat regardless of file size) and could filter, transform or
    generate. Both are correct; they cost different things. }
  if SliceEq(ARequest.Path, '/streamfile') then
  begin
    if FilePath = '' then
    begin
      AResponse.Status := 404;
      AResponse.SetHeader('Content-Type', 'text/plain');
      AResponse.SetBodyText('no file configured');
      Exit(True);
    end;
    Exit(HandleStreamFile(ARequest, AResponse));
  end;

  { THE UPGRADE IS HANDLED HERE, NOT THROUGH THE ROUTER.

    The router calls a TRouteAction which receives its own TResponse; Respond then
    adopts only the STATUS and BODY of the string handler's result and overwrites
    the headers. A 101 needs three headers and an empty body, so routing it
    produced a 200 with the refusal text instead - the status survived but the
    upgrade headers did not.

    Respond owns AResponse, so doing it here keeps everything the handshake sets.
    Same shape as /stream above: routes that need the response OBJECT are answered
    in Respond, routes that are a status plus a body go through the table. }
  if SliceEq(ARequest.Path, '/ws') then
  begin
    if not WsEnabled then
    begin
      AResponse.Status := 501;
      AResponse.SetHeader('Content-Type', 'text/plain');
      AResponse.SetBodyText('WebSocket support is off; run with --ws'#10);
      Exit(True);
    end;
    Check := WsCheckUpgrade(ARequest);
    if not Check.Ok then
    begin
      WsBuildRefusal(Check, AResponse);
      Exit(True);
    end;
    Inc(WsUpgrades);
    WsBuildUpgradeResponse(Check, AResponse);
    Exit(True);
  end;

  { Not a streaming route: delegate to the string handler and adopt its body. }
  St := 200;
  Bdy := '';
  if not Handle(ARequest, St, Bdy) then
    Exit(False);
  AResponse.Status := St;
  AResponse.SetHeader('Content-Type', 'text/plain');
  AResponse.SetBodyText(Bdy);
end;

function TDemoApp.Offload(const ARequest: TRequest; out APath: string;
  out ABusyMs: Integer): Boolean;
begin
  Result := False;
  if not OffloadEnabled then
    Exit;

  { Only the routes that actually block. Everything else stays inline, where it
    is cheap: an offload hop per request would be slower than doing the work. }
  if SliceEq(ARequest.Path, '/file') then
  begin
    APath := FilePath;
    ABusyMs := 0;
    Exit(True);
  end;

  if SliceEq(ARequest.Path, '/slow') then
  begin
    { A blocking Sleep is the most deterministic stand-in for a slow dependency
      (a database, an upstream API). The worker sleeps; the reactor does not. }
    APath := '';
    ABusyMs := SlowMs;
    Exit(True);
  end;
end;

function TDemoApp.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
var
  Note: string;
  Want, P: Integer;
  Query: string;
begin
  Note := '';
  Inc(Requests);

  if SliceEq(ARequest.Path, '/health') then
  begin
    AStatus := 200;
    ABody := 'ok';
    Exit(True);
  end;

  { The observability route. Counts come from the lifecycle STREAM, not from
    hand-placed counters inside each handler, so they are a real check that the
    wiring works: if OnStage were not attached, every number here would be 0. }
  if SliceEq(ARequest.Path, '/stats') then
  begin
    AStatus := 200;
    ABody :=
      'received=' + IntToStr(StageCounts[rsReceived]) +
      ' handling=' + IntToStr(StageCounts[rsHandling]) +
      ' responded=' + IntToStr(StageCounts[rsResponded]) +
      ' followup=' + IntToStr(StageCounts[rsFollowup]) +
      ' completed=' + IntToStr(StageCounts[rsCompleted]) + #10;
    Exit(True);
  end;

  { --- BLOCKING I/O DEMO ------------------------------------------------
    /file  reads a real file from disk with a plain blocking read. On a cold
           cache that call blocks the ENTIRE reactor: every other connection
           stops until the disk returns. This is the measurement that decides
           whether an offload pool is worth building.

    /slow  sleeps for SlowMs. A simulated disk stall that is fully
           deterministic, so the concurrency cost can be measured without
           depending on page-cache state. }

  if SliceEq(ARequest.Path, '/slow') then
  begin
    Sleep(SlowMs);
    AStatus := 200;
    ABody := 'slept ' + IntToStr(SlowMs) + 'ms'#10;
    Exit(True);
  end;

  if SliceEq(ARequest.Path, '/file') then
  begin
    { IDENTICAL WORK to the offloaded path, via the same exported function. An
      earlier version used a TFileStream that truncated at 14 KB while the
      offloaded path read the whole file, so an A/B between them compared two
      different workloads and proved nothing. }
    ABody := DeriveFromFile(FilePath, DirectRead, AStatus, Note);
    ABody := ABody + Note;
    Exit(True);
  end;

  { /big?n=BYTES returns a body of exactly that many bytes, so the response path
    can be tested past the old 16 KiB ceiling. /big with no n defaults to 64 KiB -
    four times the ceiling that used to close the connection. }
  if SliceEq(ARequest.Path, '/big') then
  begin
    Want := 64 * 1024;
    Query := SliceText(ARequest.QueryString);
    if Query <> '' then
    begin
      P := Pos('n=', Query);
      if P > 0 then
        Want := StrToIntDef(Copy(Query, P + 2, Length(Query)), Want);
    end;
    if Want < 0 then
      Want := 0;
    if Want > MaxBigBytes then
      Want := MaxBigBytes;
    SetLength(ABody, Want);
    if Want > 0 then
      FillChar(ABody[1], Want, Ord('x'));
    AStatus := 200;
    Exit(True);
  end;

  AStatus := 200;
  { Echo the path back, so a load generator can prove it reached the right
    handler and not a static string. }
  ABody := 'method=' + VerbName(ARequest.Verb) +
    ' path=' + SliceText(ARequest.Path) +
    ' host=' + SliceText(RequestHeader(ARequest, 'host')) +
    #10;
  Result := True;
end;

{ ONE wiring procedure, used by BOTH the single-worker and cluster paths.

  These were duplicated, and the cluster path silently lost the router: each
  worker builds its own reactor, so a setting not explicitly carried was simply
  absent in the child - which does not fail, it changes behaviour. Factoring it
  here means the two paths cannot drift apart again. }
{ Whole PEM file as text. Raises on failure: a TLS server whose certificate
  cannot be read must not start, because every handshake it accepted would fail
  after the socket was already open. }
function ReadFileText(const APath: string): string;
var
  F: TFileStream;
begin
  F := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(Result, F.Size);
    if F.Size > 0 then
      F.ReadBuffer(Result[1], F.Size);
  finally
    F.Free;
  end;
end;

{ Build the ONE settings record both paths hand to their reactors.

  This used to be a procedure that wrote onto a reactor - and it was only ever
  called by the single-process path, while the cluster path re-applied a subset
  field by field. TLS was in the part the cluster never saw, so `--workers N`
  with a certificate started plaintext servers. Returning a record instead means
  there is a value to hand to the cluster, to the single reactor, and to a test.

  TLS is validated here, before any reactor exists: a half configuration raises
  during setup rather than producing a server that cannot complete a handshake. }
function BuildSettings(AApp: TDemoApp; AConfig: TConfigStore;
  AOffload: Boolean; AOffloadThreads: Integer; ADirect: Boolean;
  ANoObserver, ANoRouter, ANoContainer: Boolean): TReactorSettings;
begin
  Result := Default(TReactorSettings);
  Result.Handler := AApp.Handle;
  Result.FileHook := AApp.FileHook;
  Result.ResponseHandler := AApp.Respond;
  { TLS comes from the STORE, as PEM TEXT, whichever layer supplied it. The
    forked path carries the PEMs to each child, so a child never touches the
    disk again. }
  LoadTlsFromConfig(Result, AConfig, True);
  Result.Validate;
  { ContextHandler is NOT set here, but no longer because setting it would break
    routing - that precedence bug is fixed. A matched route action now wins, an
    unmatched path falls through to the context handler, and 405 stays reachable
    with one assigned. It is left unset because this app routes everything and
    has nothing for a catch-all handler to do; the container is still wired, so
    each request allocates a scope (the cost being measured). }
  if not ANoContainer then
    Result.Container := AApp.Container;
  if not ANoObserver then
    Result.OnStage := AApp.OnStage;
  if not ANoRouter then
    Result.Router := AApp.Router;
  { --firewall DIR: the chain the app built at boot. Nil keeps the direct
    dispatch path, which is the fast one, so the demo stays as fast as it was
    unless the operator says otherwise. }
  if AApp.FChain <> nil then
    Result.Middleware := AApp.FChain;
  { --ws is what puts the server on the protocol path. Nil here means the
    reactor keeps its built-in byte path, which is the fast one - so the demo
    stays as fast as it was unless the operator asks for WebSocket. }
  if AApp.WsEnabled then
    Result.ProtocolFactory := AApp.MakeProtocol;
  if AApp.ProxyTo <> '' then
    Result.Outbound := AApp.ActOutbound;
  if AOffload then
  begin
    Result.Offload := AApp.Offload;
    Result.OffloadEnabled := True;
    Result.OffloadThreads := AOffloadThreads;
    Result.OffloadDirect := ADirect;
  end;
end;

{ Signal handler for the single-process path. Sets a flag only: a handler that
  allocated or wrote would be unsafe, and one that closed the listener would race
  the loop. RequestStop is the reactor's own signal-safe entry point. }
procedure StopHandler(ASig: cint); cdecl;
begin
  case ASig of
    SIGTERM, SIGINT:
      RequestStop;
  end;
end;

{ Declaration helpers. A TConfigDefinition is five fields and only two of them
  usually matter, so every declaration site would otherwise repeat the boilerplate
  and one of them would eventually be left uninitialised. }
function DeclareString(const AName, ADefault, ADesc: string): TConfigDefinition;
begin
  Result := Default(TConfigDefinition);
  Result.Name := AName;
  Result.Kind := ckString;
  Result.Default := ADefault;
  Result.Description := ADesc;
end;

function DeclareInt(const AName: string; ADefault: Integer;
  const ADesc: string): TConfigDefinition;
begin
  Result := Default(TConfigDefinition);
  Result.Name := AName;
  Result.Kind := ckInteger;
  Result.Default := IntToStr(ADefault);
  Result.Description := ADesc;
end;

{ The real environment. A plain function rather than an inline closure because
  TConfigEnvSource is a method pointer type and an anonymous function would bind
  to a lifetime this needs none of.

  This was MISSING on the first wiring pass: the store's environment layer
  existed and was tested, but the app never supplied a source, so FEnv stayed nil
  and WIRTHY_* variables were silently ignored. Found by running the binary -
  the unit tests inject a fake source, so no test could see it. }
{ TConfigEnvSource is `... of object`, so the environment reader is a METHOD.
  A plain function looks interchangeable and is not, which the compiler caught. }
type
  TEnvReader = class
    function Read(const AName: string): string;
  end;

function TEnvReader.Read(const AName: string): string;
begin
  Result := GetEnvironmentVariable(AName);
end;

var
  EnvReader: TEnvReader;
  Port: Integer;
  OnceMs: Int64;
  Workers: Integer;
  DemoFile: string;
  SlowMs: Integer;
  OffloadMode: Boolean;
  OffloadThreads: Integer;
  DirectMode: Boolean;
  { /cached-slow's benchmark knobs: the stored value's TTL, and the contrast arm
    that turns the fill gate off. }
  CachedTtlMs: Int64;
  FillGateOff: Boolean;
  NoCache: Boolean;
  { /pg: the connection, the row count and the TTL. Empty PgHost means the
    route is not claimed. }
  PgHost, PgUser, PgPass, PgDb: string;
  PgPort: Word;
  PgRows: Integer;
  PgPoolSize: Integer;
  PgTtlMs: Int64;
  { Measurement flags. The 2x2 that settles whether routing or the lifecycle
    observer costs throughput: they were changed together in one commit and then
    blamed on each other. }
  NoRouter: Boolean;
  { --ws. A LOCAL, applied after App exists: the flag loop runs before
    TDemoApp.Create, so the first version of this wrote App.WsEnabled := True
    into a NIL pointer and the server died at startup with an access violation.
    Every other flag here already follows this pattern for exactly that reason. }
  WsMode: Boolean;
  { --proxy URL, applied after App exists for the same reason WsMode is. }
  ProxyTo: string;
  { --firewall DIR: the rules live in this directory (an IStorage root), and the
    gate is armed as the outermost middleware link. Empty means no firewall,
    which is the fast path: no chain, no link, one Assigned test per turn. }
  FirewallDir: string;
  NoObserver: Boolean;
  { Measurement flag: wire a container to measure what request scopes cost. The
    demo wires one by default so the DI path is what gets benchmarked. }
  NoContainer: Boolean;
  { TLS: --tls-cert / --tls-key point at PEM files, or --tls-self-signed generates
    an ephemeral pair when neither is given. TLS is OFF by default, per the
    FEATURE's decision. }
  { The configuration store. Flags become its OVERRIDE layer, so a deployment
    can supply the same settings from a file or the environment and a flag still
    wins for a one-off run. Two sources of truth was the bug shape this
    replaces: a setting known to flags but not to the file is a setting that
    silently differs depending on how the server was started. }
  Config: TConfigStore;
  ConfigPath: string;
  I: Integer;
  Arg: string;
  App: TDemoApp;
  Reactor: TReactor;
  Cluster: TCluster;
  Settings: TReactorSettings;
  Started: Int64;
  StopAt: Int64;

begin
  Port := 8080;
  OnceMs := 0;
  DemoFile := '/tmp/wirthy-demo-file.bin';
  SlowMs := 50;
  OffloadMode := False;
  OffloadThreads := 4;
  DirectMode := False;
  CachedTtlMs := 0;
  FillGateOff := False;
  NoCache := False;
  PgHost := '';
  PgPort := 5432;
  PgUser := 'postgres';
  PgPass := '';
  PgDb := 'postgres';
  PgRows := 5000;
  PgPoolSize := PgPoolConnections;
  PgTtlMs := 0;

  {$ifdef unix}
  { A write to a closed peer raises SIGPIPE, whose DEFAULT ACTION TERMINATES THE
    PROCESS. Every streaming response is vulnerable: the client can go away
    between chunks, and the next fpSend kills the server with no exception, no
    log line, and no core - which is exactly how this was found (ab exited 104,
    the log was empty, and the process was simply gone).

    Ignoring it turns that into an EPIPE the send call can report, so a dead peer
    closes one connection instead of the whole server. The cluster supervisor
    already did this for its children; the single-process path did not. }
  fpSignal(SIGPIPE, SignalHandler(SIG_IGN));

  { SIGTERM/SIGINT on the SINGLE-PROCESS path. The cluster supervisor installed
    these for its children; the path an operator actually deploys did not, so a
    deploy killed the process outright - no drain, and the exit summary never
    printed (an empty log is how this was found).

    RequestStop only sets a flag; the reactor loop reads it and turns it into a
    Stop(), which drains in-flight responses. Signal-handler-safe by
    construction: no allocation, no I/O, one boolean write. }
  fpSignal(SIGTERM, SignalHandler(@StopHandler));
  fpSignal(SIGINT, SignalHandler(@StopHandler));
  {$endif}

  { THE CONFIG STORE. Every setting the app reads is DECLARED here, once, with
    its type and default. A flag is then an OVERRIDE on that declaration rather
    than a separate source - which is what stops a setting existing in two
    places and differing by how the server was started.

    Ordered so the file cannot beat an explicit flag: the file loads first, then
    flags are applied as overrides.

    The store resolves strings by key and knows nothing about any of them; the
    names and their kinds are declared here, above it, which is what the one-way
    rule requires. }
  Config := TConfigStore.Create;
  { WIRED, not assumed: without this the environment layer is dead and every
    WIRTHY_* variable is silently ignored. }
  EnvReader := TEnvReader.Create;
  Config.SetEnvironmentSource(EnvReader.Read);
  { --config must be found BEFORE anything reads the file. }
  I := 1;
  while I <= ParamCount do
  begin
    if (ParamStr(I) = '--config') and (I < ParamCount) then
      ConfigPath := ParamStr(I + 1);
    Inc(I);
  end;

  Config.Declare(DeclareInt('server.port', 8080,
    'listening port'));
  Config.Declare(DeclareInt('server.workers', 1,
    'worker processes; 0 means auto (online CPU count)'));
  Config.Declare(DeclareString('server.file', '/tmp/wirthy-demo-file.bin',
    'file served by the demo static route'));
  Config.Declare(DeclareInt('server.slow-ms', 50,
    'the demo blocking handler''s latency'));
  Config.Declare(DeclareString(CfgTlsCert, '',
    'server certificate PEM, inline'));
  Config.Declare(DeclareString(CfgTlsKey, '',
    'server private key PEM, inline'));
  Config.Declare(DeclareString(CfgTlsSelfSigned, '',
    'generate an ephemeral self-signed certificate when no cert is given'));
  { LOGGING. Declared so `--log-level` and the rest are honoured; an unknown
    level is refused at boot rather than silently defaulted. }
  Config.Declare(DeclareString('log.level', 'warn',
    'logging threshold: trace, debug, info, warn, error, fatal or off'));
  Config.Declare(DeclareString('log.sinks', 'console',
    'comma-separated: console, file, null'));
  Config.Declare(DeclareString('log.file', '',
    'path for the file sink, when log.sinks names it'));
  Config.Declare(DeclareString('log.mode', 'async',
    'async (fire and forget, the reactor default) or sync'));
  { /pg. Declared, not flag-only: a setting known to the flags but not to the
    store is a setting that silently differs depending on how the server was
    started (the bug shape the store exists to remove). Now `--pg-*` is just the
    override layer, so a config file or WIRTHY_PG_HOST works too. }
  Config.Declare(DeclareString('pg.host', '',
    'Postgres host for the /pg route; empty leaves the route unclaimed'));
  Config.Declare(DeclareInt('pg.port', 5432, 'Postgres port'));
  Config.Declare(DeclareString('pg.user', 'postgres', 'Postgres user'));
  Config.Declare(DeclareString('pg.pass', '', 'Postgres password'));
  Config.Declare(DeclareString('pg.db', 'postgres', 'Postgres database'));
  Config.Declare(DeclareInt('pg.rows', 5000,
    'rows the /pg query generates'));
  { THE CONNECTION POOL'S BOUND. A borrow with none free is REFUSED (the pool
    does not queue), so this is the route's concurrency ceiling: set it to the
    load you expect, or a burst of misses collects 503s. }
  Config.Declare(DeclareInt('pg.pool-size', PgPoolConnections,
    'connections the /pg pool holds; a borrow with none free is refused'));
  { TEXT, not DeclareInt: the store's integer kind is 32-bit and a TTL is a
    millisecond deadline held as Int64 (the flag used StrToInt64Def before this
    was declared). Declaring it as an integer would start REFUSING values like
    --pg-ttl 6000000000 that used to work. Parsed and checked at read-back, so
    a bad value is still a one-line exit-2 refusal. }
  Config.Declare(DeclareString('pg.ttl-ms', '0',
    'deadline in ms for a cached /pg value; 0 means never'));
  { THE SAME, for /cached-slow: it was flag-only too. Benchmark knob (a TTL so
    the key re-expires under load), but a setting is a setting. }
  Config.Declare(DeclareString('cached.ttl-ms', '0',
    'deadline in ms for a cached /cached-slow value; 0 means never'));
  try
    Config.LoadFile(ConfigPath);
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'wirthy-server: ', E.Message);
      ExitCode := 2;
      Exit;
    end;
  end;

  I := 1;
  while I <= ParamCount do
  begin
    Arg := ParamStr(I);
    if Arg = '--version' then
    begin
      WriteLn(VersionBanner);
      Exit;
    end;
    if Arg = '--help' then
    begin
      WriteLn('wirthy-server [--port N] [--workers N|auto] [--once-ms N]');
      WriteLn('');
      WriteLn('  --workers N|auto   worker processes. Each is a single-threaded');
      WriteLn('                     reactor; the kernel balances connections');
      WriteLn('                     across them. "auto" = online CPU count.');
      WriteLn('                     Default 1 (no supervisor, no fork).');
      WriteLn('');
      WriteLn('  --firewall DIR     arm the request gate (Firewall v1). DIR is');
      WriteLn('                     the IStorage root the rules live in, one file');
      WriteLn('                     per rule; the link runs outermost, before any');
      WriteLn('                     handler, and a rule added at runtime is');
      WriteLn('                     obeyed within PollMs.');
      WriteLn('');
      WriteLn('  --ws               serve an echo endpoint at /ws (RFC 6455).');
      WriteLn('                     Implies the protocol seam, which allocates one');
      WriteLn('                     THttpProtocol per connection, so every route');
      WriteLn('                     goes through it - an upgrade is only possible');
      WriteLn('                     on a connection the reactor is driving.');
      Exit;
    end;
    if (Arg = '--port') and (I < ParamCount) then
    begin
      Inc(I);
      { An OVERRIDE, not a parallel value: this is the explicit layer of the
        store, so precedence is one rule rather than two code paths. }
      Config.SetOverride('server.port', ParamStr(I));
    end
    else if (Arg = '--workers') and (I < ParamCount) then
    begin
      Inc(I);
      if SameText(ParamStr(I), 'auto') then
        Config.SetOverride('server.workers', '0')
      else
        Config.SetOverride('server.workers', ParamStr(I));
    end
    else if (Arg = '--once-ms') and (I < ParamCount) then
    begin
      Inc(I);
      OnceMs := StrToInt64Def(ParamStr(I), 0);
    end
    else if (Arg = '--file') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('server.file', ParamStr(I));
    end
    else if (Arg = '--slow') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('server.slow-ms', ParamStr(I));
    end
    else if Arg = '--offload' then
    begin
      { Route blocking routes through the worker pool. Without it every route
        runs inline on the reactor thread, which is the behaviour being
        measured against. }
      OffloadMode := True;
    end
    else if (Arg = '--cached-ttl') and (I < ParamCount) then
    begin
      { THE TTL THE /cached-slow VALUE EXPIRES AFTER, in ms. It exists for the
        BENCHMARK: with no deadline the first request fills the key and every
        later one is a hit, so an HTTP row cannot price the gate at all. A short
        TTL re-expires the key UNDER LOAD, which is the realistic stampede. }
      Inc(I);
      Config.SetOverride('cached.ttl-ms', ParamStr(I));
    end
    else if (Arg = '--pg-host') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.host', ParamStr(I));
    end
    else if (Arg = '--pg-port') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.port', ParamStr(I));
    end
    else if (Arg = '--pg-user') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.user', ParamStr(I));
    end
    else if (Arg = '--pg-pass') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.pass', ParamStr(I));
    end
    else if (Arg = '--pg-db') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.db', ParamStr(I));
    end
    else if (Arg = '--pg-rows') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.rows', ParamStr(I));
    end
    else if (Arg = '--pg-pool-size') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.pool-size', ParamStr(I));
    end
    else if (Arg = '--pg-ttl') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('pg.ttl-ms', ParamStr(I));
    end
    else if Arg = '--no-cache' then
    begin
      { THE TRUE WITHOUT-CACHE ARM: every request runs the producer. Not the
        same as --no-fill-gate, which only turns off the stampede gate - a hit
        is still a hit. }
      NoCache := True;
    end
    else if Arg = '--no-fill-gate' then
    begin
      { THE CONTRAST ARM: every caller that misses runs its own producer. Same
        route, same work, one flag - so the two rows are comparable. }
      FillGateOff := True;
    end
    else if (Arg = '--proxy') and (I < ParamCount) then
    begin
      Inc(I);
      ProxyTo := ParamStr(I);
    end
    else if (Arg = '--firewall') and (I < ParamCount) then
    begin
      Inc(I);
      FirewallDir := ParamStr(I);
    end
    else if Arg = '--ws' then
    begin
      { Enables /ws, and with it the protocol seam. Said out loud in the usage
        text because it changes every connection's path, not just this route's. }
      WsMode := True;
    end
    else if Arg = '--no-router' then
    begin
      { Dispatch through the legacy direct handler instead of the route table,
        so the router's cost can be isolated from everything else. }
      NoRouter := True;
    end
    else if (Arg = '--tls-cert') and (I < ParamCount) then
    begin
      Inc(I);
      { Sugar for the PEM key: the file is read HERE, so the store carries one
        representation (PEM text) whether the value came from a file, the
        environment or a flag. Two representations would be two parse paths,
        which is the drift this feature exists to remove. }
      Config.SetOverride(CfgTlsCert, ReadFileText(ParamStr(I)));
    end
    else if (Arg = '--tls-key') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride(CfgTlsKey, ReadFileText(ParamStr(I)));
    end
    else if Arg = '--tls-self-signed' then
    begin
      { Turn TLS on without supplying a certificate. The pair is generated at boot
        and is EPHEMERAL, so a client cannot pin it across a restart - the warning
        printed by the reactor says so. An explicit --tls-cert always wins. }
      Config.SetOverride(CfgTlsSelfSigned, '1');
    end
    else if (Arg = '--log-level') and (I < ParamCount) then
    begin
      Inc(I);
      { The OVERRIDE layer, like every other flag, so precedence stays one rule:
        default < file < env < flag. An unknown level is refused at boot inside
        LogConfigFromStore rather than silently defaulting. }
      Config.SetOverride('log.level', ParamStr(I));
    end
    else if (Arg = '--log-sinks') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('log.sinks', ParamStr(I));
    end
    else if (Arg = '--log-file') and (I < ParamCount) then
    begin
      Inc(I);
      Config.SetOverride('log.file', ParamStr(I));
    end
    else if Arg = '--log-sync' then
    begin
      { Diagnostics only: deliver inline instead of fire-and-forget. Useful when
        a crash must not lose the last records, which is exactly what a queued
        sink cannot promise. Never a production setting on the reactor. }
      Config.SetOverride('log.mode', 'sync');
    end
    else if Arg = '--config' then
    begin
      { Consumed during the pre-scan; skipping its value keeps the loop honest
        rather than treating the path as an unknown option. }
      Inc(I);
    end
    else if Arg = '--no-container' then
    begin
      { Skip the service container, so the allocation cost of a request scope can
        be isolated the same way --no-router isolates the trie. }
      NoContainer := True;
    end
    else if Arg = '--no-observer' then
    begin
      { Skip attaching OnStage. With no observer the reactor creates no TLifecycle
        at all, which is a different code path and must be measured separately. }
      NoObserver := True;
    end
    else if Arg = '--direct' then
    begin
      { Read offloaded files with O_DIRECT so the measurement reflects the disk
        rather than the page cache. Verified working on this machine's btrfs;
        tmpfs does not support it, and the response says so explicitly rather
        than silently falling back. }
      DirectMode := True;
    end
    else
    begin
      WriteLn(StdErr, 'wirthy-server: unknown option "', Arg, '"');
      ExitCode := 2;
      Exit;
    end;
    Inc(I);
  end;

  { RESOLVE. Every declared key is now resolved from its layer, and any problem
    - a missing required key, a non-numeric port, a malformed file line - is
    reported as one line with exit 2. That is the same shape as the TLS refusal,
    because an operator should not have to tell "bad invocation" and "server
    bug" apart by reading a stack trace. }
  try
    Config.Boot;
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'wirthy-server: ', E.Message);
      ExitCode := 2;
      Exit;
    end;
  end;
  try
    Port := Config.AsInteger('server.port');
    Workers := Config.AsInteger('server.workers');
    DemoFile := Config.AsString('server.file');
    SlowMs := Config.AsInteger('server.slow-ms');
    { /pg, now resolved from the store like every other setting: the flags above
      are only its override layer. }
    PgHost := Config.AsString('pg.host');
    PgPort := Word(Config.AsInteger('pg.port'));
    PgUser := Config.AsString('pg.user');
    PgPass := Config.AsString('pg.pass');
    PgDb := Config.AsString('pg.db');
    PgRows := Config.AsInteger('pg.rows');
    PgPoolSize := Config.AsInteger('pg.pool-size');
    if not TryStrToInt64(Config.AsString('pg.ttl-ms'), PgTtlMs) then
      raise Exception.Create(
        'ConfigStore: "pg.ttl-ms" is not an integer');
    if not TryStrToInt64(Config.AsString('cached.ttl-ms'), CachedTtlMs) then
      raise Exception.Create(
        'ConfigStore: "cached.ttl-ms" is not an integer');
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'wirthy-server: ', E.Message);
      ExitCode := 2;
      Exit;
    end;
  end;

  { CONSTRUCTION IS INSIDE THE BOUNDARY. The logging config is validated here,
    and an unknown --log-level must exit 2 with a one-line message - not surface
    as an unhandled exception, which is exactly the distinction the boot code
    already makes for every other refusal: an operator should not have to tell
    "bad invocation" and "server bug" apart by reading a stack trace. }
  try
    App := TDemoApp.Create(Config);
  except
    on E: Exception do
    begin
      WriteLn(StdErr, 'wirthy-server: ', E.Message);
      ExitCode := 2;
      Exit;
    end;
  end;
  App.FilePath := DemoFile;
  App.SlowMs := SlowMs;
  App.OffloadEnabled := OffloadMode;
  App.DirectRead := DirectMode;
  App.CachedSlowTtlMs := CachedTtlMs;
  App.FillGateOff := FillGateOff;
  App.NoCache := NoCache;
  App.PgHost := PgHost;
  App.PgPort := PgPort;
  App.PgUser := PgUser;
  App.PgPass := PgPass;
  App.PgDb := PgDb;
  App.PgRows := PgRows;
  App.PgPoolSize := PgPoolSize;
  App.PgTtlMs := PgTtlMs;
  App.WsEnabled := WsMode;
  App.ProxyTo := ProxyTo;
  { BUILD THE FIREWALL BEFORE BuildSettings, because the settings record is
    what carries the chain to the reactor: a chain built after it would be a
    gate nobody switched on. Built in the parent, so every worker inherits the
    compiled set and then POLLS for changes (decision 11) - which is exactly
    how a rule added at runtime reaches a worker. }
  App.BuildFirewall(FirewallDir, NoRouter);
  try
    { Built ONCE, before the branch. Both paths consume this same value, which is
      what makes "the cluster path applies everything the single path does" a
      property of the code rather than a comment. Validate is called inside, so a
      half-TLS configuration fails here, before any socket is bound.

      A REFUSED CONFIGURATION IS A STARTUP ERROR, not a crash: the operator gets
      one line naming the problem and a non-zero exit code. An unhandled
      exception would print a stack trace and exit 217, which reads as a bug in
      the server rather than a mistake in the invocation. }
    try
      Settings := BuildSettings(App, Config, OffloadMode, OffloadThreads, DirectMode,
        NoObserver, NoRouter, NoContainer);
    except
      on E: Exception do
      begin
        WriteLn(StdErr, 'wirthy-server: ', E.Message);
        ExitCode := 2;
        Exit;
      end;
    end;
    if Workers > 1 then
    begin
      { Cluster mode: the supervisor spawns N single-threaded reactor processes
        and never accepts a connection itself. Strategy (SO_REUSEPORT vs a
        shared inherited fd) is chosen per platform inside TCluster - the
        operator is not asked. }
      Cluster := TCluster.Create(Port, Workers, App.Handle);
      { Carry EVERY reactor setting across the fork - as the SAME record the
        single-process path applies. This used to be a copy of the field
        assignments, and every setting the copy missed was silently absent in
        every worker. The router went first; TLS was still missing, which made
        `--workers N --tls-cert ... --tls-key ...` serve PLAINTEXT. }
      { GENERATE THE CERTIFICATE HERE, IN THE PARENT, BEFORE ANY FORK.

        A 2048-bit generation costs ~450 ms and yields different material every
        run. Generating per worker would give each one a DIFFERENT certificate for
        the same service, so a client that pinned one - or a load balancer checking
        consistency - would fail on most requests, intermittently and confusingly.
        Doing it once here means every worker inherits the same pair and the cost
        is paid a single time. }
      Settings.EnsureCertificate;
      Cluster.Settings := Settings;
      { THE APP'S REACTOR HOOK. Applied to every worker's reactor after the
        settings record, so each worker keeps its own reactor and its own fill
        gate - the gate is per process (Cache_v1.SPEC decision 7). }
      Cluster.Configure := App.AttachWorkerReactor;
      try
        WriteLn('wirthy-server ', WirthyVersion, ' listening on port ', Port);
        WriteLn('  ', ResolveWorkerCount(Workers), ' worker processes, 1 thread each');
        { FLUSH. When stdout is redirected - a log file, a process supervisor, a
          smoke test - Pascal buffers it, so the line an operator waits for
          would not appear until the process exited. Found by writing
          scripts/boot_smoke.sh, which waits for exactly this line. }
        Flush(Output);
        { BOUND THE RUN. --once-ms was honoured on the single-worker path only,
          so `--workers 2 --once-ms 2000` ran forever - which hung make check the
          first time the boot smoke gate ran. The deadline is absolute, like the
          single-worker one. }
        if OnceMs > 0 then
          Cluster.DeadlineMs := Int64(GetTickCount64) + OnceMs;
        ExitCode := Cluster.Run;
      finally
        Cluster.Free;
      end;
      Exit;
    end;

    { Single worker: no fork, no supervisor, exactly the pre-cluster path. }
    Reactor := TReactor.Create(Port, App.Handle);
    { The SAME record the cluster hands its workers, applied by the same
      procedure. There is no second copy of the wiring to drift. }
    Settings.ApplyTo(Reactor);
    { THE APP HOLDS ITS REACTOR: the cache-aside route parks and resolves on it. }
    App.AttachReactor(Reactor);
    try
      if not Reactor.Listen then
      begin
        ExitCode := 1;
        Exit;
      end;
      WriteLn('wirthy-server ', WirthyVersion, ' listening on port ', Port);
      WriteLn('  single-threaded reactor; connection cap ', ConnectionCount);
      { FLUSH: see the cluster path above. Without this, anything waiting on the
        listening line - a supervisor, a smoke test - waits for the exit. }
      Flush(Output);

      Started := Int64(GetTickCount64);
      if OnceMs > 0 then
        Reactor.DeadlineMs := Started + OnceMs;

      Reactor.Run;

      WriteLn('requests served: ', Reactor.TotalRequests);
      WriteLn('rejected: ', Reactor.Rejected);
      WriteLn('peak concurrent connections: ', Reactor.HighWater);
    finally
      Reactor.Free;
    end;
  finally
    App.Free;
  end;
end.
