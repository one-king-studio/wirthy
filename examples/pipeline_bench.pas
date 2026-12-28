program pipeline_bench;
{$mode delphi}{$H+}
{ THE PIPELINE END TO END, on rows that came from a database:
  query -> contract gate IN -> transform -> contract gate OUT -> JSON.

  THE QUESTION. contract_bench and dataframe_bench price the pieces alone. This
  prices them TOGETHER on real rows: validate every row against a contract, run
  the frame's in-place transform, validate the TRANSFORMED rows against a second
  contract, encode the result.

  THE ROWS, from a real Postgres (generate_series): (id int8, name text,
  amount float8, active bool). Rows is the shape a reporting query returns.

  THE STAGES, ns per row, best of REPS:

    FETCH      the query itself (cold - one pass, reported for context)
    GATE-IN    CheckRow each row's vkMap against TFrameContract (the input shape)
    TRANSFORM  Filter(id even) + Derive(label) in place, on a clone
    GATE-OUT   CheckRow the TRANSFORMED rows against a second contract
    JSON       ToSerializable + JsonEncode of the whole frame
    TOTAL      GATE-IN + TRANSFORM + GATE-OUT + JSON

  USAGE: pipeline_bench <host> <port> <user> <password> <database> [rows] [reps] }

uses
  {$ifdef unix}cthreads, cwstring,{$endif}
  SysUtils, ctypes, Wirthy.Arena, Wirthy.Serializable, Wirthy.Json, Wirthy.DataFrame,
  Wirthy.Contract, Wirthy.Contract.Frame, Wirthy.DbClient;

type
  TTimeSpec = record
    tv_sec: Int64;
    tv_nsec: Int64;
  end;
  PTimeSpec = ^TTimeSpec;
  TClockId = cint;

const
  CLOCK_MONOTONIC = 1;
  DefaultRows = 50000;
  DefaultReps = 5;

function clock_gettime(clk_id: TClockId; tp: PTimeSpec): cint; cdecl;
  external 'c' name 'clock_gettime';

function NowNs: Int64;
var
  Ts: TTimeSpec;
begin
  if clock_gettime(CLOCK_MONOTONIC, @Ts) <> 0 then
    Exit(Int64(GetTickCount64) * 1000000);
  Result := Ts.tv_sec * 1000000000 + Ts.tv_nsec;
end;

