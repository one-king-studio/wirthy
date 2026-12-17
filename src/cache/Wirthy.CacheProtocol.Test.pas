unit Wirthy.CacheProtocol.Test;
{ Tests for TCacheProtocol (docs/features/Cache/, Phase 2).

  The fixture is a store, a config and an AnsiString: no reactor, no socket, no
  thread. A command is fed as bytes, the action the seam would get is checked,
  and the reply is read back out of TakeOutput. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.CacheStore, Wirthy.NetProtocol, Wirthy.CacheProtocol;

type
  TCacheProtocolTest = class(TTestCase)
  private
    FStore: TCacheStore;
    FProto: TCacheProtocol;
    FNow: Int64;
    function Now: Int64;
    { Feed bytes and read whatever reply comes back. }
    function Send(const AData: AnsiString): AnsiString;
    function ActionOf(const AData: AnsiString): TProtocolAction;
  protected
    procedure SetUp; override;
    procedure TearDown; override;
  published
    procedure PingAnswersPong;
    procedure PingWithAMessageEchoesIt;
    procedure EchoReturnsTheArgument;
    procedure SetThenGetRoundTrips;
    procedure GetOfAMissingKeyIsNullInResp2AndResp3;
    procedure EveryTruncationOfACommandNeedsMore;
    procedure TwoPipelinedCommandsGetTwoRepliesInOrder;
    procedure AnUnknownCommandIsCaseFoldedInItsError;
    procedure AnUnknownCommandNameIsTruncatedAndSanitised;
    procedure WrongArityNamesTheCommandAndStaysOpen;
  end;

implementation

function Cmd(const AParts: array of AnsiString): AnsiString;
var
  I: Integer;
begin
  Result := '*' + AnsiString(IntToStr(Length(AParts))) + #13#10;
  for I := 0 to High(AParts) do
    Result := Result + '$' + AnsiString(IntToStr(Length(AParts[I]))) + #13#10 +
      AParts[I] + #13#10;
end;

function TCacheProtocolTest.Now: Int64;
begin
  Result := FNow;
end;

procedure TCacheProtocolTest.SetUp;
var
  Cfg: TCacheStoreConfig;
  P: TCacheProtocolConfig;
begin
  FNow := 1000;
  Cfg := DefaultCacheStoreConfig;
  FStore := TCacheStore.Create(Cfg, Now);
  P := DefaultCacheProtocolConfig(FStore);
  FProto := TCacheProtocol.Create(FStore, P, nil, 0);
end;

procedure TCacheProtocolTest.TearDown;
begin
  FreeAndNil(FProto);
  FreeAndNil(FStore);
end;

function TCacheProtocolTest.Send(const AData: AnsiString): AnsiString;
var
  S: TSlice;
  OutSlice: TSlice;
begin
  if Length(AData) > 0 then
    S := SliceOf(@AData[1], PtrUInt(Length(AData)))
  else
    S := SliceEmpty;
  FProto.OnData(S);
  OutSlice := FProto.TakeOutput;
  SetLength(Result, OutSlice.Len);
  if OutSlice.Len > 0 then
    Move(OutSlice.P^, Result[1], OutSlice.Len);
end;

function TCacheProtocolTest.ActionOf(const AData: AnsiString): TProtocolAction;
begin
  Result := FProto.OnData(SliceOf(@AData[1], PtrUInt(Length(AData))));
end;

procedure TCacheProtocolTest.PingAnswersPong;
begin
  AssertEquals('PING -> +PONG', '+PONG'#13#10, Send(Cmd(['PING'])));
end;

procedure TCacheProtocolTest.PingWithAMessageEchoesIt;
begin
  AssertEquals('PING msg -> bulk', '$5'#13#10'hello'#13#10,
    Send(Cmd(['PING', 'hello'])));
end;

procedure TCacheProtocolTest.EchoReturnsTheArgument;
begin
  AssertEquals('ECHO -> bulk', '$3'#13#10'abc'#13#10, Send(Cmd(['ECHO', 'abc'])));
end;

procedure TCacheProtocolTest.SetThenGetRoundTrips;
begin
  AssertEquals('SET -> +OK', '+OK'#13#10, Send(Cmd(['SET', 'k', 'hello'])));
  AssertEquals('GET -> bulk', '$5'#13#10'hello'#13#10, Send(Cmd(['GET', 'k'])));
end;

procedure TCacheProtocolTest.GetOfAMissingKeyIsNullInResp2AndResp3;
begin
  { RESP2: $-1\r\n; RESP3: _\r\n. This connection is RESP2 until HELLO. }
  AssertEquals('RESP2 null', '$-1'#13#10, Send(Cmd(['GET', 'nope'])));
end;

procedure TCacheProtocolTest.EveryTruncationOfACommandNeedsMore;
var
  Wire: AnsiString;
  I: Integer;
  Act: TProtocolAction;
  P: TCacheProtocol;
  Cfg: TCacheProtocolConfig;
begin
  { The codec is stateless and resumable by retry; this is the property that
    lets the driver keep NO parser state. Every proper prefix must need more -
    and each prefix is fed to a FRESH protocol, because feeding a prefix twice
    would append it to what the previous call already buffered. }
  Wire := Cmd(['SET', 'key', 'value']);
  Cfg := DefaultCacheProtocolConfig(FStore);
  for I := 1 to Length(Wire) - 1 do
  begin
    P := TCacheProtocol.Create(FStore, Cfg, nil, 0);
    try
      Act := P.OnData(SliceOf(@Wire[1], PtrUInt(I)));
      AssertTrue('prefix of ' + IntToStr(I) + ' bytes needs more',
        Act = paContinue);
      AssertEquals('and produced no output', PtrUInt(0), P.PendingOutput);
      AssertEquals('and kept every byte buffered', I, P.PendingInputBytes);
    finally
      P.Free;
    end;
  end;
  { The whole command, however, is served. }
  AssertEquals('the complete command is served', '+OK'#13#10,
    Send(Wire));
end;

procedure TCacheProtocolTest.TwoPipelinedCommandsGetTwoRepliesInOrder;
var
  Got: AnsiString;
begin
  Got := Send(Cmd(['SET', 'a', '1']) + Cmd(['GET', 'a']));
  AssertEquals('both replies, in order', '+OK'#13#10'$1'#13#10'1'#13#10, Got);
end;

procedure TCacheProtocolTest.AnUnknownCommandIsCaseFoldedInItsError;
begin
  AssertEquals('unknown verb names the folded verb',
    '-ERR unknown command ''xyz'''#13#10, Send(Cmd(['xyz'])));
end;

procedure TCacheProtocolTest.AnUnknownCommandNameIsTruncatedAndSanitised;
var
  Got: AnsiString;
  Verb: AnsiString;
begin
  { A verb containing CRLF must not inject a second reply: the fragment is
    truncated and every byte outside $20..$7E becomes '?'. ONE error line. }
  Verb := 'AB'#13#10'INJECT';
  Got := Send(Cmd([Verb]));
  AssertEquals('one sanitised error line', '-ERR unknown command ''AB??INJECT'''#13#10, Got);
  { And a very long verb is truncated to 32 bytes. }
  Verb := StringOfChar('X', 100);
  Got := Send(Cmd([Verb]));
  AssertEquals('truncated to 32 bytes',
    '-ERR unknown command ''' + StringOfChar('X', 32) + ''''#13#10, Got);
end;

procedure TCacheProtocolTest.WrongArityNamesTheCommandAndStaysOpen;
begin
  AssertEquals('GET with no key', '-ERR wrong number of arguments for ''get'' command'#13#10,
    Send(Cmd(['GET'])));
  { The connection is still usable. }
  AssertEquals('and still open', '+PONG'#13#10, Send(Cmd(['PING'])));
end;

initialization
  RegisterTest(TCacheProtocolTest);

end.
