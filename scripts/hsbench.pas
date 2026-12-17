program hsbench;
{$mode delphi}{$H+}
{ PURE handshake cost, in-process, over socketpairs - no network, no load client.

  WHY THIS EXISTS. The reactor's handshake rate was measured end-to-end with a
  Python TLS client, and that number mixes the server's CPU with the client's.
  This runs BOTH halves of the handshake in one process with no I/O wait, so it
  measures crypto and protocol work and nothing else.

  IT SPLITS TWO THINGS THAT LOOK LIKE ONE. The first line is the whole handshake;
  the second times only Start() with no steps, which is the fixed per-connection
  setup. That distinction decides where to optimise: setup being cheap means the
  cost is in the handshake itself, not in our code around it.

  BUILD (the -O2 matters; a debug build understates it):
    fpc -Mdelphi -Sh -O2 -Crtio -Sa -gl -Fldeps/mbedtls-3.6.7/library \
        -Fusrc/async -Fusrc/support -Fusrc/net -FUbuild -o build/hsbench \
        scripts/hsbench.pas
  RUN (needs build/hsbench/cert.pem and key.pem; RSA and ECDSA both work, which
  is how the two were compared):
    ./build/hsbench }
uses cthreads, SysUtils, DateUtils, BaseUnix, Sockets, Wirthy.NetTls;

var
  CertPem, KeyPem: string;

function RunOne(AVerify: Boolean): Boolean;
var
  Pair: array[0..1] of cint;
  Srv, Cli: ITlsSession;
  SC, CC: TTlsCredentials;
  SSt, CSt: TTlsStep;
  I: Integer;
begin
  Result := False;
  if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @Pair[0]) <> 0 then Exit;
  fpFcntl(Pair[0], F_SETFL, fpFcntl(Pair[0], F_GETFL, 0) or O_NONBLOCK);
  fpFcntl(Pair[1], F_SETFL, fpFcntl(Pair[1], F_GETFL, 0) or O_NONBLOCK);
  SC := Default(TTlsCredentials); SC.Role := trServer;
  SC.CertPem := CertPem; SC.KeyPem := KeyPem;
  CC := Default(TTlsCredentials); CC.Role := trClient;
  CC.VerifyPeer := AVerify;
  if AVerify then begin CC.CaPem := CertPem; CC.Host := 'localhost'; end;
  Srv := NewTlsSession; Cli := NewTlsSession;
  try
    SSt := Srv.Start(SC, Pair[0]);
    CSt := Cli.Start(CC, Pair[1]);
    for I := 0 to 500 do
    begin
      if SSt <> tsDone then SSt := Srv.Step;
      if CSt <> tsDone then CSt := Cli.Step;
      if (SSt = tsDone) and (CSt = tsDone) then Exit(True);
      if (SSt = tsFailed) or (CSt = tsFailed) then Exit(False);
    end;
  finally
    Srv.Close; Cli.Close; fpClose(Pair[0]); fpClose(Pair[1]);
  end;
end;

var
  T0: TDateTime;
  P2: array[0..1] of cint;
  SCx: TTlsCredentials;
  Sx: ITlsSession;
  N, I, Ok: Integer;
  Elapsed, PerSec: Double;
  F: Text;
  S: string;
begin
  Assign(F, 'build/hsbench/cert.pem'); Reset(F); CertPem := '';
  while not EOF(F) do begin ReadLn(F, S); CertPem := CertPem + S + #10; end; Close(F);
  Assign(F, 'build/hsbench/key.pem'); Reset(F); KeyPem := '';
  while not EOF(F) do begin ReadLn(F, S); KeyPem := KeyPem + S + #10; end; Close(F);

  { Warm up: the first handshake pays one-time setup. }
  RunOne(False);
  N := 200;
  Ok := 0;
  T0 := Now;
  for I := 1 to N do
    if RunOne(False) then Inc(Ok);
  Elapsed := (Now - T0) * 86400.0;
  PerSec := Ok / Elapsed;
  WriteLn(Format('full handshake: ok=%d elapsed=%.2fs -> %.0f/s (%.2f ms each)',
    [Ok, Elapsed, PerSec, 1000.0 / PerSec]));

  { Now time ONLY Start/NewTlsSession per connection, with no handshake steps:
    that is the fixed per-connection setup cost. }
  Ok := 0;
  T0 := Now;
  for I := 1 to N do
  begin
    if fpSocketPair(AF_UNIX, SOCK_STREAM, 0, @P2[0]) <> 0 then Continue;
    fpFcntl(P2[0], F_SETFL, fpFcntl(P2[0], F_GETFL, 0) or O_NONBLOCK);
    fpFcntl(P2[1], F_SETFL, fpFcntl(P2[1], F_GETFL, 0) or O_NONBLOCK);
    SCx := Default(TTlsCredentials); SCx.Role := trServer;
    SCx.CertPem := CertPem; SCx.KeyPem := KeyPem;
    Sx := NewTlsSession;
    try
      Sx.Start(SCx, P2[0]);
      Inc(Ok);
    finally
      Sx.Close; fpClose(P2[0]); fpClose(P2[1]);
    end;
  end;
  Elapsed := (Now - T0) * 86400.0;
  WriteLn(Format('setup only (Start, no steps): ok=%d -> %.0f/s (%.3f ms each)',
    [Ok, Ok / Elapsed, 1000.0 * Elapsed / Ok]));
end.
