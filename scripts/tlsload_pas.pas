program tlsload_pas;
{$mode delphi}{$H+}
{ A NATIVE TLS handshake driver, to test whether the Python client was the limiter.

  WHY THIS EXISTS. The Python load client is asyncio on one GIL. Every connection
  costs it an SSL object, its own ECDHE, and - with an RSA server certificate - an
  RSA signature verification, all serialised on one thread. Measurements showed the
  SERVER at only 62-65% of a core while handshake latency was 4-6 seconds, which is
  inconsistent with the server being the constraint. To find out, replace the client.

  WHAT THIS MEASURES. Each thread performs full TLS handshakes over socketpairs and
  records the DURATION OF EACH ONE. No TCP, no reactor scheduling, no Python: just
  the handshake work that both ends must do. If per-handshake latency here is
  milliseconds rather than seconds, then the multi-second latency seen end-to-end
  was not intrinsic to handshaking and the client was indeed implicated.

  IT USES THE REAL PRODUCTION PATH: NetTls sessions and the same mbedTLS build. The
  one thing it does not use is HttpClient, because that drives one blocking request
  per call and we need many concurrent handshakes.

  BUILD:
    fpc -Mdelphi -Sh -O2 -Crtio -Sa -Fldeps/mbedtls-3.6.7/library \
        -Fusrc/async -Fusrc/support -Fusrc/net -FUbuild -o build/tlsload_pas \
        scripts/tlsload_pas.pas
  RUN:
    build/tlsload_pas <conns> <threads>
}

uses
  cthreads, SysUtils, Classes, SyncObjs, BaseUnix, Sockets, Wirthy.NetTls, Wirthy.NetTcpConnect;

const
  MaxSamples = 200000;

type
  TSample = record
    Micros: Int64;
    Ok: Boolean;
  end;

  TShared = class
  public
    Lock: TCriticalSection;
    Samples: array[0..MaxSamples - 1] of TSample;
    Count: Integer;
    constructor Create;
    destructor Destroy; override;
    procedure Add(AOk: Boolean; AMicros: Int64);
  end;

  TWorker = class(TThread)
  private
    FShared: TShared;
    FPort: Integer;
    FQuota: Integer;
  protected
    procedure Execute; override;
  public
    constructor Create(AShared: TShared; APort, AQuota: Integer);
  end;

constructor TShared.Create;
begin
  inherited Create;
  Lock := TCriticalSection.Create;
  Count := 0;
end;

destructor TShared.Destroy;
begin
  Lock.Free;
  inherited Destroy;
end;

procedure TShared.Add(AOk: Boolean; AMicros: Int64);
begin
  Lock.Acquire;
  try
    if Count < MaxSamples then
    begin
      Samples[Count].Ok := AOk;
      Samples[Count].Micros := AMicros;
      Inc(Count);
    end;
  finally
    Lock.Release;
  end;
end;

constructor TWorker.Create(AShared: TShared; APort, AQuota: Integer);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FShared := AShared;
  FPort := APort;
  FQuota := AQuota;
end;

procedure TWorker.Execute;
var
  Pair: array[0..1] of cint;
  Cli: ITlsSession;
  CliCred: TTlsCredentials;
  CSt: TTlsStep;
  I, N: Integer;
  Ok: Boolean;
  T0: Int64;
  C: TTcpConnect;
  Addr: TResolvedAddr;
  R: TConnectResult;
  D: Int64;
  Pfd: TPollFd;
