unit Wirthy.HttpUrl;
{ URL parsing for the client direction, and the Host header derived from it.

  WHY THE CLIENT NEEDS THIS AT ALL. Origin-form server requests carry only a
  path, so the server never needed scheme, host or port. A CLIENT does, and it is
  security-relevant: a client that mis-parses "http://user@evil.example/" as host
  "user@evil.example" - or that reads an IPv6 literal's colons as a port - 
  connects somewhere other than where the operator wrote. No amount of TLS
  repairs a connection to the wrong host.

  STORAGE, and its one sharp edge. The record carries its own fixed buffer and
  the slices point INTO IT, which keeps parsing allocation-free per the SPEC. The
  consequence is that a TUrl must not be COPIED after parsing: the copy's slices
  would still point into the original's buffer. Stated here rather than left to
  be discovered; the alternative (offsets instead of slices) would break the
  contract the SPEC publishes. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.Slice;

const
  { 2 KiB is RFC 9110's recommendation for a request target, plus room for the
    scheme and authority a client URL adds. A longer URL is refused rather than
    truncated: a truncated URL connects to a truncated host. }
  MaxUrlBytes = 2048;

type
  TUrl = record
    { The parsed text, owned by the record. Slices below point into it. }
    Store: array[0..MaxUrlBytes - 1] of AnsiChar;
    Scheme: TSlice;      { "http" / "https" / empty for scheme-relative }
    UserInfo: TSlice;    { may be empty }
    Host: TSlice;        { keeps [] for an IPv6 literal }
    Port: Word;          { 0 = scheme default }
    Path: TSlice;        { empty means "/" }
    Query: TSlice;       { without the '?' }
    Fragment: TSlice;    { without the '#'; never sent on the wire }
  end;

{ Parse an absolute or scheme-relative URL.

  Absolute form: "scheme://[userinfo@]host[:port][/path][?query][#fragment]".
  Scheme-relative: "//host[:port][/path]...", which yields an EMPTY scheme rather
  than a guessed default - the caller knows what scheme its context implies.

  Returns False with a human-readable reason in ADetail for: empty input, a bare
  path (no authority), a missing host, an unparseable or out-of-range port, and
  an over-long URL. Every failure that a caller might otherwise paper over with a
  default is a failure here. }
function ParseUrl(const AText: string; out AUrl: TUrl;
  out ADetail: string): Boolean;

{ The Host header value: the host, plus the port when it is NOT the scheme
  default. An IPv6 literal keeps its brackets - without them the value is
  ambiguous, since a reg-name may contain colons.

  Returns False when AStorage is too small. }
function UrlHostHeader(const AUrl: TUrl; AStorage: PByte;
  ACapacity: PtrUInt; out AHeader: TSlice): Boolean;

{ The default port for a scheme, or 0 when unknown. Exported because the
  connection layer needs the same answer and a second copy is a second thing to
  get wrong. }
function DefaultPortFor(const AScheme: TSlice): Word;

implementation

function DefaultPortFor(const AScheme: TSlice): Word;
begin
  if SliceEqNoCase(AScheme, 'http') then
    Result := 80
  else if SliceEqNoCase(AScheme, 'https') then
    Result := 443
  else
    Result := 0;
end;

{ Point a slice at a range of the record's own storage. }
function SpanOf(var AUrl: TUrl; AStart, ALen: PtrUInt): TSlice;
begin
  if ALen = 0 then
    Exit(SliceEmpty);
  Result := SliceOf(@AUrl.Store[AStart], ALen);
end;

function IsSchemeChar(C: AnsiChar; AFirst: Boolean): Boolean;
begin
  if AFirst then
    Result := (C in ['a'..'z', 'A'..'Z'])
  else
    Result := (C in ['a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.']);
end;

function ParseUrl(const AText: string; out AUrl: TUrl;
  out ADetail: string): Boolean;
var
  S: AnsiString;
  L, I, SchemeLen, AuthStart, AuthEnd, PathStart: Integer;
  Authority: AnsiString;
  UserAt, HostColon, BracketClose: Integer;
  PortText: string;
  PortNum, P: Integer;
  HasScheme: Boolean;
  StoreLen: Integer;
begin
  Result := False;
  ADetail := '';
  FillChar(AUrl, SizeOf(AUrl), 0);

  S := AnsiString(Trim(AText));
  L := Length(S);
  if L = 0 then
  begin
    ADetail := 'empty URL';
    Exit;
  end;
  if L > MaxUrlBytes then
  begin
    ADetail := 'URL longer than ' + IntToStr(MaxUrlBytes) + ' bytes';
    Exit;
  end;

  { ---- scheme ---- }
  HasScheme := False;
  SchemeLen := 0;
  I := 1;
  if (L >= 1) and (S[1] in ['a'..'z', 'A'..'Z']) then
  begin
    while (I <= L) and IsSchemeChar(S[I], I = 1) do
      Inc(I);
    { A scheme must be followed by "://" to be an absolute URL. }
    if (I <= L) and (S[I] = ':') and (I + 2 <= L) and (S[I + 1] = '/')
       and (S[I + 2] = '/') then
    begin
      HasScheme := True;
      SchemeLen := I - 1;
      AuthStart := I + 3;
    end
    else
    begin
      ADetail := 'not an absolute URL (no "scheme://")';
      Exit;
    end;
  end
  else if (L >= 2) and (S[1] = '/') and (S[2] = '/') then
  begin
    { Scheme-relative: accepted, with an empty scheme rather than a guess. }
    AuthStart := 3;
  end
  else
  begin
    ADetail := 'not an absolute URL (a bare path has no host)';
    Exit;
  end;

  { ---- authority: up to the first '/', '?' or '#' ---- }
  AuthEnd := AuthStart;
  while (AuthEnd <= L) and (not (S[AuthEnd] in ['/', '?', '#'])) do
    Inc(AuthEnd);
  Authority := Copy(S, AuthStart, AuthEnd - AuthStart);
  if Authority = '' then
  begin
    ADetail := 'missing host';
    Exit;
  end;

  { Copy the whole URL into the record's store, then compute every slice against
    it. Done once, so the spans below are simple offsets into one buffer. }
  StoreLen := L;
  Move(S[1], AUrl.Store[0], StoreLen);
  if HasScheme then
    AUrl.Scheme := SpanOf(AUrl, 0, SchemeLen);

  { ---- userinfo: everything before the LAST '@' in the authority ----
    LAST, not first. "http://a@b@host/" has userinfo "a@b" and host "host"; a
    first-'@' split would call the host "b@host", which is the phishing shape. }
  UserAt := 0;
  for I := AuthEnd - 1 downto AuthStart do
    if AUrl.Store[I - 1] = '@' then
    begin
      UserAt := I;
      Break;
    end;

  if UserAt > 0 then
  begin
    AUrl.UserInfo := SpanOf(AUrl, AuthStart - 1, PtrUInt(UserAt - AuthStart));
    Inc(UserAt);   { first character AFTER the '@' }
  end
  else
    UserAt := AuthStart;

  { ---- host and optional port ---- }
  if (UserAt <= AuthEnd - 1) and (AUrl.Store[UserAt - 1] = '[') then
  begin
    { IPv6 literal: find the closing bracket; its colons are NOT port separators. }
    BracketClose := -1;
    for I := UserAt to AuthEnd - 1 do
      if AUrl.Store[I - 1] = ']' then
      begin
        BracketClose := I;
        Break;
      end;
    if BracketClose < 0 then
    begin
      ADetail := 'unterminated IPv6 literal';
      Exit;
    end;
    AUrl.Host := SpanOf(AUrl, UserAt - 1, PtrUInt(BracketClose - UserAt + 1));
    { BracketClose is 1-BASED, so the character AFTER the ']' lives at
      Store[BracketClose] (0-based). An earlier version tested Store[BracketClose-1],
      which is the ']' itself - so an IPv6 port was silently dropped, which is a
      connection to the wrong port rather than a parse error. }
    if (BracketClose < AuthEnd) and (AUrl.Store[BracketClose] = ':') then
      HostColon := BracketClose + 1
    else
      HostColon := 0;
  end
  else
  begin
    HostColon := 0;
    for I := UserAt to AuthEnd - 1 do
      if AUrl.Store[I - 1] = ':' then
      begin
        HostColon := I;
        Break;
      end;
    if HostColon > 0 then
      AUrl.Host := SpanOf(AUrl, UserAt - 1, PtrUInt(HostColon - UserAt))
    else
      AUrl.Host := SpanOf(AUrl, UserAt - 1, PtrUInt(AuthEnd - UserAt));
  end;

  if AUrl.Host.Len = 0 then
  begin
    ADetail := 'missing host';
    Exit;
  end;

  if HostColon > 0 then
  begin
    PortText := Trim(string(Copy(S, HostColon + 1, AuthEnd - HostColon - 1)));
    if PortText = '' then
    begin
      ADetail := 'empty port';
      Exit;
    end;
    PortNum := 0;
    for P := 1 to Length(PortText) do
    begin
      if not (PortText[P] in ['0'..'9']) then
      begin
        ADetail := 'port is not a number: ' + PortText;
        Exit;
      end;
      PortNum := PortNum * 10 + (Ord(PortText[P]) - Ord('0'));
      if PortNum > 65535 then
      begin
        ADetail := 'port out of range: ' + PortText;
        Exit;
      end;
    end;
    AUrl.Port := Word(PortNum);
  end;

  { ---- path, query, fragment ---- }
  PathStart := AuthEnd;
  if (PathStart <= L) and (S[PathStart] = '/') then
  begin
    I := PathStart;
    while (I <= L) and (not (S[I] in ['?', '#'])) do
      Inc(I);
    AUrl.Path := SpanOf(AUrl, PathStart - 1, PtrUInt(I - PathStart));
    PathStart := I;
  end;

  if (PathStart <= L) and (S[PathStart] = '?') then
  begin
    I := PathStart + 1;
    while (I <= L) and (S[I] <> '#') do
      Inc(I);
    AUrl.Query := SpanOf(AUrl, PathStart, PtrUInt(I - PathStart - 1));
    PathStart := I;
  end;

  if (PathStart <= L) and (S[PathStart] = '#') then
    AUrl.Fragment := SpanOf(AUrl, PathStart, PtrUInt(L - PathStart));

  Result := True;
end;

function UrlHostHeader(const AUrl: TUrl; AStorage: PByte;
  ACapacity: PtrUInt; out AHeader: TSlice): Boolean;
var
  N, Total: PtrUInt;
  PortText: string;
  Def: Word;
begin
  Result := False;
  AHeader := SliceEmpty;
  if AStorage = nil then
    Exit;

  { The port goes in only when it is NOT the scheme default. "example.com:80" is
    legal but noisy; omitting a NON-default port would send the request to the
    wrong virtual host, which is the failure that matters. }
  Def := DefaultPortFor(AUrl.Scheme);
  if (AUrl.Port <> 0) and (AUrl.Port <> Def) then
    PortText := ':' + IntToStr(AUrl.Port)
  else
    PortText := '';

  Total := AUrl.Host.Len + PtrUInt(Length(PortText));
  if Total > ACapacity then
    Exit;

  Move(AUrl.Host.P^, AStorage^, AUrl.Host.Len);
  N := AUrl.Host.Len;
  if PortText <> '' then
    Move(PortText[1], (AStorage + N)^, Length(PortText));
  Inc(N, PtrUInt(Length(PortText)));

  AHeader := SliceOf(AStorage, N);
  Result := True;
end;

end.
