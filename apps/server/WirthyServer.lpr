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
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, Classes, SupportVersion, SupportSlice, HttpTypes, HttpParser,
  NetMultiplexer, ServerHttpReactor, ServerCluster;

const
  { The response path currently copies the whole body into ONE pooled buffer
    capped at BufClassLarge (16 KiB), so this is the largest file body that can
    be served at all. A real static-file handler would stream via sendfile and
    would not have this limit - noted, not fixed, because it is a buffering
    decision and not the blocking one under test. }
  MaxFileBytes = 14000;

type
  TDemoApp = class
    Requests: Int64;
    { The file the /file route reads. }
    FilePath: string;
    { How long /slow blocks for, in ms. }
    SlowMs: Integer;
    function Handle(const ARequest: TRequest;
      out AStatus: Word; out ABody: string): Boolean;
  end;

function TDemoApp.Handle(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
var
  F: TFileStream;
  Avail, Want: Integer;
begin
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
    if not FileExists(FilePath) then
    begin
      AStatus := 404;
      ABody := 'no file at ' + FilePath + #10;
      Exit(True);
    end;
    F := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
    try
      { The CURRENT response path copies the whole body into one buffer capped
        at BufClassLarge (16 KiB), so a larger file cannot be served at all - the
        connection would be closed. Truncating here makes the demo honest and
        keeps the blocking question separate from the buffering limit. }
      Avail := F.Size;
      Want := Avail;
      if Want > MaxFileBytes then
        Want := MaxFileBytes;
      SetLength(ABody, Want);
      if Want > 0 then
        F.ReadBuffer(ABody[1], Want);
      if Avail > Want then
        ABody := ABody + #10 + '[truncated: file is ' + IntToStr(Avail) +
          ' bytes, response cap is ' + IntToStr(MaxFileBytes) + ']'#10;
    finally
      F.Free;
    end;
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
  try
    if Workers > 1 then
    begin
      { Cluster mode: the supervisor spawns N single-threaded reactor processes
        and never accepts a connection itself. Strategy (SO_REUSEPORT vs a
        shared inherited fd) is chosen per platform inside TCluster - the
        operator is not asked. }
      Cluster := TCluster.Create(Port, Workers, App.Handle);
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
