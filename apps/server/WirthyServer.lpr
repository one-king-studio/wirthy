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
  {$ifdef unix}cthreads, cwstring, BaseUnix,{$endif}
  SysUtils, Classes, SupportVersion, SupportSlice, HttpTypes, HttpParser,
  NetMultiplexer, ServerHttpReactor, ServerCluster, ServerWorkPool, HttpResponse;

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

type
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
    { /stream's remaining byte count. Per-app and therefore per-process state. }
    FStreamLeft: Integer;
    function Handle(const ARequest: TRequest;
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

var
  Port: Integer;
  OnceMs: Int64;
  Workers: Integer;
  DemoFile: string;
  SlowMs: Integer;
  OffloadMode: Boolean;
  OffloadThreads: Integer;
  DirectMode: Boolean;
  I: Integer;
  Arg: string;
  App: TDemoApp;
  Reactor: TReactor;
  Cluster: TCluster;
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
  {$endif}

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
      Exit;
    end;
    if (Arg = '--port') and (I < ParamCount) then
    begin
      Inc(I);
      Port := StrToIntDef(ParamStr(I), 8080);
    end
    else if (Arg = '--workers') and (I < ParamCount) then
    begin
      Inc(I);
      if SameText(ParamStr(I), 'auto') then
        Workers := 0            { ResolveWorkerCount maps <= 0 to nproc }
      else
        Workers := StrToIntDef(ParamStr(I), 1);
    end
    else if (Arg = '--once-ms') and (I < ParamCount) then
    begin
      Inc(I);
      OnceMs := StrToInt64Def(ParamStr(I), 0);
    end
    else if (Arg = '--file') and (I < ParamCount) then
    begin
      Inc(I);
      DemoFile := ParamStr(I);
    end
    else if (Arg = '--slow') and (I < ParamCount) then
    begin
      Inc(I);
      SlowMs := StrToIntDef(ParamStr(I), 50);
    end
    else if Arg = '--offload' then
    begin
      { Route blocking routes through the worker pool. Without it every route
        runs inline on the reactor thread, which is the behaviour being
        measured against. }
      OffloadMode := True;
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

  App := TDemoApp.Create;
  App.FilePath := DemoFile;
  App.SlowMs := SlowMs;
  App.OffloadEnabled := OffloadMode;
  App.DirectRead := DirectMode;
  try
    if Workers > 1 then
    begin
      { Cluster mode: the supervisor spawns N single-threaded reactor processes
        and never accepts a connection itself. Strategy (SO_REUSEPORT vs a
        shared inherited fd) is chosen per platform inside TCluster - the
        operator is not asked. }
      Cluster := TCluster.Create(Port, Workers, App.Handle);
      { Carry the offload settings across the fork. Without this,
        `--workers N --offload` would silently not offload, because each worker
        builds its own reactor. }
      if OffloadMode then
      begin
        Cluster.Offload := App.Offload;
        Cluster.OffloadEnabled := True;
        Cluster.OffloadThreads := OffloadThreads;
        Cluster.OffloadDirect := DirectMode;
      end;
      try
        WriteLn('wirthy-server ', WirthyVersion, ' listening on port ', Port);
        WriteLn('  ', ResolveWorkerCount(Workers), ' worker processes, 1 thread each');
        ExitCode := Cluster.Run;
      finally
        Cluster.Free;
      end;
      Exit;
    end;

    { Single worker: no fork, no supervisor, exactly the pre-cluster path. }
    Reactor := TReactor.Create(Port, App.Handle);
    { Always available: serving a static file needs no configuration and no
      worker, so it is wired unconditionally. }
    Reactor.FileHook := App.FileHook;
    Reactor.ResponseHandler := App.Respond;
    if OffloadMode then
    begin
      Reactor.Offload := App.Offload;
      Reactor.OffloadThreads := OffloadThreads;
      Reactor.OffloadDirect := DirectMode;
    end;
    try
      if not Reactor.Listen then
      begin
        ExitCode := 1;
        Exit;
      end;
      WriteLn('wirthy-server ', WirthyVersion, ' listening on port ', Port);
      WriteLn('  single-threaded reactor; connection cap ', ConnectionCount);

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