begin
  { A PURE CLIENT. No server session, so no shared key context - which is what
    crashed the socketpair version at >1 thread. A load generator only ever needs
    the client half, and this is the half that must scale. }
  CliCred := Default(TTlsCredentials);
  CliCred.Role := trClient;
  CliCred.VerifyPeer := False;

  for N := 1 to FQuota do
  begin
    T0 := Int64(GetTickCount64) * 1000;
    Ok := False;
    C := TTcpConnect.Create;
    try
      if ResolveAddr('127.0.0.1', FPort, Addr) = rrOk then
      begin
        R := C.BeginConnect(Addr, 5000);
        if R = ccInProgress then
        begin
          { Wait for writability, bounded. }
          D := Int64(GetTickCount64) + 5000;
          while (Int64(GetTickCount64) < D) and (R = ccInProgress) do
          begin
            Pfd.fd := C.Socket;
            Pfd.events := POLLOUT;
            Pfd.revents := 0;
            if FpPoll(@Pfd, 1, 5) > 0 then
              R := C.Advance;
          end;
        end;
        if R = ccConnected then
        begin
          Pair[1] := C.TakeSocket;
          if Pair[1] >= 0 then
          begin
            fpFcntl(Pair[1], F_SETFL, fpFcntl(Pair[1], F_GETFL, 0) or O_NONBLOCK);
            Cli := NewTlsSession;
            try
              CSt := Cli.Start(CliCred, Pair[1]);
              { WAIT FOR THE SOCKET BETWEEN STEPS. Calling Step repeatedly without
                polling burns the whole budget in microseconds and gives up before
                the server has replied - every connection then reports a fast
                failure, which looks like a spectacular throughput number. The
                first version did exactly that: 10,000 "handshakes" in 1.8 s at
                1 ms each, all of them failed. }
              for I := 0 to 4000 do
              begin
                if CSt = tsDone then
                begin
                  Ok := True;
                  Break;
                end;
                if CSt = tsFailed then
                  Break;
                if (CSt = tsWantRead) or (CSt = tsWantWrite) then
                begin
                  Pfd.fd := Pair[1];
                  if CSt = tsWantWrite then
                    Pfd.events := POLLOUT
                  else
                    Pfd.events := POLLIN;
                  Pfd.revents := 0;
                  FpPoll(@Pfd, 1, 50);
                end;
                CSt := Cli.Step;
              end;
            finally
              Cli.Close;
              fpClose(Pair[1]);
            end;
          end;
        end;
      end;
    finally
      C.Free;
    end;
    FShared.Add(Ok, Int64(GetTickCount64) * 1000 - T0);
  end;
end;

var
  Shared: TShared;
  Workers: array of TWorker;
  C, T, I, J, Quota, Done, Port: Integer;
  V: Int64;
  Tot, OkCount: Integer;
  Copy: array of Int64;
  T0: Int64;
  Elapsed: Double;

begin
  if ParamCount < 3 then
  begin
    WriteLn(StdErr, 'usage: ', ExtractFileName(ParamStr(0)),
      ' <port> <total_handshakes> <threads>');
    Halt(2);
  end;
  Port := StrToIntDef(ParamStr(1), 0);
  C := StrToIntDef(ParamStr(2), 1000);
  T := StrToIntDef(ParamStr(3), 4);
  if T < 1 then
    T := 1;

  { NO CERTIFICATE IS NEEDED. This is a pure CLIENT: it verifies nothing, so it
    needs no trust material, and it never holds a private key - which is also why
    it can safely run on many threads, unlike the socketpair version. }
  Shared := TShared.Create;
  Quota := C div T;
  SetLength(Workers, T);
  T0 := GetTickCount64;
  for I := 0 to T - 1 do
    Workers[I] := TWorker.Create(Shared, Port, Quota);
  for I := 0 to T - 1 do
    Workers[I].Start;
  for I := 0 to T - 1 do
  begin
    Workers[I].WaitFor;
    Workers[I].Free;
  end;
  Elapsed := (GetTickCount64 - T0) / 1000.0;

  Done := Shared.Count;
  Tot := 0;
  OkCount := 0;
  SetLength(Copy, Done);
  for I := 0 to Done - 1 do
  begin
    Copy[I] := Shared.Samples[I].Micros;
    if Shared.Samples[I].Ok then
      Inc(OkCount);
    Inc(Tot, Shared.Samples[I].Micros);
  end;
  Shared.Free;

  if Done = 0 then
  begin
    WriteLn('no samples');
    Halt(1);
  end;

  { Insertion sort: Done is a few thousand and this keeps the unit free of
    dependencies for a throwaway measurement. }
  for I := 1 to Done - 1 do
  begin
    J := I;
    V := Copy[I];
    while (J > 0) and (Copy[J - 1] > V) do
    begin
      Copy[J] := Copy[J - 1];
      Dec(J);
    end;
    Copy[J] := V;
  end;

  WriteLn(Format('threads           %d', [T]));
  WriteLn(Format('handshakes        %d ok, %d failed', [OkCount, Done - OkCount]));
  WriteLn(Format('wall_seconds      %.2f', [Elapsed]));
  WriteLn(Format('handshakes_per_s  %.0f', [Done / Elapsed]));
  WriteLn(Format('latency_min_ms    %.2f', [Copy[0] / 1000.0]));
  WriteLn(Format('latency_p50_ms    %.2f', [Copy[Done div 2] / 1000.0]));
  WriteLn(Format('latency_p95_ms    %.2f', [Copy[(Done * 95) div 100] / 1000.0]));
  WriteLn(Format('latency_p99_ms    %.2f', [Copy[(Done * 99) div 100] / 1000.0]));
  WriteLn(Format('latency_max_ms    %.2f', [Copy[Done - 1] / 1000.0]));
end.
