unit TestHttpParserAdversarial;
{ The adversarial parser suite. This is an ACCEPTANCE CRITERION of
  Http_Foundation, not an optional extra: request smuggling and header injection
  are the project's largest attack surface.

  The stance under test is: REFUSE AMBIGUITY, NEVER RESOLVE IT. A parser that
  "helpfully" picks a winner between two conflicting length indicators is how
  nginx, Apache and several CDNs have been smuggled past. Every case here must
  produce a definite status, never a crash, hang or overrun.

  Every rejection must also be distinguishable from poIncomplete: treating a
  truncated request as malformed is a denial of service in itself. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry,
  Wirthy.Slice, Wirthy.HttpTypes, Wirthy.HttpParser;

type
  THttpParserAdversarialTest = class(TTestCase)
  private
    FStore: array[0..31] of THeader;
    FReq: TRequest;
    function Parse(const ARaw: AnsiString): TParseResult;
    function ParseWith(const ARaw: AnsiString;
      const ALimits: TParseLimits): TParseResult;
    procedure AssertRejected(AStatus: Word; const ARaw: AnsiString;
      const AWhy: string);
    procedure AssertIncomplete(const ARaw: AnsiString; const AWhy: string);
  published
    { --- smuggling: conflicting framing --- }
    procedure BothContentLengthAndTransferEncodingIs400;
    procedure DuplicateContentLengthIs400;
    procedure ChunkedRequestBodyIs501;
    procedure UnknownTransferEncodingIs501;
    { --- line ending and folding ambiguities --- }
    procedure BareLfInRequestLineIs400;
    procedure BareLfInHeadersIs400;
    procedure ObsFoldContinuationIs400;
    procedure LeadingSpaceHeaderIs400;
    { --- header syntax --- }
    procedure SpaceBeforeColonIs400;
    procedure HeaderWithoutColonIs400;
    procedure EmptyHeaderNameIs400;
    procedure NulInHeaderValueIs400;
    procedure BadHeaderNameTokenIs400;
    { --- request line --- }
    procedure EmptyRequestLineIs400;
    procedure ExtraSpaceInRequestLineIs400;
    procedure AbsoluteFormTargetIs400;
    procedure NonOriginFormTargetIs400;
    procedure BadVersionIs505;
    procedure Http2Is505;
    procedure Http09Is505;
    procedure GarbageVersionTokenIs400;
    { --- caps fail closed --- }
    procedure HeaderCountOverCapIs431;
    procedure HeaderBytesOverCapIs431;
    procedure BodyOverCapIs413;
    procedure HugeContentLengthIs413WithoutAllocating;
    { --- policy: methods we do not serve --- }
    procedure ConnectIs501;
    procedure TraceIs501;
    { --- incompleteness must never look like rejection --- }
    procedure TruncatedRequestLineIsIncompleteNot400;
    procedure TruncatedHeaderBlockIsIncompleteNot400;
    procedure TruncatedBodyIsIncompleteNot400;
    { --- the invariant across every vector --- }
    procedure EveryRejectionCarriesAStatus;
  end;

implementation

function ViewOf(const S: AnsiString): TSlice;
begin
  if Length(S) = 0 then
    Exit(SliceEmpty);
  Result.P := PByte(PAnsiChar(S));
  Result.Len := PtrUInt(Length(S));
end;

function THttpParserAdversarialTest.Parse(const ARaw: AnsiString): TParseResult;
begin
  Result := ParseWith(ARaw, DefaultParseLimits);
end;

function THttpParserAdversarialTest.ParseWith(const ARaw: AnsiString;
  const ALimits: TParseLimits): TParseResult;
begin
  FillChar(FStore, SizeOf(FStore), 0);
  FillChar(FReq, SizeOf(FReq), 0);
  Result := ParseRequest(ViewOf(ARaw), ALimits, @FStore[0], Length(FStore), FReq);
end;

procedure THttpParserAdversarialTest.AssertRejected(AStatus: Word;
  const ARaw: AnsiString; const AWhy: string);
var
  Res: TParseResult;
begin
  Res := Parse(ARaw);
  AssertEquals(AWhy + ': must be rejected, not accepted or incomplete',
    Ord(poRejected), Ord(Res.Outcome));
  AssertEquals(AWhy + ': status', AStatus, Res.Status);
end;

procedure THttpParserAdversarialTest.AssertIncomplete(const ARaw: AnsiString;
  const AWhy: string);
var
  Res: TParseResult;
begin
  Res := Parse(ARaw);
  AssertEquals(AWhy + ': must be incomplete, not rejected',
    Ord(poIncomplete), Ord(Res.Outcome));
end;

{ ---------- smuggling ---------- }

procedure THttpParserAdversarialTest.BothContentLengthAndTransferEncodingIs400;
begin
  { THE classic smuggling vector. Refused, never resolved. }
  AssertRejected(Status400BadRequest,
    'POST /x HTTP/1.1'#13#10 +
    'Content-Length: 5'#13#10 +
    'Transfer-Encoding: chunked'#13#10 + #13#10 +
    'hello', 'CL+TE');
end;

procedure THttpParserAdversarialTest.DuplicateContentLengthIs400;
begin
  { Two lengths, even if they agree, are ambiguous: a proxy and an origin can
    disagree about which to honour. }
  AssertRejected(Status400BadRequest,
    'POST /x HTTP/1.1'#13#10 +
    'Content-Length: 5'#13#10 +
    'Content-Length: 5'#13#10 + #13#10 +
    'hello', 'duplicate CL');
end;

procedure THttpParserAdversarialTest.ChunkedRequestBodyIs501;
begin
  { Chunked request bodies are out of scope for v1, but the answer is a definite
    501 - never a silent mis-frame of the body. }
  AssertRejected(Status501NotImplemented,
    'POST /x HTTP/1.1'#13#10 +
    'Transfer-Encoding: chunked'#13#10 + #13#10 +
    '0'#13#10#13#10, 'chunked body');
end;

procedure THttpParserAdversarialTest.UnknownTransferEncodingIs501;
begin
  AssertRejected(Status501NotImplemented,
    'POST /x HTTP/1.1'#13#10 +
    'Transfer-Encoding: gzip'#13#10 + #13#10, 'unknown TE');
end;

{ ---------- line endings and folding ---------- }

procedure THttpParserAdversarialTest.BareLfInRequestLineIs400;
begin
  { A bare LF terminator is the other half of the smuggling surface: if one hop
    accepts it and another does not, they disagree about message boundaries. }
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#10 + #10, 'bare LF request line');
end;

procedure THttpParserAdversarialTest.BareLfInHeadersIs400;
begin
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + 'Host: x'#10 + #13#10, 'bare LF header');
end;

procedure THttpParserAdversarialTest.ObsFoldContinuationIs400;
begin
  { A header line beginning with SP is obs-fold: deprecated, and a vector. }
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 +
    'X-Long: part-one'#13#10 +
    ' part-two'#13#10 + #13#10, 'obs-fold');
end;

procedure THttpParserAdversarialTest.LeadingSpaceHeaderIs400;
begin
  { A space before the header NAME is different from a space before the colon,
    and equally invalid. }
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + ' Host: x'#13#10 + #13#10, 'leading space header');
end;

{ ---------- header syntax ---------- }

procedure THttpParserAdversarialTest.SpaceBeforeColonIs400;
begin
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + 'Host : x'#13#10 + #13#10, 'space before colon');
end;

procedure THttpParserAdversarialTest.HeaderWithoutColonIs400;
begin
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + 'NoColonHere'#13#10 + #13#10, 'no colon');
end;

procedure THttpParserAdversarialTest.EmptyHeaderNameIs400;
begin
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + ': value'#13#10 + #13#10, 'empty name');
end;

procedure THttpParserAdversarialTest.NulInHeaderValueIs400;
begin
  { A NUL truncates in some downstream consumers (C string handling). }
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + 'Host: a'#0'b'#13#10 + #13#10, 'NUL in value');
end;

procedure THttpParserAdversarialTest.BadHeaderNameTokenIs400;
begin
  { A parenthesis is not a token character. }
  AssertRejected(Status400BadRequest,
    'GET / HTTP/1.1'#13#10 + 'Bad(Name): x'#13#10 + #13#10, 'bad name token');
end;

{ ---------- request line ---------- }

procedure THttpParserAdversarialTest.EmptyRequestLineIs400;
begin
  AssertRejected(Status400BadRequest, #13#10 + #13#10, 'empty request line');
end;

procedure THttpParserAdversarialTest.ExtraSpaceInRequestLineIs400;
begin
  { Two spaces produce an empty token, which is a malformed request line. }
  AssertRejected(Status400BadRequest,
    'GET  / HTTP/1.1'#13#10 + #13#10, 'double space');
end;

procedure THttpParserAdversarialTest.AbsoluteFormTargetIs400;
begin
  { "GET http://evil/ HTTP/1.1" to an origin server is the proxy form: refuse it
    rather than guess the intent. }
  AssertRejected(Status400BadRequest,
    'GET http://example.com/ HTTP/1.1'#13#10 + #13#10, 'absolute form');
end;

procedure THttpParserAdversarialTest.NonOriginFormTargetIs400;
begin
  AssertRejected(Status400BadRequest,
    'GET relative/path HTTP/1.1'#13#10 + #13#10, 'non-origin form');
end;

procedure THttpParserAdversarialTest.BadVersionIs505;
begin
  AssertRejected(Status505HTTPVersionNotSupported,
    'GET / HTTP/1.x'#13#10 + #13#10, 'bad minor');
end;

procedure THttpParserAdversarialTest.Http2Is505;
begin
  AssertRejected(Status505HTTPVersionNotSupported,
    'GET / HTTP/2.0'#13#10 + #13#10, 'HTTP/2 on a 1.1 parser');
end;

procedure THttpParserAdversarialTest.Http09Is505;
begin
  AssertRejected(Status505HTTPVersionNotSupported,
    'GET / HTTP/0.9'#13#10 + #13#10, 'HTTP/0.9');
end;

procedure THttpParserAdversarialTest.GarbageVersionTokenIs400;
begin
  { A version that is not even shaped like "HTTP/x.y" is MALFORMED, so 400. This
    is deliberately different from HTTP/2.0, which is well-formed but
    unsupported and therefore 505: the distinction tells a client whether to fix
    its request or to retry with a version we speak. }
  AssertRejected(Status400BadRequest,
    'GET / SHTTP/1.1'#13#10 + #13#10, 'garbage version token');
end;

{ ---------- caps fail closed ---------- }

procedure THttpParserAdversarialTest.HeaderCountOverCapIs431;
var
  L: TParseLimits;
  Raw: AnsiString;
  I: Integer;
begin
  L := DefaultParseLimits;
  L.MaxHeaderCount := 3;
  Raw := 'GET / HTTP/1.1'#13#10;
  for I := 1 to 5 do
    Raw := Raw + 'X-H' + IntToStr(I) + ': v'#13#10;
  Raw := Raw + #13#10;
  AssertEquals('over the header count cap', Ord(poRejected),
    Ord(ParseWith(Raw, L).Outcome));
  AssertEquals('status is 431', Status431RequestHeaderFieldsTooLarge,
    ParseWith(Raw, L).Status);
end;

procedure THttpParserAdversarialTest.HeaderBytesOverCapIs431;
var
  L: TParseLimits;
  Raw: AnsiString;
  I: Integer;
begin
  L := DefaultParseLimits;
  L.MaxHeaderBytes := 200;
  Raw := 'GET / HTTP/1.1'#13#10;
  for I := 1 to 10 do
    Raw := Raw + 'X-Pad' + IntToStr(I) + ': ' + StringOfChar('a', 40) + #13#10;
  Raw := Raw + #13#10;
  AssertEquals('over the header byte cap', Ord(poRejected),
    Ord(ParseWith(Raw, L).Outcome));
  AssertEquals('status is 431', Status431RequestHeaderFieldsTooLarge,
    ParseWith(Raw, L).Status);
end;

procedure THttpParserAdversarialTest.BodyOverCapIs413;
var
  L: TParseLimits;
  Raw: AnsiString;
begin
  L := DefaultParseLimits;
  L.MaxBodyBytes := 8;
  Raw := 'POST /x HTTP/1.1'#13#10 + 'Content-Length: 100'#13#10 + #13#10 +
    StringOfChar('a', 100);
  AssertEquals('over the body cap', Ord(poRejected), Ord(ParseWith(Raw, L).Outcome));
  AssertEquals('status is 413', Status413PayloadTooLarge, ParseWith(Raw, L).Status);
end;

procedure THttpParserAdversarialTest.HugeContentLengthIs413WithoutAllocating;
var
  Raw: AnsiString;
  Res: TParseResult;
begin
  { A length that would need 99 TB. The cap must be checked BEFORE any attempt
    to wait for the body, or the server sits on the connection forever. }
  Raw := 'POST /x HTTP/1.1'#13#10 +
    'Content-Length: 99999999999999'#13#10 + #13#10;
  Res := Parse(Raw);
  AssertEquals('rejected, not incomplete', Ord(poRejected), Ord(Res.Outcome));
  AssertEquals('status is 413', Status413PayloadTooLarge, Res.Status);
end;

{ ---------- methods we do not serve ---------- }

procedure THttpParserAdversarialTest.ConnectIs501;
begin
  { CONNECT turns the connection into a tunnel: a different framing entirely, so
    it must not be treated as an ordinary request. }
  AssertRejected(Status501NotImplemented,
    'CONNECT example.com:443 HTTP/1.1'#13#10 + #13#10, 'CONNECT');
end;

procedure THttpParserAdversarialTest.TraceIs501;
begin
  AssertRejected(Status501NotImplemented,
    'TRACE / HTTP/1.1'#13#10 + #13#10, 'TRACE');
end;

{ ---------- incompleteness is not rejection ---------- }

procedure THttpParserAdversarialTest.TruncatedRequestLineIsIncompleteNot400;
begin
  AssertIncomplete('GET / HTT', 'truncated request line');
end;

procedure THttpParserAdversarialTest.TruncatedHeaderBlockIsIncompleteNot400;
begin
  AssertIncomplete('GET / HTTP/1.1'#13#10 + 'Host: exa', 'truncated header');
end;

procedure THttpParserAdversarialTest.TruncatedBodyIsIncompleteNot400;
begin
  AssertIncomplete('POST /x HTTP/1.1'#13#10 + 'Content-Length: 10'#13#10 + #13#10 + 'abc',
    'truncated body');
end;

{ ---------- the invariant ---------- }

procedure THttpParserAdversarialTest.EveryRejectionCarriesAStatus;
var
  Cases: array[0..9] of AnsiString;
  Res: TParseResult;
  I: Integer;
begin
  { A rejection with status 0 would make the reactor send a malformed status
    line. Assert the invariant over a representative sample. }
  Cases[0] := 'GET / HTTP/1.1'#10#10;
  Cases[1] := 'GET http://x/ HTTP/1.1'#13#10#13#10;
  Cases[2] := 'GET / HTTP/9.9'#13#10#13#10;
  Cases[3] := 'GET / HTTP/1.1'#13#10'Bad'#13#10#13#10;
  Cases[4] := 'GET / HTTP/1.1'#13#10': v'#13#10#13#10;
  Cases[5] := 'GET  / HTTP/1.1'#13#10#13#10;
  Cases[6] := 'POST / HTTP/1.1'#13#10'Content-Length: 1'#13#10'Transfer-Encoding: chunked'#13#10#13#10'x';
  Cases[7] := 'CONNECT a:1 HTTP/1.1'#13#10#13#10;
  Cases[8] := 'GET / HTTP/1.1'#13#10' Host: x'#13#10#13#10;
  Cases[9] := #13#10#13#10;

  for I := 0 to High(Cases) do
  begin
    Res := Parse(Cases[I]);
    AssertEquals('case ' + IntToStr(I) + ' rejected', Ord(poRejected),
      Ord(Res.Outcome));
    AssertTrue('case ' + IntToStr(I) + ' carries a nonzero status', Res.Status > 0);
  end;
end;

initialization
  RegisterTest(THttpParserAdversarialTest);

end.
