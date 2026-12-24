program pg_bench;
{$mode delphi}{$H+}
{ What the Postgres driver costs, and what the reactor claim is worth.

  TWO ARMS, because they answer two different questions.

  ARM 1 - PARSE FLOOR, in process, no server. A recorded DataRow of 16 columns
  is fed to `PgParseDataRow` in a loop. What this prices is OUR side: framing
  the message, decoding each column by type OID and building the row map in the
  arena. A number here that is small next to the round trip says the client
  adds nothing worth optimising before the network does.

  ARM 2 - THE REACTOR CLAIM, against a REAL server: N connections on ONE
  thread, driven by the multiplexer the reactor uses, all in flight at once.
  This is the capability the FEATURE says only the reactor can show -
  "thousands of queries in flight on one thread, no thread per connection,
  which a blocking client library hides". So the measurement is a SWEEP over
  concurrency: if the number is flat, one thread is the cap and the claim is
  false; if it rises with N it is the thing the feature promised.

  WHAT THIS IS NOT. It is not a comparison against libpq: there is no packaged
  client in this tree to compare with, and a number without its opposite is a
  number nobody can act on. `pgbench` (the Postgres project's own client) is
  run by `make pg-bench` beside this for the reference figure - it is the
  equivalent of using `ab` to keep our own load generator honest.

  USAGE: pg_bench <mode> [args]
    parse <columns> <iterations>
    fanout <host> <port> <user> <password> <database> <connections> <seconds>
}

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, BaseUnix, Sockets,
  Wirthy.Slice, Wirthy.Arena, Wirthy.Serializable,
  Wirthy.NetMultiplexer, Wirthy.NetTcpConnect,
  Wirthy.PgProtocol, Wirthy.PgQuery, Wirthy.PgConn, Wirthy.DbConnProtocol;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64; inline;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

{ ---- byte helpers for building a recorded server reply ---- }
function BE16(AValue: Word): AnsiString;
begin
  Result := AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

function BE32(AValue: LongWord): AnsiString;
begin
  Result := AnsiChar((AValue shr 24) and $FF) + AnsiChar((AValue shr 16) and $FF) +
            AnsiChar((AValue shr 8) and $FF) + AnsiChar(AValue and $FF);
end;

{ A RowDescription payload for AColumns identical `cN` int4 columns. }
function RowDesc(AColumns: Integer): AnsiString;
var
  I: Integer;
begin
  Result := BE16(AColumns);
  for I := 0 to AColumns - 1 do
    Result := Result + 'c' + IntToStr(I) + #0 + BE32(0) + BE16(0) +
      BE32(23) + BE16(4) + BE32(0) + BE16(0);   { oid 23 = int4 }
end;

{ A DataRow payload of AColumns int4 values. }
function DataRow(AValue, AColumns: Integer): AnsiString;
var
  I: Integer;
  V: AnsiString;
begin
  Result := BE16(AColumns);
  V := AnsiString(IntToStr(AValue));
  for I := 0 to AColumns - 1 do
    Result := Result + BE32(Length(V)) + V;
end;

{ ===== ARM 1: the parse floor ===== }

procedure BenchParse(AColumns, AIterations: Integer);
var
  Cols: TPgColumns;
  RowDescPayload, RowPayload: AnsiString;
  Err: string;
  Arena: TArena;
  Row: TSerializable;
  T0, T1: Int64;
  I: Integer;
  UsPer: Double;
begin
  RowDescPayload := RowDesc(AColumns);
  RowPayload := DataRow(42, AColumns);
  if not PgParseRowDescription(
    SliceOf(PByte(PAnsiChar(RowDescPayload)), PtrUInt(Length(RowDescPayload))),
    Cols, Err) then
  begin
    WriteLn('RowDescription parse failed: ', Err);
    Halt(1);
  end;

  Arena.Init(1 shl 20, True);
  try
    T0 := NowNs;
    for I := 1 to AIterations do
    begin
      Arena.Reset;
      if not PgParseDataRow(
        SliceOf(PByte(PAnsiChar(RowPayload)), PtrUInt(Length(RowPayload))),
        Cols, @Arena, Row, Err) then
      begin
        WriteLn('DataRow parse failed: ', Err);
        Halt(1);
      end;
    end;
    T1 := NowNs;
  finally
    Arena.Done;
  end;

  UsPer := (T1 - T0) / AIterations / 1000;
  WriteLn(Format('parse: %d columns, %d rows   %8.3f us/row   %10.0f rows/s',
    [AColumns, AIterations, UsPer, 1e6 / UsPer]));
  WriteLn(Format('  a 1000-row result set costs %.1f ms of client CPU',
    [UsPer * 1000 / 1000]));
end;

{ ===== ARM 2: N connections on one thread ===== }

type
  { ONE IN-FLIGHT QUERY. The protocol adapter owns the messages; this holds the
    socket, the state and the counters. }
  TPeer = record
    Fd: Integer;
    Proto: TDbConnProtocol;
    Ready: Boolean;      { handshake done }
    InFlight: Integer;   { queries sent and not yet answered }
    Sent: Integer;
    Done: Integer;
    Failed: Boolean;
  end;

  { Connecting is a state machine of its own: BeginConnect, wait for write,
    Advance. This keeps it out of the fan-out loop. }
  TConnector = record
    Connect: TTcpConnect;
    Fd: Integer;
    Done: Boolean;
    Failed: Boolean;
  end;

var
  FPeers: array of TPeer;
  FConnect: array of TConnector;

procedure CloseAll;
var
  I: Integer;
begin
  for I := 0 to High(FPeers) do
    if FPeers[I].Fd >= 0 then
    begin
      fpClose(FPeers[I].Fd);
      FPeers[I].Fd := -1;
    end;
end;

function SendAll(AFd: Integer; const AData: AnsiString): Boolean;
var
  Sent, N: Integer;
begin
  Sent := 0;
  while Sent < Length(AData) do
  begin
    N := fpSend(AFd, PAnsiChar(@AData[Sent + 1]), Length(AData) - Sent, 0);
    if N <= 0 then
      Exit(False);
    Inc(Sent, N);
  end;
  Result := True;
end;

{ Push whatever the adapter has queued out through the socket. }
function FlushPeer(var APeer: TPeer): Boolean;
var
  Out_: TSlice;
  S: AnsiString;
begin
  Result := True;
  Out_ := APeer.Proto.TakeOutput;
  if Out_.Len = 0 then
    Exit;
  SetLength(S, Out_.Len);
  Move(Out_.P^, S[1], Out_.Len);
  Result := SendAll(APeer.Fd, S);
end;

{ One readiness event on a peer: read, hand to the adapter, flush. }
function StepPeer(var APeer: TPeer): Boolean;
var
  Buf: array[0..65535] of Byte;
  N: Integer;
begin
  Result := False;
  N := fpRecv(APeer.Fd, @Buf[0], SizeOf(Buf), 0);
  if N <= 0 then
    Exit;
  APeer.Proto.OnData(SliceOf(@Buf[0], PtrUInt(N)));
  if not FlushPeer(APeer) then
    Exit;
  Result := True;
end;

procedure BenchFanout(const AHost: AnsiString; APort: Word;
  const AUser, APass, ADb: string; AConnections, ASeconds: Integer);
var
  I, Ready, Ev: Integer;
  Addr: TResolvedAddr;
  RR: TResolveResult;
  R: TConnectResult;
  Mux: TIoMultiplexer;
  EvBuf: array[0..255] of TIoEvent;
  Deadline, Start, Elapsed: Int64;
  Cfg: TDbConnConfig;
  TotalDone: Integer;
  PeerIdx: Integer;
  Seconds: Double;
  Failed: Integer;
begin
  RR := ResolveAddr(AHost, APort, Addr);
  if RR <> rrOk then
  begin
    WriteLn('cannot resolve ', AHost);
    Halt(1);
  end;

  SetLength(FPeers, AConnections);
  SetLength(FConnect, AConnections);
  for I := 0 to AConnections - 1 do
  begin
    FPeers[I].Fd := -1;
    FPeers[I].Proto := nil;
    FPeers[I].Ready := False;
    FPeers[I].InFlight := 0;
    FPeers[I].Sent := 0;
    FPeers[I].Done := 0;
    FPeers[I].Failed := False;
    FConnect[I].Connect := TTcpConnect.Create;
    R := FConnect[I].Connect.BeginConnect(Addr, 5000);
    if R = ccInProgress then
    begin
      FConnect[I].Done := False;
      FConnect[I].Failed := False;
    end
    else
    begin
      FConnect[I].Done := True;
      FConnect[I].Failed := R <> ccConnected;
    end;
  end;

  Mux := CreateMultiplexer;
  try
    { ---- connect all N concurrently, then start the startup message on each }
    Deadline := Int64(GetTickCount64) + 10000;
    Ready := 0;
    while (Ready < AConnections) and (Int64(GetTickCount64) < Deadline) do
    begin
      for I := 0 to AConnections - 1 do
        if (not FConnect[I].Done) and (FConnect[I].Connect.Socket >= 0) then
          Mux.Watch(FConnect[I].Connect.Socket, [BW_IOWrite], PtrUInt(I + 1));
      Ev := Mux.Wait(@EvBuf[0], Length(EvBuf), 50);
      for I := 0 to Ev - 1 do
      begin
        PeerIdx := Integer(EvBuf[I].Tag) - 1;
        if (PeerIdx < 0) or (PeerIdx >= AConnections) then
          Continue;
        if FConnect[PeerIdx].Done then
          Continue;
        R := FConnect[PeerIdx].Connect.Advance;
        if R <> ccInProgress then
        begin
          FConnect[PeerIdx].Done := True;
          FConnect[PeerIdx].Failed := R <> ccConnected;
          if FConnect[PeerIdx].Failed then
            WriteLn('connect failed for peer ', PeerIdx)
          else
            Inc(Ready);
        end;
      end;
      { Peers whose connect finished in one shot are ready too. }
      Ready := 0;
      for I := 0 to AConnections - 1 do
        if FConnect[I].Done and (not FConnect[I].Failed) then
          Inc(Ready);
    end;
    if Ready < AConnections then
    begin
      WriteLn('only ', Ready, ' of ', AConnections, ' connected');
      CloseAll;
      Exit;
    end;

    { ---- the handshake, all at once ---- }
    for I := 0 to AConnections - 1 do
    begin
      FPeers[I].Fd := FConnect[I].Connect.TakeSocket;
      SetNonBlocking(FPeers[I].Fd);
      Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := AUser;
      Cfg.Password := APass;
      Cfg.Database := ADb;
      Cfg.Slot := I + 1;
      Cfg.ClientNonce := '';
      Cfg.Wake := nil;
      FPeers[I].Proto := TDbConnProtocol.Create(nil, I + 1, Cfg);
      FPeers[I].Proto.Start;
      FlushPeer(FPeers[I]);
      Mux.Watch(FPeers[I].Fd, [BW_IORead], PtrUInt(I + 1));
    end;

    Deadline := Int64(GetTickCount64) + 10000;
    Ready := 0;
    while (Ready < AConnections) and (Int64(GetTickCount64) < Deadline) do
    begin
      Ready := 0;
      for I := 0 to AConnections - 1 do
      begin
        if FPeers[I].Proto.Conn.State = dcReady then
          Inc(Ready);
        if FPeers[I].Proto.Conn.State = dcFailed then
          WriteLn('handshake failed: ', FPeers[I].Proto.Conn.ErrorText);
      end;
      if Ready >= AConnections then
        Break;
      Ev := Mux.Wait(@EvBuf[0], Length(EvBuf), 50);
      for I := 0 to Ev - 1 do
      begin
        PeerIdx := Integer(EvBuf[I].Tag) - 1;
        if (PeerIdx < 0) or (PeerIdx >= AConnections) then
          Continue;
        if not StepPeer(FPeers[PeerIdx]) then
          FPeers[PeerIdx].Failed := True;
      end;
    end;
    if Ready < AConnections then
    begin
      WriteLn('only ', Ready, ' of ', AConnections, ' authenticated (last: ',
        FPeers[AConnections - 1].Proto.Conn.ErrorText, ')');
      CloseAll;
      Exit;
    end;

    { ---- NOW THE MEASUREMENT: every peer fires a query, all in flight ---- }
    Deadline := Int64(GetTickCount64) + Int64(ASeconds) * 1000;
    Start := Int64(GetTickCount64);
    TotalDone := 0;
    while Int64(GetTickCount64) < Deadline do
    begin
      { Re-fire: anything not in flight gets a query. }
      for I := 0 to AConnections - 1 do
      begin
        if FPeers[I].Failed then
          Continue;
        if FPeers[I].InFlight = 0 then
        begin
          if FPeers[I].Proto.Submit('SELECT $1::int4 AS id', ['1']) > 0 then
          begin
            if not FlushPeer(FPeers[I]) then
              FPeers[I].Failed := True
            else
            begin
              Inc(FPeers[I].InFlight);
              Inc(FPeers[I].Sent);
            end;
          end;
        end;
      end;
      Ev := Mux.Wait(@EvBuf[0], Length(EvBuf), 20);
      for I := 0 to Ev - 1 do
      begin
        PeerIdx := Integer(EvBuf[I].Tag) - 1;
        if (PeerIdx < 0) or (PeerIdx >= AConnections) then
          Continue;
        if not StepPeer(FPeers[PeerIdx]) then
          FPeers[PeerIdx].Failed := True
        else if (FPeers[PeerIdx].InFlight > 0) and
                (FPeers[PeerIdx].Proto.Conn.State = dcReady) then
        begin
          Inc(FPeers[PeerIdx].Done);
          Dec(FPeers[PeerIdx].InFlight);
          Inc(TotalDone);
        end;
      end;
    end;

    Elapsed := Int64(GetTickCount64) - Start;
    Seconds := Elapsed / 1000;
    if Seconds <= 0 then
      Seconds := 1;
    Failed := 0;
    for I := 0 to AConnections - 1 do
      if FPeers[I].Failed then
        Inc(Failed);
    WriteLn(Format('fanout: %3d connections on ONE thread   %8.0f queries/s  ' +
      '(%.2f s, %d failed)', [AConnections, TotalDone / Seconds, Seconds, Failed]));
  finally
    Mux.Free;
    CloseAll;
    for I := 0 to AConnections - 1 do
    begin
      FPeers[I].Proto.Free;
      FConnect[I].Connect.Free;
    end;
  end;
end;

var
  Mode: string;
begin
  Mode := ParamStr(1);
  if Mode = 'parse' then
    BenchParse(StrToIntDef(ParamStr(2), 16), StrToIntDef(ParamStr(3), 20000))
  else if Mode = 'fanout' then
    BenchFanout(AnsiString(ParamStr(2)), Word(StrToIntDef(ParamStr(3), 5432)),
      ParamStr(4), ParamStr(5), ParamStr(6),
      StrToIntDef(ParamStr(7), 32), StrToIntDef(ParamStr(8), 2))
  else
  begin
    WriteLn('usage: pg_bench parse <columns> <iterations>');
    WriteLn('       pg_bench fanout <host> <port> <user> <pass> <db> ' +
      '<connections> <seconds>');
    Halt(2);
  end;
end.
