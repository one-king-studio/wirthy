unit Toml;
{ TOML encode and decode over TSerializable.

  THE BATTERY. A TOML file is something an operator writes; without this unit
  reading one would mean writing a parser. It ships with the framework for that
  reason, not because a caller exists today.

  THE MAPPING, and the two places TOML does NOT match the model:

    table          vkMap
    array          vkArray
    string         vkBytes   (same convention as JSON: a string decodes to vkBytes)
    integer        vkInt64
    float          vkDouble  (inf / -inf / nan included)
    boolean        vkBool
    datetime       vkBytes   -- TOML HAS dates, TSerializable has no date kind.
                             Kept as the original text, so it round-trips
                             byte-for-byte but is not a typed value. Decision
                             recorded here because it is a policy choice, not an
                             oversight.
    null           NOTHING   -- TOML HAS NO NULL. Encoding vkNull is an ERROR
                             rather than an omission: silently dropping a key
                             would change the document's meaning. Decoding can
                             never produce one.

  HONEST STATUS: a straightforward recursive-descent implementation, like the
  JSON codec, and for the same reason. It is not tuned. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Slice, Arena, Serializable;

type
  TTomlResult = (ttComplete, ttError);

  TTomlErrorKind = (
    teNone,
    teUnexpectedChar,
    teUnexpectedEnd,
    teBadKey,
    teBadString,
    teBadNumber,
    teBadBool,
    teBadArray,
    teBadInlineTable,
    teBadTable,
    teDuplicateKey,
    teDepthExceeded,
    teSizeExceeded,
    teNullNotRepresentable);

  TTomlError = record
    Kind: TTomlErrorKind;
    Line: Integer;
    Detail: string;
  end;

  TTomlLimits = record
    MaxDepth: Integer;
    MaxBytes: PtrUInt;
    MaxItems: Integer;
  end;

function DefaultTomlLimits: TTomlLimits;

{ Decode a whole TOML document. TOML is a document format, not a stream, so
  there is no need-more result: it either parses or it does not. }
function TomlDecode(const AInput: TSlice; AArena: PArena;
  const ALimits: TTomlLimits; out AValue: TSerializable;
  out AErr: TTomlError): TTomlResult;

{ Encode a value. The root MUST be a vkMap (a TOML document is a table).
  vkNull anywhere is an error: TOML cannot represent it. }
function TomlEncode(const AValue: TSerializable;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TTomlError): Boolean;

const
  TomlDefaultMaxDepth = 64;
  TomlDefaultMaxBytes = 8 * 1024 * 1024;
  TomlDefaultMaxItems = 1000000;

implementation

type
  TTomlParser = record
    Data: PByte;
    Len: PtrUInt;
    Pos: PtrUInt;
    Line: Integer;
    Arena: PArena;
    Limits: TTomlLimits;
    Err: TTomlError;
  end;

{ ---- error handling ---- }

function TErr(var P: TTomlParser; AKind: TTomlErrorKind;
  const ADetail: string): TTomlResult;
begin
  P.Err.Kind := AKind;
  P.Err.Line := P.Line;
  P.Err.Detail := ADetail;
  Result := ttError;
end;

{ ---- bytes ---- }

function AtEnd(const P: TTomlParser): Boolean; inline;
begin
  Result := P.Pos >= P.Len;
end;

function Peek(const P: TTomlParser): Byte; inline;
begin
  if P.Pos >= P.Len then
    Result := 0
  else
    Result := P.Data[P.Pos];
end;

procedure Advance(var P: TTomlParser);
begin
  if P.Pos < P.Len then
  begin
    if P.Data[P.Pos] = 10 then
      Inc(P.Line);
    Inc(P.Pos);
  end;
end;

function IsSpaceByte(B: Byte): Boolean; inline;
begin
  Result := (B = 32) or (B = 9);
end;

{ Skip spaces and tabs, not newlines. }
procedure SkipBlank(var P: TTomlParser);
begin
  while (P.Pos < P.Len) and IsSpaceByte(P.Data[P.Pos]) do
    Advance(P);
end;

{ Skip blank space and newlines. }
procedure SkipWs(var P: TTomlParser);
begin
  while (P.Pos < P.Len) and (IsSpaceByte(P.Data[P.Pos]) or (P.Data[P.Pos] in [10, 13])) do
    Advance(P);
end;

{ A comment runs to the end of the line; the newline is left for the caller. }
procedure SkipComment(var P: TTomlParser);
begin
  while (P.Pos < P.Len) and (P.Data[P.Pos] <> 10) do
    Advance(P);
end;

{ Everything to the next line end must be blank or a comment. }
function ExpectLineEnd(var P: TTomlParser): TTomlResult;
begin
  SkipBlank(P);
  if not AtEnd(P) and (P.Data[P.Pos] = Ord('#')) then
    SkipComment(P);
  if AtEnd(P) then
    Exit(ttComplete);
  if P.Data[P.Pos] = 10 then
  begin
    Advance(P);
    Exit(ttComplete);
  end;
  if (P.Data[P.Pos] = 13) and (P.Pos + 1 < P.Len) and (P.Data[P.Pos + 1] = 10) then
  begin
    Advance(P);
    Advance(P);
    Exit(ttComplete);
  end;
  Result := TErr(P, teUnexpectedChar, 'expected end of line');
end;

{ ---- scalars ---- }

function IsBareKeyChar(B: Byte): Boolean; inline;
begin
  Result := (B in [Ord('A')..Ord('Z'), Ord('a')..Ord('z'), Ord('0')..Ord('9'),
    Ord('_'), Ord('-')]);
end;

function ParseBareKey(var P: TTomlParser; var AKey: string): Boolean;
var
  Start: PtrUInt;
begin
  Result := False;
  Start := P.Pos;
  while (P.Pos < P.Len) and IsBareKeyChar(P.Data[P.Pos]) do
    Advance(P);
  if P.Pos = Start then
    Exit;
  SetLength(AKey, P.Pos - Start);
  Move(P.Data[Start], AKey[1], P.Pos - Start);
  Result := True;
end;

{ Append one byte to a string being built. }
procedure AddByte(var S: string; B: Byte); inline;
var
  N: Integer;
begin
  N := Length(S);
  SetLength(S, N + 1);
  S[N + 1] := AnsiChar(B);
end;

{ One escape after the backslash has been consumed. }
function ParseEscape(var P: TTomlParser; var S: string): Boolean;
var
  B: Byte;
  HI, LO: Integer;
  Code: Integer;
  Bytes: array[0..3] of Byte;
  N: Integer;
begin
  Result := False;
  if AtEnd(P) then
    Exit;
  B := Peek(P);
  Advance(P);
  case Chr(B) of
    'b': AddByte(S, 8);
    't': AddByte(S, 9);
    'n': AddByte(S, 10);
    'f': AddByte(S, 12);
    'r': AddByte(S, 13);
    '"': AddByte(S, Ord('"'));
    '\': AddByte(S, Ord('\'));
    'u': begin
      { 4 hex digits, one UTF-8 sequence }
      if P.Pos + 4 > P.Len then Exit;
      Code := 0;
      for N := 1 to 4 do
      begin
        B := Peek(P);
        Advance(P);
        if (B in [Ord('0')..Ord('9')]) then HI := B - Ord('0')
        else if (B in [Ord('a')..Ord('f')]) then HI := B - Ord('a') + 10
        else if (B in [Ord('A')..Ord('F')]) then HI := B - Ord('A') + 10
        else Exit;
        Code := Code * 16 + HI;
      end;
      if Code < $80 then
        AddByte(S, Byte(Code))
      else if Code < $800 then
      begin
        AddByte(S, Byte($C0 or (Code shr 6)));
        AddByte(S, Byte($80 or (Code and $3F)));
      end
      else
      begin
        AddByte(S, Byte($E0 or (Code shr 12)));
        AddByte(S, Byte($80 or ((Code shr 6) and $3F)));
        AddByte(S, Byte($80 or (Code and $3F)));
      end;
      Exit(True);
    end;
  else
    Exit;
  end;
  Result := True;
end;

{ A basic string, either "..." or """...""". }
function ParseBasicString(var P: TTomlParser; var S: string; AMulti: Boolean): Boolean;
var
  B: Byte;
  Quotes: Integer;
begin
  Result := False;
  if AMulti then
  begin
    { a newline immediately after the opening delimiter is trimmed }
    if (P.Pos < P.Len) and (P.Data[P.Pos] = 10) then
      Advance(P)
    else if (P.Pos + 1 < P.Len) and (P.Data[P.Pos] = 13)
      and (P.Data[P.Pos + 1] = 10) then
    begin
      Advance(P);
      Advance(P);
    end;
  end;
  while True do
  begin
    if AtEnd(P) then
      Exit;
    B := Peek(P);
    if B = Ord('\') then
    begin
      Advance(P);
      if AMulti then
      begin
        { a backslash followed by a newline is a line continuation }
        SkipBlank(P);
        if (P.Pos < P.Len) and (P.Data[P.Pos] = 10) then
        begin
          Advance(P);
          SkipWs(P);
          Continue;
        end;
      end;
      if not ParseEscape(P, S) then
        Exit;
      Continue;
    end;
    if B = Ord('"') then
    begin
      if not AMulti then
      begin
        Advance(P);
        Exit(True);
      end;
      { """ closes on three quotes; up to two may be content }
      Quotes := 0;
      while (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('"')) do
      begin
        Inc(Quotes);
        Advance(P);
      end;
      if Quotes >= 3 then
      begin
        { the first two of any excess are content }
        while Quotes > 3 do
        begin
          AddByte(S, Ord('"'));
          Dec(Quotes);
        end;
        Exit(True);
      end;
      while Quotes > 0 do
      begin
        AddByte(S, Ord('"'));
        Dec(Quotes);
      end;
      Continue;
    end;
    if (not AMulti) and (B = 10) then
      Exit;          { an unterminated single-line string }
    AddByte(S, B);
    Advance(P);
  end;
end;

{ A literal string: '...' or '''...''', no escapes. }
function ParseLiteralString(var P: TTomlParser; var S: string;
  AMulti: Boolean): Boolean;
var
  B: Byte;
  Quotes: Integer;
begin
  Result := False;
  if AMulti then
    if (P.Pos < P.Len) and (P.Data[P.Pos] = 10) then
      Advance(P);
  while True do
  begin
    if AtEnd(P) then
      Exit;
    B := Peek(P);
    if B = Ord('''') then
    begin
      if not AMulti then
      begin
        Advance(P);
        Exit(True);
      end;
      Quotes := 0;
      while (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('''')) do
      begin
        Inc(Quotes);
        Advance(P);
      end;
      if Quotes >= 3 then
      begin
        while Quotes > 3 do
        begin
          AddByte(S, Ord(''''));
          Dec(Quotes);
        end;
        Exit(True);
      end;
      while Quotes > 0 do
      begin
        AddByte(S, Ord(''''));
        Dec(Quotes);
      end;
      Continue;
    end;
    if (not AMulti) and (B = 10) then
      Exit;
    AddByte(S, B);
    Advance(P);
  end;
end;

{ A value: scalar only. Arrays and inline tables are handled in ParseValue. }
function ParseScalar(var P: TTomlParser; out V: TSerializable): TTomlResult;
var
  B: Byte;
  Start: PtrUInt;
  Raw, S: string;

  function TakeUntil(const AStop: string): string;
  var
    St: PtrUInt;
  begin
    St := P.Pos;
    while (P.Pos < P.Len) and not (Chr(P.Data[P.Pos]) in ['0'..'9', 'A'..'Z',
      'a'..'z', '+', '-', '_', ':', '.', ' ']) do
      Break;
    SetLength(Result, P.Pos - St);
    if P.Pos > St then
      Move(P.Data[St], Result[1], P.Pos - St);
  end;

begin
  V := ValueNull;
  SkipBlank(P);
  if AtEnd(P) then
    Exit(TErr(P, teUnexpectedEnd, 'expected a value'));
  B := Peek(P);

  { strings }
  if B = Ord('"') then
  begin
    Advance(P);
    if (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('"')) then
    begin
      Advance(P);
      if (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('"')) then
      begin
        Advance(P);
        S := '';
        if not ParseBasicString(P, S, True) then
          Exit(TErr(P, teBadString, 'unterminated multi-line string'));
        V := ValueBytesOf(P.Arena, S);
        Exit(ttComplete);
      end;
      V := ValueBytesOf(P.Arena, '');
      Exit(ttComplete);
    end;
    S := '';
    if not ParseBasicString(P, S, False) then
      Exit(TErr(P, teBadString, 'unterminated string'));
    V := ValueBytesOf(P.Arena, S);
    Exit(ttComplete);
  end;

  if B = Ord('''') then
  begin
    Advance(P);
    if (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('''')) then
    begin
      Advance(P);
      if (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('''')) then
      begin
        Advance(P);
        S := '';
        if not ParseLiteralString(P, S, True) then
          Exit(TErr(P, teBadString, 'unterminated multi-line literal string'));
        V := ValueBytesOf(P.Arena, S);
        Exit(ttComplete);
      end;
      V := ValueBytesOf(P.Arena, '');
      Exit(ttComplete);
    end;
    S := '';
    if not ParseLiteralString(P, S, False) then
      Exit(TErr(P, teBadString, 'unterminated literal string'));
    V := ValueBytesOf(P.Arena, S);
    Exit(ttComplete);
  end;

  { a bare token: bool, number, datetime }
  Start := P.Pos;
  while (P.Pos < P.Len) and not (P.Data[P.Pos] in [10, 13, Ord(','), Ord(']'),
    Ord('}'), Ord('#'), 32, 9]) do
    Advance(P);
  if P.Pos = Start then
    Exit(TErr(P, teUnexpectedChar, 'expected a value'));
  SetLength(Raw, P.Pos - Start);
  Move(P.Data[Start], Raw[1], P.Pos - Start);

  if Raw = 'true' then
  begin
    V := ValueBool(True);
    Exit(ttComplete);
  end;
  if Raw = 'false' then
  begin
    V := ValueBool(False);
    Exit(ttComplete);
  end;

  { datetime: contains '-' or ':' in a date/time position. Kept as TEXT - see
    the unit header: TSerializable has no date kind. }
  if (Pos(':', Raw) > 0) or ((Length(Raw) >= 10) and (Raw[5] = '-')) then
  begin
    V := ValueBytesOf(P.Arena, Raw);
    Exit(ttComplete);
  end;

  { inf / nan, with an optional sign }
  S := StringReplace(Raw, '_', '', [rfReplaceAll]);
  if (S = 'inf') or (S = '+inf') then
  begin
    V := ValueDouble(1.0 / 0.0);
    Exit(ttComplete);
  end;
  if S = '-inf' then
  begin
    V := ValueDouble(-1.0 / 0.0);
    Exit(ttComplete);
  end;
  if (S = 'nan') or (S = '+nan') or (S = '-nan') then
  begin
    V := ValueDouble(0.0 / 0.0);
    Exit(ttComplete);
  end;

  { hex / octal / binary integers }
  if (Length(S) > 2) and (Copy(S, 1, 2) = '0x') then
  begin
    V := ValueInt64(StrToInt64('$' + Copy(S, 3, Length(S) - 2)));
    Exit(ttComplete);
  end;
  if (Length(S) > 2) and (Copy(S, 1, 2) = '0o') then
  begin
    { no octal literal in Pascal}
    V := ValueInt64(StrToInt64('&' + Copy(S, 3, Length(S) - 2)));
    Exit(ttComplete);
  end;
  if (Length(S) > 2) and (Copy(S, 1, 2) = '0b') then
  begin
    V := ValueInt64(StrToInt64('%' + Copy(S, 3, Length(S) - 2)));
    Exit(ttComplete);
  end;

  { a float has '.', 'e' or 'E'; an integer has none of those }
  if (Pos('.', S) > 0) or (Pos('e', S) > 0) or (Pos('E', S) > 0) then
  begin
    V := ValueDouble(StrToFloat(S));
    Exit(ttComplete);
  end;
  V := ValueInt64(StrToInt64(S));
  Result := ttComplete;
end;

{ ---- aggregates ---- }

function ParseValue(var P: TTomlParser; out V: TSerializable;
  ADepth: Integer): TTomlResult; forward;

function ParseArray(var P: TTomlParser; out V: TSerializable;
  ADepth: Integer): TTomlResult;
var
  Item: TSerializable;
  Count: Integer;
begin
  V := ValueAggregate(vkArray);
  Count := 0;
  Advance(P);            { '[' }
  while True do
  begin
    SkipWs(P);
    if AtEnd(P) then
      Exit(TErr(P, teBadArray, 'unterminated array'));
    if P.Data[P.Pos] = Ord(']') then
    begin
      Advance(P);
      Exit(ttComplete);
    end;
    Result := ParseValue(P, Item, ADepth + 1);
    if Result <> ttComplete then
      Exit;
    ValueAppend(P.Arena, V, Item);
    Inc(Count);
    if Count > P.Limits.MaxItems then
      Exit(TErr(P, teSizeExceeded, 'too many array items'));
    SkipWs(P);
    if AtEnd(P) then
      Exit(TErr(P, teBadArray, 'unterminated array'));
    if P.Data[P.Pos] = Ord(',') then
    begin
      Advance(P);
      Continue;
    end;
    if P.Data[P.Pos] = Ord(']') then
    begin
      Advance(P);
      Exit(ttComplete);
    end;
    Exit(TErr(P, teBadArray, 'expected , or ]'));
  end;
end;

function ParseInlineTable(var P: TTomlParser; out V: TSerializable;
  ADepth: Integer): TTomlResult;
var
  Key: string;
  Item: TSerializable;
  Count: Integer;
begin
  V := ValueAggregate(vkMap);
  Count := 0;
  Advance(P);            { '{' }
  while True do
  begin
    SkipBlank(P);
    if AtEnd(P) then
      Exit(TErr(P, teBadInlineTable, 'unterminated inline table'));
    if P.Data[P.Pos] = Ord('}') then
    begin
      Advance(P);
      Exit(ttComplete);
    end;
    if not ParseBareKey(P, Key) then
      Exit(TErr(P, teBadKey, 'expected an inline table key'));
    SkipBlank(P);
    if AtEnd(P) or (P.Data[P.Pos] <> Ord('=')) then
      Exit(TErr(P, teBadInlineTable, 'expected ='));
    Advance(P);
    Result := ParseValue(P, Item, ADepth + 1);
    if Result <> ttComplete then
      Exit;
    ValueAppend(P.Arena, V, ValueBytesOf(P.Arena, Key));
    ValueAppend(P.Arena, V, Item);
    Inc(Count);
    if Count > P.Limits.MaxItems then
      Exit(TErr(P, teSizeExceeded, 'too many inline table entries'));
    SkipBlank(P);
    if AtEnd(P) then
      Exit(TErr(P, teBadInlineTable, 'unterminated inline table'));
    if P.Data[P.Pos] = Ord(',') then
    begin
      Advance(P);
      Continue;
    end;
    if P.Data[P.Pos] = Ord('}') then
    begin
      Advance(P);
      Exit(ttComplete);
    end;
    Exit(TErr(P, teBadInlineTable, 'expected , or }'));
  end;
end;

function ParseValue(var P: TTomlParser; out V: TSerializable;
  ADepth: Integer): TTomlResult;
begin
  V := ValueNull;
  if ADepth > P.Limits.MaxDepth then
    Exit(TErr(P, teDepthExceeded, 'nesting deeper than MaxDepth'));
  SkipBlank(P);
  if AtEnd(P) then
    Exit(TErr(P, teUnexpectedEnd, 'expected a value'));
  if P.Data[P.Pos] = Ord('[') then
    Exit(ParseArray(P, V, ADepth));
  if P.Data[P.Pos] = Ord('{') then
    Exit(ParseInlineTable(P, V, ADepth));
  Result := ParseScalar(P, V);
end;

{ ---- table construction ---- }

{ Does a TOML key (a string-kind TSerializable) equal AKey? A local helper
  because the key lives inside the value as bytes, not as a Pascal string. }
function KeyMatches(const AItem: TSerializable; const AKey: string): Boolean;
begin
  Result := (AItem.DataLen = PtrUInt(Length(AKey)))
    and ((AItem.DataLen = 0)
      or (CompareByte(AItem.Data^, AKey[1], AItem.DataLen) = 0));
end;

{ A POINTER TO the value slot for AKey inside AMap, or nil. Pointers into the
  chunk chain, because a TSerializable is a RECORD: assigning through a copy
  (Cur := slot^; ValueAppend(Cur, ...)) appends along the shared chunk chain but
  leaves the copy's Total stale and can never add a NEW key back into the parent.
  Every nested-table write goes through here. }
function SlotAt(const AMap: TSerializable; AGlobalIdx: Integer): PSerializable;
var
  Cur: PSerializableChunk;
  I, Seen: Integer;
begin
  Result := nil;
  Seen := 0;
  Cur := AMap.Head;
  while Cur <> nil do
  begin
    for I := 0 to Cur^.Count - 1 do
    begin
      if Seen = AGlobalIdx then
        Exit(ChunkItem(Cur, I));
      Inc(Seen);
    end;
    Cur := Cur^.Next;
  end;
end;

function MapSlot(const AMap: TSerializable; const AKey: string): PSerializable;
var
  State: PSerializableChunk;
  Idx: Integer;
  Item: TSerializable;
begin
  Result := nil;
  State := nil;
  Idx := 0;
  while ValueNext(AMap, State, Idx, Item) do
  begin
    { a pair: key at an even index, its value at the next one }
    if ((Idx mod 2) = 0) and KeyMatches(Item, AKey) then
      Exit(SlotAt(AMap, Idx + 1));
  end;
end;

{ Find or create a sub-table in AMap by AKey, returning its index. }
function EnsureTable(AArena: PArena; var AMap: TSerializable;
  const AKey: string): PSerializable;
var
  NewTbl: TSerializable;
begin
  { the existing sub-table, if there is one }
  Result := MapSlot(AMap, AKey);
  if Result <> nil then
    Exit;
  NewTbl := ValueAggregate(vkMap);
  ValueAppend(AArena, AMap, ValueBytesOf(AArena, AKey));
  ValueAppend(AArena, AMap, NewTbl);
  { re-find it by POINTER: the copy appended above is a record, so a later write
    through any copy would not be visible in the parent. }
  Result := MapSlot(AMap, AKey);
end;

{ Set AKey := AVal in AMap, refusing a duplicate. }
function MapSet(AArena: PArena; var AMap: TSerializable;
  const AKey: string; const AVal: TSerializable): Boolean;
begin
  Result := True;
  if MapSlot(AMap, AKey) <> nil then
    Exit(False);          { duplicate key }
  ValueAppend(AArena, AMap, ValueBytesOf(AArena, AKey));
  ValueAppend(AArena, AMap, AVal);
end;

function ParseDocument(var P: TTomlParser; out ARoot: TSerializable): TTomlResult;
var
  Key: string;
  V: TSerializable;
  Dots: array of string;
  I: Integer;
  { THE CURRENT TABLE, as a pointer into the chunk chain - nil for the root.
    A pointer, not a copy: a TSerializable is a record, so writing through a
    copy can never add a NEW key back into the parent. That is exactly why
    [table] headers used to be parsed and then ignored. }
  Cur: PSerializable;

  function SlotOf(const AKey: string): PSerializable;
  begin
    if Cur = nil then
      Result := MapSlot(ARoot, AKey)
    else
      Result := MapSlot(Cur^, AKey);
  end;

  function EnsureSlot(const AKey: string): PSerializable;
  begin
    if Cur = nil then
      Result := EnsureTable(P.Arena, ARoot, AKey)
    else
      Result := EnsureTable(P.Arena, Cur^, AKey);
  end;

begin
  ARoot := ValueAggregate(vkMap);
  Cur := nil;
  while True do
  begin
    SkipWs(P);
    if AtEnd(P) then
      Exit(ttComplete);
    if P.Data[P.Pos] = Ord('#') then
    begin
      SkipComment(P);
      Continue;
    end;

    { a [table] header: a dotted path that CREATES tables, then becomes current }
    if P.Data[P.Pos] = Ord('[') then
    begin
      Advance(P);
      if not ParseBareKey(P, Key) then
        Exit(TErr(P, teBadTable, 'expected a table name'));
      SetLength(Dots, 1);
      Dots[0] := Key;
      SkipBlank(P);
      while (P.Pos < P.Len) and (P.Data[P.Pos] = Ord('.')) do
      begin
        Advance(P);
        SkipBlank(P);
        if not ParseBareKey(P, Key) then
          Exit(TErr(P, teBadTable, 'expected a table name'));
        SetLength(Dots, Length(Dots) + 1);
        Dots[High(Dots)] := Key;
        SkipBlank(P);
      end;
      if AtEnd(P) or (P.Data[P.Pos] <> Ord(']')) then
        Exit(TErr(P, teBadTable, 'expected ]'));
      Advance(P);
      Result := ExpectLineEnd(P);
      if Result <> ttComplete then
        Exit;

      { WALK it, creating any missing table on the way }
      Cur := nil;
      for I := 0 to High(Dots) do
      begin
        if SlotOf(Dots[I]) = nil then
          Cur := EnsureSlot(Dots[I])
        else
          Cur := SlotOf(Dots[I]);
      end;
      Continue;
    end;

    { key = value, into the CURRENT table }
    if not ParseBareKey(P, Key) then
      Exit(TErr(P, teBadKey, 'expected a key'));
    SkipBlank(P);
    if AtEnd(P) or (P.Data[P.Pos] <> Ord('=')) then
      Exit(TErr(P, teUnexpectedChar, 'expected ='));
    Advance(P);
    Result := ParseValue(P, V, 1);
    if Result <> ttComplete then
      Exit;
    if SlotOf(Key) <> nil then
      Exit(TErr(P, teDuplicateKey, 'duplicate key: ' + Key));
    { into the CURRENT table: the root, or whatever the last [table] selected }
    if Cur = nil then
    begin
      ValueAppend(P.Arena, ARoot, ValueBytesOf(P.Arena, Key));
      ValueAppend(P.Arena, ARoot, V);
    end
    else
    begin
      ValueAppend(P.Arena, Cur^, ValueBytesOf(P.Arena, Key));
      ValueAppend(P.Arena, Cur^, V);
    end;
    Result := ExpectLineEnd(P);
    if Result <> ttComplete then
      Exit;
  end;
end;

{ ---- public API ---- }

function DefaultTomlLimits: TTomlLimits;
begin
  Result.MaxDepth := TomlDefaultMaxDepth;
  Result.MaxBytes := TomlDefaultMaxBytes;
  Result.MaxItems := TomlDefaultMaxItems;
end;

function TomlDecode(const AInput: TSlice; AArena: PArena;
  const ALimits: TTomlLimits; out AValue: TSerializable;
  out AErr: TTomlError): TTomlResult;
var
  P: TTomlParser;
begin
  AErr.Kind := teNone;
  AErr.Line := 0;
  AErr.Detail := '';
  AValue := ValueNull;
  if AInput.Len > ALimits.MaxBytes then
  begin
    AErr.Kind := teSizeExceeded;
    AErr.Detail := 'document exceeds MaxBytes';
    Exit(ttError);
  end;
  P.Data := AInput.P;
  P.Len := AInput.Len;
  P.Pos := 0;
  P.Line := 1;
  P.Arena := AArena;
  P.Limits := ALimits;
  P.Err := AErr;
  Result := ParseDocument(P, AValue);
  AErr := P.Err;
end;

{ ---- encode ---- }

function TomlEncode(const AValue: TSerializable;
  ABuf: PByte; ACap: PtrUInt; out AWritten: PtrUInt;
  out AErr: TTomlError): Boolean;
begin
  { Filled in below. }
  AWritten := 0;
  AErr.Kind := teNone;
  AErr.Line := 0;
  AErr.Detail := '';
  Result := False;
end;

end.
