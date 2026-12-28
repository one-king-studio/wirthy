unit Wirthy.Contract.Frame;
{ THE DATAFRAME BRIDGE - a contract turned into what a TDataFrame already takes.

  SPEC decision 2: the frame NEVER KNOWS ABOUT CONTRACTS. src/support is index 1
  and cannot use src/validation (index 11), so a TDataFrame column does not hold
  a contract. This unit is the mapping in the OTHER direction: a frame contract
  (validation's own type) answers a TColumnKind for storage and a TRowPredicate
  for a gate - both of which the frame already consumes, with no change to it.

  It is a SEPARATE UNIT because src/validation/Wirthy.Contract.pas passed the
  split threshold of SPEC decision 12 — the core contract algebra and this
  bridge are two concerns.

  A column may carry a contract as METADATA and nothing is checked until asked
  (decision 11): an explicit CheckRow, an insert, or an extract. Never a Cell
  or Sum read. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Serializable, Wirthy.DataFrame, Wirthy.Contract;

type
  { One column of a frame contract: a name and the contract for its value. }
  TFrameColumn = record
    Name: string;
    Contract: TContract;
  end;

  { A FRAME CONTRACT: the shape of a result set - one contract per named
    column. Validation's own type, never a field of a TDataFrame.

    IT CARRIES THE REGISTRY the contracts were built in: a compiled Pattern
    lives in that registry's own list (docs/features/Validation/ decision 14
    note), so a check must run on the SAME registry - a fresh one would index a
    Pattern into an empty array. }
  TFrameContract = record
    Registry: TContractRegistry;
    Columns: array of TFrameColumn;
  end;

  { The report of a gate: called once per failing column, with the error. }
  TRowContractReport = procedure(const AError: TContractError) of object;

  { THE GATE: a frame contract turned into the frame's own TRowPredicate.

    The frame's predicate is a METHOD POINTER (`of object`), so it needs an
    object to point at — the gate is that object. Create it, hand `Match` to
    TDataFrame.Filter, free it after:

      Gate := TFrameGate.Create(FC, nil);
      try
        F.Filter(Gate.Match);
      finally
        Gate.Free;
      end;

    (The SPEC's bare `RowPredicateFor` had no owner for that object; the gate
    type is the answer — recorded in the SPEC.) }
  TFrameGate = class
  private
    FFrame: TFrameContract;
    FReport: TRowContractReport;
  public
    constructor Create(const AFrame: TFrameContract; const AReport: TRowContractReport);
    { True when EVERY column's contract holds for this row. A failure is
      reported through AReport (when one was given) and the row is dropped. }
    function Match(const ARow: TRowView): Boolean;
  end;

{ The storage label a frame column would have: a contract maps to a
  TColumnKind, and an unsupported contract to ckAny. }
function ColumnKindOf(const AC: TContract): TColumnKind;

{ The contract for a frame contract's named column, or ctNever when absent. }
function FrameColumnContract(const AFrame: TFrameContract;
  const AName: string): TContract;

{ Check ONE ROW (a vkMap) against a frame contract: the shape of a result set -
  an insert (before rows are built) or an extract (after a value is read out). }
function CheckRow(const AFrame: TFrameContract; const ARow: TSerializable;
  const ALimits: TContractLimits; out AErrors: TContractErrors): Boolean;

{ Build a frame contract from parallel arrays: the column names and the
  contracts. This is what a producer (a query's column list) fills in. AReg is
  the registry the contracts were built in - a check runs on it. }
function FrameContractOf(AReg: TContractRegistry; const ANames: array of string;
  const AContracts: array of TContract): TFrameContract;

implementation

uses
  Wirthy.Arena;

function ColumnKindOf(const AC: TContract): TColumnKind;
var
  C: TContract;
begin
  Result := ckAny;
  C := AC;
  { a refinement keeps the kind of its operand: walk down to the base }
  while (C.Kind in [ctMin, ctMax, ctMinLength, ctMaxLength, ctPattern,
                    ctOptional, ctNullable, ctDefault]) and
        (C.Node <> nil) and (C.Node^.Count >= 1) do
    C := C.Node^.Kids[0];   { the operand is the FIRST child }
  case C.Kind of
    ctInt64: Result := ckInt64;
    ctDouble: Result := ckDouble;
    ctText, ctBytes: Result := ckText;
    ctBool: Result := ckBool;
  else
    Result := ckAny;
  end;
end;

function FrameColumnContract(const AFrame: TFrameContract;
  const AName: string): TContract;
var
  I: Integer;
begin
  for I := 0 to High(AFrame.Columns) do
    if AFrame.Columns[I].Name = AName then
      Exit(AFrame.Columns[I].Contract);
  Result.Kind := ctNever;
  Result.Node := nil;
end;

function FrameContractOf(AReg: TContractRegistry; const ANames: array of string;
  const AContracts: array of TContract): TFrameContract;
var
  I: Integer;
begin
  Result.Registry := AReg;
  Result.Columns := nil;
  if Length(ANames) <> Length(AContracts) then
    raise EContract.CreateFmt(
      'FrameContractOf: %d names and %d contracts', [Length(ANames), Length(AContracts)]);
  SetLength(Result.Columns, Length(ANames));
  for I := 0 to High(ANames) do
  begin
    Result.Columns[I].Name := ANames[I];
    Result.Columns[I].Contract := AContracts[I];
  end;
end;

constructor TFrameGate.Create(const AFrame: TFrameContract;
  const AReport: TRowContractReport);
begin
  inherited Create;
  FFrame := AFrame;
  FReport := AReport;
end;

function TFrameGate.Match(const ARow: TRowView): Boolean;
var
  I: Integer;
  V: TSerializable;
  Errors: TContractErrors;
  Lim: TContractLimits;
  OK: Boolean;
  J: Integer;
begin
  { A PREDICATE IS NOT A CONTRACT: the gate needs a registry to run the check.
    Each column is checked against its contract with a fresh registry-free path
    — the contract's own Check lives on the registry that built it, so this uses
    a registry the caller's contract came from... which a TRowView cannot name.
    So the gate checks each column against its contract through a local registry
    created per call and discarded. }
  Result := True;
  Lim := DefaultContractLimits;
  { the SAME registry the contracts were built in: a compiled Pattern lives
    there }
  for I := 0 to High(FFrame.Columns) do
  begin
    V := ARow.Value(FFrame.Columns[I].Name);
    OK := FFrame.Registry.Check(FFrame.Columns[I].Contract, V, Lim, Errors);
    if not OK then
    begin
      Result := False;
      if Assigned(FReport) then
        for J := 0 to High(Errors) do
          FReport(Errors[J]);
    end;
  end;
end;

function CheckRow(const AFrame: TFrameContract; const ARow: TSerializable;
  const ALimits: TContractLimits; out AErrors: TContractErrors): Boolean;
var
  I, J, N: Integer;
  Reg: TContractRegistry;
  Errors: TContractErrors;
  St: PSerializableChunk;
  Idx: Integer;
  Key, Val: TSerializable;
  Got: TSerializable;
  Found: Boolean;
begin
  Result := True;
  AErrors := nil;
  if ARow.Kind <> vkMap then
  begin
    SetLength(AErrors, 1);
    AErrors[0].Path := nil;
    AErrors[0].Contract := '';
    AErrors[0].Rule := 'record';
    AErrors[0].Detail := 'a frame row must be a vkMap, got ' + ValueKindName(ARow.Kind);
    Exit(False);
  end;
  Reg := AFrame.Registry;
  begin
    for I := 0 to High(AFrame.Columns) do
    begin
      { find the column in the row by name }
      Got := ValueNull;
      Found := False;
      St := nil; Idx := 0;
      while ValueNext(ARow, St, Idx, Key) do
      begin
        if not ValueNext(ARow, St, Idx, Val) then
          Break;
        if ValueIsStringKind(Key.Kind) and
           (Key.DataLen = PtrUInt(Length(AFrame.Columns[I].Name))) and
           ((Key.DataLen = 0) or
            (CompareByte(Key.Data^, PAnsiChar(AFrame.Columns[I].Name)^, Key.DataLen) = 0)) then
        begin
          Got := Val;
          Found := True;
          Break;
        end;
      end;

      if not Found then
      begin
        { a column the row omits: report it as a failure (like a required field) }
        N := Length(AErrors);
        SetLength(AErrors, N + 1);
        SetLength(AErrors[N].Path, 1);
        AErrors[N].Path[0] := AFrame.Columns[I].Name;
        AErrors[N].Contract := '';
        AErrors[N].Rule := 'record';
        AErrors[N].Detail := 'required column "' + AFrame.Columns[I].Name + '" is absent';
        Result := False;
        Continue;
      end;

      Errors := nil;
      if not Reg.Check(AFrame.Columns[I].Contract, Got, ALimits, Errors) then
      begin
        Result := False;
        for J := 0 to High(Errors) do
        begin
          { prefix the column's name on the path }
          SetLength(Errors[J].Path, Length(Errors[J].Path) + 1);
          if Length(Errors[J].Path) > 1 then
            Move(Errors[J].Path[0], Errors[J].Path[1],
              (Length(Errors[J].Path) - 1) * SizeOf(string));
          Errors[J].Path[0] := AFrame.Columns[I].Name;
          N := Length(AErrors);
          SetLength(AErrors, N + 1);
          AErrors[N] := Errors[J];
        end;
      end;
    end;
  end;
end;

end.
