program my_bench;
{$mode delphi}{$H+}
{ What the MySQL CLASSIC driver costs, and what concurrency is worth.

  TWO ARMS, the same two the Postgres bench measures, because the same two
  questions are asked:

  ARM 1 - PARSE FLOOR, in process, no server. A recorded 16-column row packet
  is fed to TMyQueryResult in a loop. Prices OUR side: the length-encoded
  reads, the per-type decode, the arena map build. Small next to a round trip
  means the client is not the thing to optimise.

  ARM 2 - SEQUENTIAL THROUGHPUT, against a REAL server with the blocking
  client: one connection, one query at a time, `SELECT 1`. That is what
  Wirthy.MyClient gives a CLI or a worker today.

  WHAT THIS DOES NOT MEASURE: the fanout arm. The Postgres bench drives N
  connections on ONE thread, because Wirthy.DbConnProtocol is an
  IConnectionProtocol for the reactor. MySQL has no such adapter yet - the
  classic protocol's units (MyProtocol/MyAuth/MyQuery) are pure and a fanout
  could be written over the multiplexer, but it is not built, so it is not
  measured. Stated rather than hidden: a number for a thing that does not
  exist would be fiction.

  REFERENCE CLIENT: mysqlslap (the MySQL project's own) runs beside the
  blocking arm for the same query, the same way pgbench sits beside the
  Postgres numbers.

  USAGE: my_bench <mode> [args]
    parse <columns> <iterations>
    seq <host> <port> <user> <password> <seconds>
}

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, ctypes, BaseUnix, Sockets,
  Wirthy.Arena, Wirthy.Serializable, Wirthy.Slice,
  Wirthy.NetMultiplexer, Wirthy.NetTcpConnect,
  Wirthy.MyProtocol, Wirthy.MyQuery, Wirthy.MyClient, Wirthy.MyConn,
  Wirthy.MyConnProtocol;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  PTimeSpec = ^TTimeSpec;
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

{ ---- byte helpers for building recorded packets ---- }
function LenEncInt(AValue: Integer): AnsiString;
begin
  if AValue < 251 then
    Result := AnsiChar(AValue)
  else
    Result := AnsiChar($FC) + AnsiChar(AValue and $FF) +
      AnsiChar((AValue shr 8) and $FF);
end;

{ A ColumnDefinition payload for a `cN` LONG column (type 3 = MyTypeLong). }
function ColDef(const AName: string): AnsiString;
begin
  Result := LenEncInt(3) + 'def' + LenEncInt(0) + LenEncInt(0) +
    LenEncInt(0) + LenEncInt(Length(AName)) + AName + LenEncInt(0) +
    #12 +                 { fixed-length marker }
    #$3F#$00 +            { charset }
    #$02#$00#$00#$00 +    { column length 2 }
    AnsiChar(MyTypeLong) +   { type 3 }
    #$81#$00 +            { flags }
    #$00 +                { decimals }
    #$00#$00;             { filler }
end;

{ A row packet of AColumns values of 1-4 digits each. }
function RowPkt(const AValues: array of Integer): AnsiString;
var
  I: Integer;
  V: AnsiString;
begin
  Result := '';
  for I := 0 to High(AValues) do
  begin
    V := AnsiString(IntToStr(AValues[I]));
    Result := Result + LenEncInt(Length(V)) + V;
  end;
end;

{ ===== ARM 1: the parse floor ===== }

procedure BenchParse(AColumns, ARowsPerSet, AIterations: Integer);
var
  R: TMyQueryResult;
  RowP: AnsiString;
  I, J: Integer;
  T0, T1: Int64;
  UsPerRow: Double;
  Values: array of Integer;
  State: TMyResultState;
  Cols: array of AnsiString;
begin
  { ROWS ARE WHAT IS PRICED, so the result set carries ARowsPerSet rows and
    the column definitions are parsed ONCE per set: 16 column definitions per
    row would otherwise dominate — the first version reported 13.8 us/row,
    which was mostly our column-definition parsing, not row decoding. With the
    column cost amortised the number is per-row and comparable with the
    Postgres arm's. }
  R := TMyQueryResult.Create;
  try
    SetLength(Values, AColumns);
    for J := 0 to AColumns - 1 do
      Values[J] := 1000 + J;
    RowP := RowPkt(Values);

    SetLength(Cols, AColumns);
    for J := 0 to AColumns - 1 do
      Cols[J] := ColDef('c' + IntToStr(J));

    T0 := NowNs;
    for I := 1 to AIterations do
    begin
      R.Reset;
      State := R.Feed(Byte(AColumns), PByte(PAnsiChar(LenEncInt(AColumns))),
        Length(LenEncInt(AColumns)));
      for J := 0 to AColumns - 1 do
        State := R.Feed($03, PByte(PAnsiChar(Cols[J])), Length(Cols[J]));
      State := R.Feed($FE, PByte(PAnsiChar(#$05#$00#$00#$02#$00)), 5);
      for J := 1 to ARowsPerSet do
        State := R.Feed($03, PByte(PAnsiChar(RowP)), Length(RowP));
      State := R.Feed($FE, PByte(PAnsiChar(#$05#$00#$00#$02#$00)), 5);
      if State <> myDone then
      begin
        WriteLn('parse failed at iteration ', I);
        Halt(1);
      end;
    end;
    T1 := NowNs;
  finally
    R.Free;
  end;

  UsPerRow := (T1 - T0) / (AIterations * ARowsPerSet) / 1000;
  WriteLn(Format('parse: %d columns, %d rows per result set   %8.3f us/row   %10.0f rows/s',
    [AColumns, ARowsPerSet, UsPerRow, 1e6 / UsPerRow]));
  WriteLn(Format('  a 1000-row result set costs %.1f ms of client CPU',
    [UsPerRow * 1000 / 1000]));
end;

{ ===== ARM 2: sequential throughput with the blocking client ===== }

procedure BenchSeq(const AHost: string; APort: Word; const AUser, APass: string;
  ASeconds: Integer);
var
  Cfg: TMyClientConfig;
  C: TMyClient;
  R: TMyResult;
  Err: string;
  T0, T1: Int64;
  Done: Integer;
begin
  Cfg := DefaultMyClientConfig;
  Cfg.Host := AHost;
  Cfg.Port := APort;
  Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := AUser;
  Cfg.Password := APass;
  C := TMyClient.Create(Cfg);
  try
    if not C.Open(Err) then
    begin
      WriteLn('open failed: ', Err);
      Halt(1);
    end;
    Done := 0;
    T0 := NowNs;
    repeat
      if not C.Query('SELECT 1 AS id', R, Err) then
      begin
        WriteLn('query failed: ', Err);
        Halt(1);
      end;
      Inc(Done);
      T1 := NowNs;
    until (T1 - T0) >= Int64(ASeconds) * 1000000000;
    WriteLn(Format('seq: 1 connection, blocking   %8.0f queries/s   (%d in %.2f s)',
      [Done / ((T1 - T0) / 1e9), Done, (T1 - T0) / 1e9]));
  finally
    C.Free;
  end;
end;


{ ===== ARM 3: N connections on ONE thread (the reactor claim) ===== }

type
  TMyPeer = record
    Fd: Integer;
    Proto: TMyConnProtocol;
    InFlight: Integer;
    Done: Integer;
    Failed: Boolean;
  end;
  TMyConnect = record
    C: TTcpConnect;
    Done: Boolean;
    Failed: Boolean;
  end;

var
  MyPeers: array of TMyPeer;
  MyConnects: array of TMyConnect;

function MySendAll(AFd: Integer; const AData: AnsiString): Boolean;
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

function MyFlushPeer(var AP: TMyPeer): Boolean;
var
  Out_: TSlice;
  S: AnsiString;
begin
  Result := True;
  Out_ := AP.Proto.TakeOutput;
  if Out_.Len = 0 then
    Exit;
  SetLength(S, Out_.Len);
  Move(Out_.P^, S[1], Out_.Len);
  Result := MySendAll(AP.Fd, S);
end;

function MyStepPeer(var AP: TMyPeer): Boolean;
var
  Buf: array[0..65535] of Byte;
  N: Integer;
begin
  Result := False;
  N := fpRecv(AP.Fd, @Buf[0], SizeOf(Buf), 0);
  if N <= 0 then
    Exit;
  AP.Proto.OnData(SliceOf(@Buf[0], PtrUInt(N)));
  if not MyFlushPeer(AP) then
    Exit;
  Result := True;
end;

procedure BenchFanout(const AHost: string; APort: Word; const AUser, APass: string;
  AConnections, ASeconds: Integer);
var
  I, Ready, Ev, PeerIdx, TotalDone, Failed: Integer;
  Addr: TResolvedAddr;
  RR: TResolveResult;
  R: TConnectResult;
  Mux: TIoMultiplexer;
  EvBuf: array[0..255] of TIoEvent;
  Deadline, Start, Elapsed: Int64;
  Cfg: TMyConnConfig;
  Seconds: Double;

  procedure CloseAll;
  var
    K: Integer;
  begin
    for K := 0 to High(MyPeers) do
      if MyPeers[K].Fd >= 0 then
      begin
        fpClose(MyPeers[K].Fd);
        MyPeers[K].Fd := -1;
      end;
  end;

begin
  RR := ResolveAddr(AnsiString(AHost), APort, Addr);
  if RR <> rrOk then
  begin
    WriteLn('cannot resolve ', AHost);
    Halt(1);
  end;

  SetLength(MyPeers, AConnections);
  SetLength(MyConnects, AConnections);
  for I := 0 to AConnections - 1 do
  begin
    MyPeers[I].Fd := -1;
    MyPeers[I].Proto := nil;
    MyPeers[I].InFlight := 0;
    MyPeers[I].Done := 0;
    MyPeers[I].Failed := False;
    MyConnects[I].C := TTcpConnect.Create;
    R := MyConnects[I].C.BeginConnect(Addr, 5000);
    MyConnects[I].Done := R <> ccInProgress;
    MyConnects[I].Failed := (R <> ccInProgress) and (R <> ccConnected);
  end;

  Mux := CreateMultiplexer;
  try
    Deadline := Int64(GetTickCount64) + 10000;
    Ready := 0;
    while (Ready < AConnections) and (Int64(GetTickCount64) < Deadline) do
    begin
      for I := 0 to AConnections - 1 do
        if (not MyConnects[I].Done) and (MyConnects[I].C.Socket >= 0) then
          Mux.Watch(MyConnects[I].C.Socket, [BW_IOWrite], PtrUInt(I + 1));
      Ev := Mux.Wait(@EvBuf[0], Length(EvBuf), 50);
      for I := 0 to Ev - 1 do
      begin
        PeerIdx := Integer(EvBuf[I].Tag) - 1;
        if (PeerIdx < 0) or (PeerIdx >= AConnections) then Continue;
        if MyConnects[PeerIdx].Done then Continue;
        R := MyConnects[PeerIdx].C.Advance;
        if R <> ccInProgress then
        begin
          MyConnects[PeerIdx].Done := True;
          MyConnects[PeerIdx].Failed := R <> ccConnected;
        end;
      end;
      Ready := 0;
      for I := 0 to AConnections - 1 do
        if MyConnects[I].Done and (not MyConnects[I].Failed) then
          Inc(Ready);
    end;
    if Ready < AConnections then
    begin
      WriteLn('only ', Ready, ' of ', AConnections, ' connected');
      CloseAll;
      Exit;
    end;

    { ---- the handshake: MySQL's server speaks first, so just watch ---- }
    for I := 0 to AConnections - 1 do
    begin
      MyPeers[I].Fd := MyConnects[I].C.TakeSocket;
      SetNonBlocking(MyPeers[I].Fd);
      Cfg.UseTls := False;
  Cfg.Host := '';
  Cfg.User := AUser;
      Cfg.Password := APass;
      Cfg.Database := '';
      Cfg.Slot := I + 1;
      Cfg.Wake := nil;
      MyPeers[I].Proto := TMyConnProtocol.Create(nil, I + 1, Cfg);
      Mux.Watch(MyPeers[I].Fd, [BW_IORead], PtrUInt(I + 1));
    end;

    Deadline := Int64(GetTickCount64) + 10000;
    Ready := 0;
    while (Ready < AConnections) and (Int64(GetTickCount64) < Deadline) do
    begin
      Ready := 0;
      for I := 0 to AConnections - 1 do
        if MyPeers[I].Proto.Conn.State = mcReady then
          Inc(Ready)
        else if MyPeers[I].Proto.Conn.State = mcFailed then
          WriteLn('handshake failed: ', MyPeers[I].Proto.Conn.ErrorText);
      if Ready >= AConnections then Break;
      Ev := Mux.Wait(@EvBuf[0], Length(EvBuf), 50);
      for I := 0 to Ev - 1 do
      begin
        PeerIdx := Integer(EvBuf[I].Tag) - 1;
        if (PeerIdx < 0) or (PeerIdx >= AConnections) then Continue;
        if not MyStepPeer(MyPeers[PeerIdx]) then
          MyPeers[PeerIdx].Failed := True;
      end;
    end;
    if Ready < AConnections then
    begin
      WriteLn('only ', Ready, ' of ', AConnections,
        ' authenticated (last: ', MyPeers[AConnections - 1].Proto.Conn.ErrorText, ')');
      CloseAll;
      Exit;
    end;

    { ---- the measurement: every peer fires, all in flight ---- }
    Deadline := Int64(GetTickCount64) + Int64(ASeconds) * 1000;
    Start := Int64(GetTickCount64);
    TotalDone := 0;
    while Int64(GetTickCount64) < Deadline do
    begin
      for I := 0 to AConnections - 1 do
      begin
        if MyPeers[I].Failed then Continue;
        if MyPeers[I].InFlight = 0 then
          if MyPeers[I].Proto.Submit('SELECT 1 AS id') > 0 then
          begin
            if not MyFlushPeer(MyPeers[I]) then
              MyPeers[I].Failed := True
            else
              Inc(MyPeers[I].InFlight);
          end;
      end;
      Ev := Mux.Wait(@EvBuf[0], Length(EvBuf), 20);
      for I := 0 to Ev - 1 do
      begin
        PeerIdx := Integer(EvBuf[I].Tag) - 1;
        if (PeerIdx < 0) or (PeerIdx >= AConnections) then Continue;
        if not MyStepPeer(MyPeers[PeerIdx]) then
          MyPeers[PeerIdx].Failed := True
        else if (MyPeers[PeerIdx].InFlight > 0) and
                (MyPeers[PeerIdx].Proto.Conn.State = mcReady) then
        begin
          Inc(MyPeers[PeerIdx].Done);
          Dec(MyPeers[PeerIdx].InFlight);
          Inc(TotalDone);
        end;
      end;
    end;

    Elapsed := Int64(GetTickCount64) - Start;
    Seconds := Elapsed / 1000;
    if Seconds <= 0 then Seconds := 1;
    Failed := 0;
    for I := 0 to AConnections - 1 do
      if MyPeers[I].Failed then Inc(Failed);
    WriteLn(Format('fanout: %3d connections on ONE thread   %8.0f queries/s  ' +
      '(%.2f s, %d failed)', [AConnections, TotalDone / Seconds, Seconds, Failed]));
  finally
    Mux.Free;
    CloseAll;
    for I := 0 to AConnections - 1 do
    begin
      MyPeers[I].Proto.Free;
      MyConnects[I].C.Free;
    end;
  end;
end;

var
  Mode: string;
begin
  Mode := ParamStr(1);
  if Mode = 'parse' then
    BenchParse(StrToIntDef(ParamStr(2), 16), StrToIntDef(ParamStr(3), 100),
      StrToIntDef(ParamStr(4), 200))
  else if Mode = 'seq' then
    BenchSeq(ParamStr(2), Word(StrToIntDef(ParamStr(3), 3306)),
      ParamStr(4), ParamStr(5), StrToIntDef(ParamStr(6), 2))
  else if Mode = 'fanout' then
    BenchFanout(ParamStr(2), Word(StrToIntDef(ParamStr(3), 3306)),
      ParamStr(4), ParamStr(5), StrToIntDef(ParamStr(6), 8),
      StrToIntDef(ParamStr(7), 2))
  else
  begin
    WriteLn('usage: my_bench parse <columns> <rows-per-set> <iterations>');
    WriteLn('       my_bench seq <host> <port> <user> <password> <seconds>');
    WriteLn('       my_bench fanout <host> <port> <user> <password> <connections> <seconds>');
    Halt(2);
  end;
end.