type
  { The transform's predicate: keep the rows whose id is even. }
  TIsEven = class
  public
    function Keep(const ARow: TRowView): Boolean;
  end;

  { The transform's derived column: label = name || '!' - the text is held in
    a field and returned as a VIEW, which Derive copies into the frame's arena
    in the same call. }
  TLabelFn = class
  public
    Buf: AnsiString;
    Arena: TArena;
    function LabelOf(const ARow: TRowView): TSerializable;
  end;

function TIsEven.Keep(const ARow: TRowView): Boolean;
begin
  Result := (ARow.Value('id').Int64Val mod 2) = 0;
end;

function TLabelFn.LabelOf(const ARow: TRowView): TSerializable;
var
  V: TSerializable;
  S: AnsiString;
begin
  V := ARow.Value('name');
  SetLength(S, V.DataLen + 1);
  if V.DataLen > 0 then
    Move(V.Data^, S[1], V.DataLen);
  S[Length(S)] := '!';
  Buf := S;
  Result := ValueString(@Arena, string(Buf));
end;

{ One row of a frame as a vkMap - the shape the gate takes. }
function RowMap(F: TDataFrame; AIndex: Integer; AArena: PArena): TSerializable;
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

procedure Bench(const AHost: string; APort: Word; const AUser, APass, ADb: string;
  ARows, AReps: Integer);
var
  Cfg: TDbClientConfig;
  C: TDbClient;
  Err: string;
  R: TDbResult;
  F, Work: TDataFrame;
  A, Scratch: TArena;
  Reg: TContractRegistry;
  Lim: TContractLimits;
  FIn, FOut: TFrameContract;
  I, K, Cnt: Integer;
  T0, T1: Int64;
  BestIn, BestTr, BestOut, BestJ: Double;
  Row, Doc: TSerializable;
  ErrL: TContractErrors;
  EV: TIsEven;
  LF: TLabelFn;
  JE: TJsonError;
  OutBuf: array of Byte;
  N: PtrUInt;
  Sql: string;
  RowsFetched: Integer;

  function PerRow(ANs: Int64): Double;
  begin
    Result := ANs / RowsFetched;
  end;

  procedure KeepBest(var ABest: Double; ANs: Int64);
  begin
    if (ABest = 0) or (PerRow(ANs) < ABest) then
      ABest := PerRow(ANs);
  end;

begin
  Cfg.Host := AHost;
  Cfg.Port := APort;
  Cfg.User := AUser;
  Cfg.Password := APass;
  Cfg.Database := ADb;
  Cfg.ConnectTimeoutMs := 5000;
  Cfg.QueryTimeoutMs := 120000;
  Cfg.UseTls := False;

  C := TDbClient.Create(Cfg);
  try
    Err := '';
    if not C.Open(Err) then
    begin
      WriteLn('cannot connect: ', Err);
      Halt(1);
    end;

    Sql := 'SELECT g AS id, ''n'' || g::text AS name, ' +
           '(g % 1000)::float8 AS amount, (g % 2) = 0 AS active ' +
           'FROM generate_series(1, ' + IntToStr(ARows) + ') g';

    T0 := NowNs;
    if not C.Query(Sql, [], R, Err) then
    begin
      WriteLn('query failed: ', Err);
      Halt(1);
    end;
    T1 := NowNs;
    F := R.Rows;
    RowsFetched := F.RowCount;
    if RowsFetched < 1 then
    begin
      WriteLn('the query returned no rows');
      Halt(1);
    end;
    WriteLn(Format('FETCH      %10.0f ns/row   %d rows',
      [((T1 - T0) / RowsFetched), RowsFetched]));

    A.Init(1 shl 22, True);
    Scratch.Init(1 shl 16, True);   { GROWABLE: LabelOf writes per row }
    Reg := TContractRegistry.Create;
    Lim := DefaultContractLimits;
    try
      FIn := FrameContractOf(Reg, ['id', 'name', 'amount', 'active'],
        [Reg.Int64, Reg.Text, Reg.Double, Reg.Bool]);
      FOut := FrameContractOf(Reg, ['id', 'name', 'amount', 'active', 'label'],
        [Reg.Int64, Reg.Text, Reg.Double, Reg.Bool, Reg.Text]);

      EV := TIsEven.Create;
      LF := TLabelFn.Create;
      LF.Arena := Scratch;
      try
        { ---- GATE-IN: every row as a vkMap against the input contract ---- }
        BestIn := 0;
        for K := 1 to AReps do
        begin
          T0 := NowNs;
          Cnt := 0;
          for I := 0 to F.RowCount - 1 do
          begin
            Row := RowMap(F, I, @A);
            if CheckRow(FIn, Row, Lim, ErrL) then
              Inc(Cnt);
          end;
          T1 := NowNs;
          KeepBest(BestIn, T1 - T0);
        end;
        if Cnt <> F.RowCount then
          WriteLn('  WARNING: only ', Cnt, ' of ', F.RowCount, ' input rows conform');

        { ---- TRANSFORM: Filter + Derive, in place. The clone is outside the
          timed region, so this is the transform alone. ---- }
        BestTr := 0;
        Work := nil;
        for K := 1 to AReps do
        begin
          Work.Free;
          Work := F.Clone;
          T0 := NowNs;
          Work.Filter(EV.Keep).Derive('label', LF.LabelOf, ckText);
          T1 := NowNs;
          KeepBest(BestTr, T1 - T0);
        end;

        { ---- GATE-OUT: the TRANSFORMED rows against the output contract ---- }
        BestOut := 0;
        for K := 1 to AReps do
        begin
          T0 := NowNs;
          Cnt := 0;
          for I := 0 to Work.RowCount - 1 do
          begin
            Row := RowMap(Work, I, @A);
            if CheckRow(FOut, Row, Lim, ErrL) then
              Inc(Cnt);
          end;
          T1 := NowNs;
          KeepBest(BestOut, T1 - T0);
        end;
        if Cnt <> Work.RowCount then
          WriteLn('  WARNING: only ', Cnt, ' of ', Work.RowCount, ' output rows conform');

        { ---- JSON: ToSerializable + JsonEncode of the whole transformed frame ---- }
        SetLength(OutBuf, 1 shl 24);
        BestJ := 0;
        N := 0;
        for K := 1 to AReps do
        begin
          T0 := NowNs;
          Doc := Work.ToSerializable(@A);
          if not JsonEncode(TJsonValue(Doc), @OutBuf[0], Length(OutBuf), N, JE) then
            N := 0;
          T1 := NowNs;
          KeepBest(BestJ, T1 - T0);
        end;

        WriteLn(Format('GATE-IN    %10.1f ns/row   (%d rows)', [BestIn, F.RowCount]));
        WriteLn(Format('TRANSFORM  %10.1f ns/row   (%d rows left)', [BestTr, Work.RowCount]));
        WriteLn(Format('GATE-OUT   %10.1f ns/row', [BestOut]));
        WriteLn(Format('JSON       %10.1f ns/row   (%d bytes out)', [BestJ, N]));
        WriteLn;
        WriteLn(Format('TOTAL      %10.1f ns/row   (the 4 in-process stages)',
          [BestIn + BestTr + BestOut + BestJ]));
      finally
        EV.Free;
        LF.Free;
        Work.Free;
      end;
    finally
      Reg.Free;
      Scratch.Done;
      A.Done;
    end;
  finally
    C.Free;
  end;
end;

var
  Host, User, Pass, Db: string;
  Port: Word;
  Rows, Reps: Integer;
begin
  if ParamCount < 5 then
  begin
    WriteLn('usage: pipeline_bench <host> <port> <user> <password> <database> [rows] [reps]');
    Halt(2);
  end;
  Host := ParamStr(1);
  Port := StrToIntDef(ParamStr(2), 5432);
  User := ParamStr(3);
  Pass := ParamStr(4);
  Db := ParamStr(5);
  Rows := StrToIntDef(ParamStr(6), DefaultRows);
  Reps := StrToIntDef(ParamStr(7), DefaultReps);
  if Rows < 1 then Rows := 1;
  if Reps < 1 then Reps := 1;

  WriteLn('pipeline_bench  rows=', Rows, '  reps=', Reps);
  Bench(Host, Port, User, Pass, Db, Rows, Reps);
end.
