unit Wirthy.NetTlsCert;
{ Generating a self-signed certificate IN PROCESS, so a TLS server with no
  certificate can still start.

  WHY THIS IS WORTH BUILDING. "Turn on TLS" is the common case, and requiring
  openssl at install time contradicts the whole premise of this project - one
  binary, no runtime, no installer. mbedTLS already vendors X509_CREATE_C,
  CRT_WRITE_C and PEM_WRITE_C (verified: the config options are enabled and
  mbedtls_x509write_crt_pem, mbedtls_pk_write_key_pem and mbedtls_rsa_gen_key are
  all defined in the archives), so the capability is already paid for.

  WHAT THIS IS NOT. A self-signed certificate is not authenticated by anybody. It
  protects a connection against passive eavesdropping and nothing else: a client
  that does not already trust this exact certificate learns nothing about who it is
  talking to - and mbedTLS's own client refuses it for that reason. It is a
  starting point for development and for an internal service whose clients pin it,
  never a substitute for a real certificate on the open internet. The generated
  material is EPHEMERAL: a new key every process start, so nothing can pin it
  across restarts. A caller that needs stability must supply a certificate.

  STRUCT SIZES ARE MEASURED, NOT GUESSED, for the same reason as NetTls: a wrong
  size here is silent memory corruption. Measured against mbedTLS 3.6.7 x86-64:
    x509write_cert 112, pk_context 16, rsa_context 232 }

{$mode delphi}{$H+}

interface

uses
  SysUtils, ctypes, Sockets;

const
  { Measured with sizeof(); see the unit header. }
  TlsX509WriteCertSize = 112;
  TlsPkContextSize     = 16;
  TlsRsaContextSize    = 232;

  { 2048 is the smallest key size every current client accepts; 1024 is rejected
    outright by modern TLS stacks. }
  DefaultKeyBits = 2048;

  { PEM output is base64 plus armouring, so it is ~4/3 the DER size. 8 KiB is
    comfortable for a 2048-bit certificate and key. }
  TlsPemBufferSize = 8192;

type
  TSelfSignedCert = record
    CertPem: string;
    KeyPem: string;
  end;

{ Generate a self-signed certificate and its private key, as PEM.

  ACommonName is the subject CN. ASanList is the subjectAltName list in the same
  form openssl takes - "DNS:localhost,IP:127.0.0.1" - because that is the format
  the reader already knows and it is what mbedTLS parses. SANs are what modern
  clients actually check; the CN is legacy and ignored for verification, so a
  certificate with only a CN fails every verifying client, which looks exactly
  like a broken handshake.

  VALIDITY STARTS IN THE PAST, deliberately: a server and client whose clocks
  differ by a minute (two containers, a VM that just resumed) would otherwise
  reject a certificate that is "not yet valid". Backdating by a day costs nothing
  and removes a whole class of confusing failure.

  Returns False with AError rather than raising: a caller may want to fall back or
  report without unwinding. }
function GenerateSelfSignedCert(const ACommonName, ASanList: string;
  AKeyBits, AValidityDays: Integer; out ACert: TSelfSignedCert;
  out AError: string): Boolean;

{ The convenience the server uses: a certificate for localhost that a same-host
  client can pin. }
function GenerateLocalhostCert(out ACert: TSelfSignedCert;
  out AError: string): Boolean;

implementation

const
  MBEDTLS_MD_SHA256 = $09;
  MBEDTLS_PK_RSA = 1;
  { MBEDTLS_X509_CRT_VERSION_3 is 2, not 3. It is an INDEX into the X.509 version
    encoding (v1=0), not the human-readable version number - passing 3 writes an
    invalid ASN.1 version that parses nowhere. Verified in x509_crt.h:137. }
  MBEDTLS_X509_CRT_VERSION_3 = 2;
  MBEDTLS_X509_SAN_DNS_NAME = 2;
  MBEDTLS_X509_SAN_IP_ADDRESS = 7;

  { Length of the DRBG personalisation string below. A CONSTANT, never a literal
    at the call site. }
  GSeedLen = 15;

