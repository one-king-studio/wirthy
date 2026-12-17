unit Wirthy.HttpUrl.Test;
{ URL parsing and the Host header, per the SPEC's TUrl contract.

  Written BEFORE the unit exists, which is the loop the project asks for and
  which I inverted once already (ConfigStore). A compile failure is a legitimate
  red: the tests define the contract before there is an implementation to fit.

  What matters here is that a URL is attacker-controlled on the CLIENT side just
  as headers are on the server side. A client that mis-parses "http://evil.com\
  @good.com/" connects to the wrong host, and no amount of TLS fixes that. So the
  adversarial cases are as important as the happy ones. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.Slice, Wirthy.HttpUrl;

type
  THttpUrlTest = class(TTestCase)
  private
    FUrl: TUrl;
    FDetail: string;
    function Text(const S: TSlice): string;
    function Parse(const AText: string): Boolean;
    { Parses and asserts success, so a failure names the input. }
    procedure MustParse(const AText: string);
  published
    { The ordinary case: scheme, host, path. }
    procedure ParsesAnAbsoluteUrl;
    { No path means "/" on the wire, but the record keeps it EMPTY - the SPEC
      says empty means "/", and inventing a path in the record would make
      UrlHostHeader and the request line disagree. }
    procedure AnAbsentPathIsEmptyNotSlash;
    { A port is parsed when present. }
    procedure ParsesAnExplicitPort;
    { An omitted port is 0, meaning "scheme default" - not 80. Storing 80 would
      make https on a non-standard port indistinguishable from the default. }
    procedure AnOmittedPortIsZeroNotEighty;
    { Query and fragment are split off and the fragment is NEVER sent. }
    procedure SplitsQueryAndFragment;
    { userinfo is parsed, and is the classic phishing vector: everything before
      the LAST '@' in the authority is userinfo, so "a@b@host" is host "host". }
    procedure UserInfoEndsAtTheLastAtSign;
    { An IPv6 literal is bracketed, and its colons must not be read as a port
      separator. }
    procedure ParsesAnIpv6Literal;
    { Scheme-relative ("//host/path") has no scheme: accepted, with an empty
      scheme rather than a guess. }
    procedure ParsesASchemeRelativeUrl;
    { A relative path with no authority is not an absolute URL and must be
      refused with a reason rather than half-parsed. }
    procedure RefusesARelativePath;
    { Empty input is refused. }
    procedure RefusesAnEmptyUrl;
    { A host is required for an absolute URL: "http:///path" is not usable. }
    procedure RefusesAnAbsoluteUrlWithoutAHost;
    { An unparseable port is refused rather than silently defaulted. }
    procedure RefusesANonNumericPort;
    { The Host header includes the port ONLY when it is not the scheme default -
      RFC 7230 says the port may be omitted when it is the default, and sending
      ":80" for http is legal but noisy; sending ":8080" is required. }
    procedure HostHeaderOmitsTheDefaultPort;
    procedure HostHeaderIncludesANonDefaultPort;
    { An IPv6 literal keeps its brackets in the Host header - without them the
      header value is ambiguous. }
    procedure HostHeaderBracketsAnIpv6Literal;
  end;

implementation

function THttpUrlTest.Text(const S: TSlice): string;
begin
  Result := SliceText(S);
end;

function THttpUrlTest.Parse(const AText: string): Boolean;
begin
  FDetail := '';
  Result := ParseUrl(AText, FUrl, FDetail);
end;

procedure THttpUrlTest.MustParse(const AText: string);
begin
  AssertTrue('must parse [' + AText + ']: ' + FDetail, Parse(AText));
end;

procedure THttpUrlTest.ParsesAnAbsoluteUrl;
begin
  MustParse('http://example.com/health');
  AssertEquals('scheme', 'http', Text(FUrl.Scheme));
  AssertEquals('host', 'example.com', Text(FUrl.Host));
  AssertEquals('path', '/health', Text(FUrl.Path));
  AssertEquals('no userinfo', 0, Integer(FUrl.UserInfo.Len));
end;

procedure THttpUrlTest.AnAbsentPathIsEmptyNotSlash;
begin
  MustParse('http://example.com');
  { Empty, deliberately. The SPEC says empty means "/" - inventing a path in the
    record would make the record disagree with what the client must write. }
  AssertEquals('the record keeps it empty', 0, Integer(FUrl.Path.Len));
end;

procedure THttpUrlTest.ParsesAnExplicitPort;
begin
  MustParse('http://example.com:8080/x');
  AssertEquals('port', 8080, Integer(FUrl.Port));
  AssertEquals('host is still just the host', 'example.com', Text(FUrl.Host));
end;

procedure THttpUrlTest.AnOmittedPortIsZeroNotEighty;
begin
  MustParse('https://example.com/');
  { 0 means "scheme default". Storing 80 here would make https on 8443
    indistinguishable from https on its default. }
  AssertEquals('omitted port is 0', 0, Integer(FUrl.Port));
end;

procedure THttpUrlTest.SplitsQueryAndFragment;
begin
  MustParse('http://example.com/p?q=1&r=2#frag');
  AssertEquals('path excludes the query', '/p', Text(FUrl.Path));
  AssertEquals('query has no leading ?', 'q=1&r=2', Text(FUrl.Query));
  AssertEquals('fragment has no leading #', 'frag', Text(FUrl.Fragment));
end;

procedure THttpUrlTest.UserInfoEndsAtTheLastAtSign;
begin
  { The classic phishing construction: the visible "host" is a credential.
    Everything before the LAST '@' in the authority is userinfo. }
  MustParse('http://user:pass@evil@real.example/p');
  AssertEquals('the real host is after the last @', 'real.example',
    Text(FUrl.Host));
  AssertEquals('and the rest is userinfo', 'user:pass@evil',
    Text(FUrl.UserInfo));
end;

procedure THttpUrlTest.ParsesAnIpv6Literal;
begin
  MustParse('http://[::1]:8080/p');
  { Bracketed, and the colons inside must not be read as a port separator. }
  AssertEquals('host keeps the brackets', '[::1]', Text(FUrl.Host));
  AssertEquals('port after the bracket', 8080, Integer(FUrl.Port));
  AssertEquals('path', '/p', Text(FUrl.Path));
end;

procedure THttpUrlTest.ParsesASchemeRelativeUrl;
begin
  MustParse('//example.com/p');
  { No scheme: empty, not a guess. The caller knows the default for its context. }
  AssertEquals('empty scheme', 0, Integer(FUrl.Scheme.Len));
  AssertEquals('host', 'example.com', Text(FUrl.Host));
  AssertEquals('path', '/p', Text(FUrl.Path));
end;

procedure THttpUrlTest.RefusesARelativePath;
begin
  AssertFalse('a bare path is not an absolute URL', Parse('/just/a/path'));
  AssertTrue('and says why', FDetail <> '');
end;

procedure THttpUrlTest.RefusesAnEmptyUrl;
begin
  AssertFalse('empty is refused', Parse(''));
  AssertTrue('with a reason', FDetail <> '');
end;

procedure THttpUrlTest.RefusesAnAbsoluteUrlWithoutAHost;
begin
  AssertFalse('no host', Parse('http:///path'));
  AssertTrue('with a reason', FDetail <> '');
end;

procedure THttpUrlTest.RefusesANonNumericPort;
begin
  { Silently defaulting an unparseable port would connect somewhere other than
    where the operator wrote - the worst class of client bug. }
  AssertFalse('a bad port is refused', Parse('http://example.com:abc/'));
  AssertTrue('with a reason', FDetail <> '');
end;

procedure THttpUrlTest.HostHeaderOmitsTheDefaultPort;
var
  Buf: array[0..255] of Byte;
  H: TSlice;
begin
  MustParse('http://example.com/');
  AssertTrue('host header written', UrlHostHeader(FUrl, @Buf[0], SizeOf(Buf), H));
  AssertEquals('no port for the scheme default', 'example.com', Text(H));
end;

procedure THttpUrlTest.HostHeaderIncludesANonDefaultPort;
var
  Buf: array[0..255] of Byte;
  H: TSlice;
begin
  MustParse('http://example.com:8080/');
  AssertTrue('host header written', UrlHostHeader(FUrl, @Buf[0], SizeOf(Buf), H));
  AssertEquals('the port is included', 'example.com:8080', Text(H));
end;

procedure THttpUrlTest.HostHeaderBracketsAnIpv6Literal;
var
  Buf: array[0..255] of Byte;
  H: TSlice;
begin
  MustParse('http://[::1]/');
  AssertTrue('host header written', UrlHostHeader(FUrl, @Buf[0], SizeOf(Buf), H));
  { Without the brackets the header value is ambiguous: a bare "::1" could be a
    reg-name containing colons. }
  AssertEquals('brackets retained', '[::1]', Text(H));
end;

initialization
  RegisterTest(THttpUrlTest);

end.