type
  { Aligned records wrapping the opaque structs, for the reason spelled out in
    NetTls: a bare byte array has alignment 1, and mbedTLS reaches into these
    through pointer and 64-bit loads. }
  {$ALIGN 16}
  TX509WriteCert = record
    Align: PtrUInt;
    Data: array[0..TlsX509WriteCertSize - 1] of Byte;
  end;
  TPkContext = record
    Align: PtrUInt;
    Data: array[0..TlsPkContextSize - 1] of Byte;
  end;
  TEntropy = record
    Align: PtrUInt;
    Data: array[0..831] of Byte;
  end;
  TCtrDrbg = record
    Align: PtrUInt;
    Data: array[0..343] of Byte;
  end;
  { mbedtls_x509_san_list, with every field at its MEASURED offset rather than a
    guessed layout:

      0  node.type   4    (padding)
      8  node.san.unstructured_name.tag         - unused by the writer
      16 node.san.unstructured_name.len
      24 node.san.unstructured_name.p
      80 next

    Measured with offsetof() against mbedTLS 3.6.7 x86-64: sizeof 88, and
    sizeof(mbedtls_x509_buf) 24 (tag, then 4 bytes of padding, then len and p).

    The writer (x509write.c:41) reads exactly `node.type` and
    `node.san.unstructured_name` (p, len) for the name types, and casts p to raw
    bytes - so for an IP address it wants the FOUR OR SIXTEEN ADDRESS BYTES, not
    the dotted text. Passing the text produces a certificate that no client can
    match against an address, which is the failure this cost a round to find. }
  PSanNode = ^TSanNode;
  TSanNode = record
    NodeType: cint;
    Pad0: cint;
    Tag: cint;
    Pad1: cint;
    Len: PtrUInt;
    P: PByte;
    Filler: array[0..47] of Byte;
    Next: PSanNode;
  end;

  { Backing storage for the linked list. The san_list the writer receives POINTS
    INTO this, so it has to outlive the write call - hence a record owned by the
    generator rather than locals inside the builder. }
  TSanStore = record
    Nodes: array[0..7] of TSanNode;
    IpBytes: array[0..7] of array[0..15] of Byte;
    { DNS values live here, not in a temporary: the node's P points at these bytes
      and the writer reads them AFTER the builder has returned. A local AnsiString
      would be freed at the end of the builder, leaving a dangling pointer that the
      writer would happily follow. }
    Text: array[0..7] of array[0..255] of AnsiChar;
  end;
  {$PACKRECORDS NORMAL}

var
  GEntropy: TEntropy;
  GCtrDrbg: TCtrDrbg;
  { The PERSONALISATION string handed to ctr_drbg_seed: it mixes this process's
    entropy with a constant so two instances seeded from identical entropy do not
    derive identical streams. The array must be long enough for the literal - a
    short one is a compile error, and a hand-counted seed LENGTH next to it is the
    bug this project has already been bitten by twice. }
  GSeedLabel: array[0..23] of AnsiChar = 'wirthy-cert-rng'#0#0#0;

procedure mbedtls_x509write_crt_init(ctx: Pointer); cdecl; external;
procedure mbedtls_x509write_crt_free(ctx: Pointer); cdecl; external;
{ FIVE parameters, not three. The trailing f_rng/p_rng pair is not optional even
  though the public key is already in the context: mbedTLS may need randomness
  while signing. A cdecl call with too few arguments reads whatever is in those
  registers and then CALLS IT as a function pointer - the observed symptom was an
  access violation inside the write with a stack that named the write itself. This
  is the same trap the NetTls header records for mbedtls_pk_parse_key's seven. }
function mbedtls_x509write_crt_pem(ctx: Pointer; buf: PAnsiChar;
  size: PtrUInt; f_rng, p_rng: Pointer): cint; cdecl; external;
procedure mbedtls_x509write_crt_set_version(ctx: Pointer; ver: cint); cdecl; external;
function mbedtls_x509write_crt_set_subject_name(ctx: Pointer;
  name: PAnsiChar): cint; cdecl; external;
function mbedtls_x509write_crt_set_issuer_name(ctx: Pointer;
  name: PAnsiChar): cint; cdecl; external;
procedure mbedtls_x509write_crt_set_subject_key(ctx, key: Pointer); cdecl; external;
procedure mbedtls_x509write_crt_set_issuer_key(ctx, key: Pointer); cdecl; external;
procedure mbedtls_x509write_crt_set_md_alg(ctx: Pointer; md: cint); cdecl; external;
function mbedtls_x509write_crt_set_validity(ctx: Pointer; nb, na: PAnsiChar): cint; cdecl; external;
function mbedtls_x509write_crt_set_basic_constraints(ctx: Pointer;
  is_ca: cint; max_pathlen: cint): cint; cdecl; external;
function mbedtls_x509write_crt_set_subject_alternative_name(ctx,
  san_list: Pointer): cint; cdecl; external;
procedure mbedtls_x509write_crt_set_serial_raw(ctx: Pointer; serial: PByte;
  len: PtrUInt); cdecl; external;

procedure mbedtls_pk_init(ctx: Pointer); cdecl; external;
procedure mbedtls_pk_free(ctx: Pointer); cdecl; external;
function mbedtls_pk_setup(ctx, info: Pointer): cint; cdecl; external;
function mbedtls_pk_info_from_type(pk_type: cint): Pointer; cdecl; external;
function mbedtls_pk_write_key_pem(ctx: Pointer; buf: PAnsiChar;
  size: PtrUInt): cint; cdecl; external;
function mbedtls_rsa_gen_key(ctx, f_rng, p_rng: Pointer;
  nbits, exponent: cint): cint; cdecl; external;

procedure mbedtls_entropy_init(ctx: Pointer); cdecl; external;
procedure mbedtls_ctr_drbg_init(ctx: Pointer); cdecl; external;
function mbedtls_ctr_drbg_seed(ctx, f_entropy, p_entropy: Pointer;
  custom: Pointer; len: PtrUInt): cint; cdecl; external;
function mbedtls_ctr_drbg_random(p_rng, output: Pointer; output_len: PtrUInt): cint; cdecl; external;
function mbedtls_entropy_func(data, output: Pointer; len: PtrUInt): cint; cdecl; external;
procedure mbedtls_entropy_free(ctx: Pointer); cdecl; external;
procedure mbedtls_ctr_drbg_free(ctx: Pointer); cdecl; external;

{ PSA CRYPTO MUST BE INITIALISED BEFORE ANY USE.

  This build has MBEDTLS_PSA_CRYPTO_C defined, so the RSA key generation and the
  certificate signing go through PSA rather than the legacy path. mbedTLS does not
  initialise it for you: calling into it first yields an access violation deep
  inside the write - which is exactly what happened here, and the stack pointed at
  mbedtls_x509write_crt_pem rather than at anything recognisable. The TLS handshake
  path never needed this because it does not sign anything until a certificate
  exists. }
function psa_crypto_init: cint; cdecl; external;

{ inet_pton parses both address families; see BuildSanList. }
function inet_pton(af: cint; src, dst: Pointer): cint; cdecl; external 'c';

{$linklib mbedtls}
{$linklib mbedx509}
{$linklib mbedcrypto}
{$linklib c}
{$linklib gcc}

var
  GRngReady: Boolean = False;

{ Structure sizes are fixed, so a single-threaded generator needs no more care
  than this: generation happens once at startup, before any connection exists. }
procedure EnsureRng;
var
  Rc: cint;
begin
  if GRngReady then
    Exit;
  if psa_crypto_init() <> 0 then
    raise Exception.Create('NetTlsCert: PSA crypto initialisation failed');
  mbedtls_entropy_init(@GEntropy.Data[0]);
  mbedtls_ctr_drbg_init(@GCtrDrbg.Data[0]);
  Rc := mbedtls_ctr_drbg_seed(@GCtrDrbg.Data[0], @mbedtls_entropy_func,
    @GEntropy.Data[0], @GSeedLabel[0], GSeedLen);
  if Rc <> 0 then
    raise Exception.CreateFmt('NetTlsCert: RNG seed failed (%d)', [Rc]);
  GRngReady := True;
end;

{ mbedtls_pk_rsa is a static inline in pk.h, so it is NOT a linkable symbol.
  Its whole body is a cast of pk_ctx, which is the second field of
  mbedtls_pk_context - offset 8 on any 64-bit target. Reading it through the
  record's own storage makes the layout assumption explicit and local, instead of
  being hidden in a pointer arithmetic expression at the call site. }
{ Build the SAN linked list from a spec of the form openssl accepts:
    "DNS:localhost,IP:127.0.0.1,IP:::1"

  IP values are converted to RAW BYTES because that is what the ASN.1 encoder
  writes for a GeneralName of type iPAddress - text in that field produces a
  certificate that cannot be matched against an address. inet_pton does the
  parsing for both families; hand-rolling an IPv6 parser here would be a bug farm
  for no gain. Note "IP:::1" is just the literal "::1" after the prefix, which is
  exactly why the prefix is stripped once rather than split on ':'. }
function BuildSanList(const ASpec: string; var AStore: TSanStore;
  out AHead: PSanNode; out AError: string): Boolean;
var
  Items: TStringArray;
  I, N: Integer;
  One, Kind, Value: string;
  Colon: Integer;
  Node: PSanNode;
  Buf: array[0..15] of Byte;
begin
  Result := False;
  AHead := nil;
  AError := '';
  Items := ASpec.Split([',']);
  N := 0;
  for I := 0 to Length(Items) - 1 do
  begin
    One := Trim(Items[I]);
    if One = '' then
      Continue;
    Colon := Pos(':', One);
    if Colon < 2 then
    begin
      AError := 'SAN entry needs a type prefix (DNS: or IP:): ' + One;
      Exit;
    end;
    Kind := UpperCase(Copy(One, 1, Colon - 1));
    Value := Copy(One, Colon + 1, Length(One));
    if Value = '' then
    begin
      AError := 'SAN entry has an empty value: ' + One;
      Exit;
    end;
    if N > High(AStore.Nodes) then
    begin
      AError := 'too many SAN entries; the limit is ' +
        IntToStr(Length(AStore.Nodes));
      Exit;
    end;
    Node := @AStore.Nodes[N];

    if Kind = 'DNS' then
    begin
      Node^.NodeType := MBEDTLS_X509_SAN_DNS_NAME;
      Node^.Len := PtrUInt(Length(Value));
      if Length(Value) > High(AStore.Text[N]) then
      begin
        AError := 'DNS SAN name too long: ' + Value;
        Exit;
      end;
      FillChar(AStore.Text[N], SizeOf(AStore.Text[N]), 0);
      Move(Value[1], AStore.Text[N][0], Length(Value));
      Node^.P := PByte(@AStore.Text[N][0]);
    end
    else if Kind = 'IP' then
    begin
      FillChar(Buf, SizeOf(Buf), 0);
      if inet_pton(AF_INET, PAnsiChar(AnsiString(Value)), @Buf[0]) = 1 then
      begin
        Node^.NodeType := MBEDTLS_X509_SAN_IP_ADDRESS;
        Node^.Len := 4;
        Move(Buf[0], AStore.IpBytes[N][0], 4);
        Node^.P := @AStore.IpBytes[N][0];
      end
      else if inet_pton(AF_INET6, PAnsiChar(AnsiString(Value)), @Buf[0]) = 1 then
      begin
        Node^.NodeType := MBEDTLS_X509_SAN_IP_ADDRESS;
        Node^.Len := 16;
        Move(Buf[0], AStore.IpBytes[N][0], 16);
        Node^.P := @AStore.IpBytes[N][0];
      end
      else
      begin
        AError := 'not an IP address: ' + Value;
        Exit;
      end;
    end
    else
    begin
      AError := 'unsupported SAN type "' + Kind + '"; use DNS: or IP:';
      Exit;
    end;

    Node^.Next := nil;
    if N > 0 then
      AStore.Nodes[N - 1].Next := Node
    else
      AHead := Node;
    Inc(N);
  end;

  if AHead = nil then
  begin
    AError := 'no usable SAN entries in: ' + ASpec;
    Exit;
  end;
  Result := True;
end;

function RsaOf(const APk: TPkContext): Pointer;
begin
  { pk_info at 0, pk_ctx at 8. }
  Result := Pointer(PPtrUInt(@APk.Data[0] + 8)^);
end;

{ mbedTLS writes PEM to the END of the buffer and returns 0 on success; the text
  starts at buf + size - strlen. Getting this backwards yields an empty string
  that parses nowhere, which is why it is done in one place. }
function PemFromBuffer(ABuf: PAnsiChar; ABufSize: PtrUInt): string;
var
  Walk: PAnsiChar;
begin
  Result := '';
  { THE PEM TEXT COMES BACK AT THE START OF THE BUFFER, not the end. This is easy
    to get backwards because the DER DOES go at the end: mbedtls_x509write_crt_pem
    writes DER at buf + size - der_len, then passes that pointer as the SOURCE to
    mbedtls_pem_write_buffer with `buf` as the destination (x509write_crt.c:678).
    The output is therefore NUL-terminated beginning at ABuf.

    My first version scanned backwards for the terminator - correct for the DER
    convention and wrong here - and reported "PEM came back empty" on a buffer
    that was actually full. }
  Walk := ABuf;
  while (Walk < ABuf + ABufSize) and (Walk^ <> #0) do
    Inc(Walk);
  if Walk > ABuf then
    SetString(Result, ABuf, PtrUInt(Walk - ABuf));
end;

function FormatValidity(ASecondsFromNow: Int64): AnsiString;
var
  T: TDateTime;
  Y, M, D, H, Mi, S, Ms: Word;
begin
  T := LocalTimeToUniversal(Now) + (ASecondsFromNow / 86400.0);
  DecodeDate(T, Y, M, D);
  DecodeTime(T, H, Mi, S, Ms);
  Result := AnsiString(Format('%.4d%.2d%.2d%.2d%.2d%.2d',
    [Y, M, D, H, Mi, S]));
end;

function GenerateSelfSignedCert(const ACommonName, ASanList: string;
  AKeyBits, AValidityDays: Integer; out ACert: TSelfSignedCert;
  out AError: string): Boolean;
var
  Write: TX509WriteCert;
  SubjectKey: TPkContext;
  PemBuf: array[0..TlsPemBufferSize - 1] of AnsiChar;
  Serial: array[0..15] of Byte;
  Subject: AnsiString;
  Head: PSanNode;
  SanStore: TSanStore;
  NotBefore, NotAfter: AnsiString;
  Rc: cint;
  KeyBits: Integer;
begin
  Result := False;
  ACert.CertPem := '';
  ACert.KeyPem := '';
  AError := '';

  if ACommonName = '' then
  begin
    AError := 'a self-signed certificate needs a common name';
    Exit;
  end;
  KeyBits := AKeyBits;
  if KeyBits < 2048 then
  begin
    { Not a warning. Every current TLS stack rejects a 1024-bit key, so generating
      one produces a certificate that fails everywhere for a reason that looks
      nothing like "the key was too small". }
    KeyBits := 2048;
  end;

  try
    EnsureRng;
  except
    on E: Exception do
    begin
      AError := E.Message;
      Exit;
    end;
  end;

  FillChar(Write, SizeOf(Write), 0);
  FillChar(SanStore, SizeOf(SanStore), 0);
  Head := nil;
  FillChar(SubjectKey, SizeOf(SubjectKey), 0);
  mbedtls_pk_init(@SubjectKey.Data[0]);
  { ONE finally for the whole body: there are eight Exit points below, and a key
    context holds an RSA key plus MPIs - leaking it on a failed generation would
    leak several KB per attempt, and a caller retrying a bad configuration would
    leak repeatedly. }
  try

  { ---- key generation ---- }
  if mbedtls_pk_setup(@SubjectKey.Data[0],
    mbedtls_pk_info_from_type(MBEDTLS_PK_RSA)) <> 0 then
  begin
    AError := 'NetTlsCert: pk_setup failed';
    Exit;
  end;

  { PKCS#1 public exponent. 65537 is the universal default and the only value
    worth using here. }
  Rc := mbedtls_rsa_gen_key(RsaOf(SubjectKey), @mbedtls_ctr_drbg_random,
    @GCtrDrbg.Data[0], KeyBits, 65537);
  if Rc <> 0 then
  begin
    AError := Format('NetTlsCert: key generation failed (%d)', [Rc]);
    Exit;
  end;

  { ---- certificate ---- }
  mbedtls_x509write_crt_init(@Write.Data[0]);
  { Version 3 is required for extensions (SAN, basic constraints). }
  mbedtls_x509write_crt_set_version(@Write.Data[0], MBEDTLS_X509_CRT_VERSION_3);
  mbedtls_x509write_crt_set_md_alg(@Write.Data[0], MBEDTLS_MD_SHA256);

  Subject := AnsiString('CN=' + ACommonName);
  if mbedtls_x509write_crt_set_subject_name(@Write.Data[0],
    PAnsiChar(Subject)) <> 0 then
  begin
    AError := 'NetTlsCert: subject name rejected';
    mbedtls_x509write_crt_free(@Write.Data[0]);
    Exit;
  end;
  { Self-signed: issuer IS subject. }
  if mbedtls_x509write_crt_set_issuer_name(@Write.Data[0],
    PAnsiChar(Subject)) <> 0 then
  begin
    AError := 'NetTlsCert: issuer name rejected';
    mbedtls_x509write_crt_free(@Write.Data[0]);
    Exit;
  end;

  { The same key signs and is certified: that is what "self-signed" means. }
  mbedtls_x509write_crt_set_subject_key(@Write.Data[0], @SubjectKey.Data[0]);
  mbedtls_x509write_crt_set_issuer_key(@Write.Data[0], @SubjectKey.Data[0]);

  { Backdated by a day; see the unit header for why. }
  NotBefore := FormatValidity(-86400);
  NotAfter := FormatValidity(Int64(AValidityDays) * 86400);
  if mbedtls_x509write_crt_set_validity(@Write.Data[0], PAnsiChar(NotBefore),
    PAnsiChar(NotAfter)) <> 0 then
  begin
    AError := 'NetTlsCert: validity rejected';
    mbedtls_x509write_crt_free(@Write.Data[0]);
    Exit;
  end;

  { A RANDOM serial. A fixed one is a fingerprint collision across every
    deployment that ever runs this, which is the opposite of what a serial is for. }
  FillChar(Serial, SizeOf(Serial), 0);
  if mbedtls_ctr_drbg_random(@GCtrDrbg.Data[0], @Serial[0], SizeOf(Serial)) <> 0 then
  begin
    AError := 'NetTlsCert: serial generation failed';
    mbedtls_x509write_crt_free(@Write.Data[0]);
    Exit;
  end;
  { Force the high bit clear so the DER integer is unambiguously positive. }
  Serial[0] := Serial[0] and $7F;
  if Serial[0] = 0 then
    Serial[0] := 1;
  mbedtls_x509write_crt_set_serial_raw(@Write.Data[0], @Serial[0], SizeOf(Serial));

  { Not a CA: this certificate may not sign others. Saying so explicitly stops a
    client from treating it as a trust anchor for anything but itself. }
  mbedtls_x509write_crt_set_basic_constraints(@Write.Data[0], 0, 0);

  if ASanList <> '' then
  begin
    if not BuildSanList(ASanList, SanStore, Head, AError) then
    begin
      mbedtls_x509write_crt_free(@Write.Data[0]);
      Exit;
    end;
    Rc := mbedtls_x509write_crt_set_subject_alternative_name(@Write.Data[0], Head);
    if Rc <> 0 then
    begin
      AError := Format('NetTlsCert: SAN list rejected (%d): %s', [Rc, ASanList]);
      mbedtls_x509write_crt_free(@Write.Data[0]);
      Exit;
    end;
  end;

  FillChar(PemBuf, SizeOf(PemBuf), 0);
  Rc := mbedtls_x509write_crt_pem(@Write.Data[0], @PemBuf[0], SizeOf(PemBuf),
    @mbedtls_ctr_drbg_random, @GCtrDrbg.Data[0]);
  mbedtls_x509write_crt_free(@Write.Data[0]);
  if Rc <> 0 then
  begin
    AError := Format('NetTlsCert: PEM write failed (%d)', [Rc]);
    Exit;
  end;
  ACert.CertPem := PemFromBuffer(@PemBuf[0], SizeOf(PemBuf));
  if ACert.CertPem = '' then
  begin
    AError := 'NetTlsCert: certificate PEM came back empty';
    Exit;
  end;

  FillChar(PemBuf, SizeOf(PemBuf), 0);
  Rc := mbedtls_pk_write_key_pem(@SubjectKey.Data[0], @PemBuf[0], SizeOf(PemBuf));
  if Rc <> 0 then
  begin
    AError := Format('NetTlsCert: key PEM write failed (%d)', [Rc]);
    Exit;
  end;
  ACert.KeyPem := PemFromBuffer(@PemBuf[0], SizeOf(PemBuf));
  if ACert.KeyPem = '' then
  begin
    AError := 'NetTlsCert: key PEM came back empty';
    Exit;
  end;

  Result := True;
  finally
    mbedtls_pk_free(@SubjectKey.Data[0]);
  end;
end;

function GenerateLocalhostCert(out ACert: TSelfSignedCert;
  out AError: string): Boolean;
begin
  { Both a DNS name and the loopback addresses, because a client may dial either
    and the SAN list is what decides. }
  Result := GenerateSelfSignedCert('localhost',
    'DNS:localhost,IP:127.0.0.1,IP:::1', DefaultKeyBits, 365, ACert, AError);
end;

end.
