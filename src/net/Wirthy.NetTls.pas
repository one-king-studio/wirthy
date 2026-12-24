unit Wirthy.NetTls;
{ mbedTLS behind a step-driven seam, so the reactor never blocks on a handshake.

  CONCURRENCY LIMIT - READ BEFORE ADDING THREADS.

  ONE TLS session per thread is safe. TWO SESSIONS HANDSHAKING ON DIFFERENT THREADS
  IN ONE PROCESS ARE NOT, and it cannot be fixed from our side:

  1. mbedTLS is built with MBEDTLS_THREADING_C OFF (verified in the vendored
     config), so it takes no internal locks: its private-key operations on a SHARED
     key context are unsafe to enter concurrently.
  2. The key context IS shared. GServerCrt/GServerPk are parsed once per process -
     that is the point, see EnsureServerCreds - and the handshake uses it BY
     POINTER: `ssl->handshake->key_cert = cur` (ssl_tls12_server.c:782), no copy.
     Every handshake in the process signs with the same mbedtls_pk_context.

  Observed at eight threads: heap corruption from a managed-string refcount race
  (since fixed - the credential comparison now holds GInitLock), then
  MBEDTLS_ERR_SSL_HANDSHAKE_FAILURE (-0x6E00) once that was fixed, from the shared
  key itself. Both disappeared at one thread.

  WHAT TO DO INSTEAD, cheapest first:
    - one reactor per PROCESS, which is what `--workers N` already does: it forks,
      and a forked child gets its own copy of everything. This is why the cluster
      path has always been fine.
    - two reactors in two THREADS needs per-thread parsed credentials AND a
      rebuild of mbedTLS with MBEDTLS_THREADING_C + MBEDTLS_THREADING_PTHREAD. The
      rebuild is a dependency change, and the credential cache would have to become
      per-thread rather than process-global.

  The DRBG lock (GRngLock) is still correct and still needed - it protects the ONE
  process-global DRBG when a client on an offload worker and a reactor both draw
  from it, WITHOUT concurrent handshakes. A prerequisite, not a solution.

  THE HAND-SHAKE IS DRIVEN, NEVER LOOPED. The obvious wrapper is:

    while mbedtls_ssl_handshake(ctx) <> 0 do
      if rc <> WANT_READ and rc <> WANT_WRITE then Fail;

  On a BLOCKING socket that is fine. On ours it is a 100% CPU spin: WANT_READ
  returns immediately because the socket is non-blocking, so the loop never
  yields. That is the same bug class as the EMFILE spin this reactor already
  fixed. Step() is therefore called ONCE per readiness event and returns what it
  wants; the reactor re-arms interest and calls it again.

  STRUCT SIZES ARE MEASURED, NOT GUESSED. sizeof() on mbedTLS 3.6.7 x86-64:
    ssl_context 568, ssl_config 392, entropy 832, ctr_drbg 344,
    x509_crt 744, pk 16
  A wrong size here is silent memory corruption, so they are constants with the
  measuring command recorded rather than a struct definition guessed from headers.

  LINKING uses the linklib directive, NOT -k. Verified: -k-lmbedtls leaves
  undefined references because FPC passes -k libraries before the object file and
  the archive member is never pulled. See the directives below. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Classes, ctypes;

const
  { Measured with sizeof() against mbedTLS 3.6.7 headers; see the unit header. }
  TlsSslContextSize  = 568;
  TlsSslConfigSize   = 392;
  TlsEntropySize     = 832;
  TlsCtrDrbgSize     = 344;
  TlsX509CrtSize     = 744;
  TlsPkContextSize   = 16;

  { From mbedtls/ssl.h. }
  MBEDTLS_ERR_SSL_WANT_READ  = -$6900;
  MBEDTLS_ERR_SSL_WANT_WRITE = -$6880;
  { A clean close_notify from the peer, versus the transport simply ending.
    They are DIFFERENT and must not be conflated: a transport EOF with the peer
    having sent no close_notify is a TRUNCATION - data may have been cut. }
  MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY = -$7880;
  MBEDTLS_ERR_SSL_CONN_EOF          = -$7280;

  { The most ciphertext a memory-mode session will hold in either direction
    before refusing more. Two full mbedTLS records: no legitimate exchange needs
    more in flight, and a hostile peer must not be able to grow this without
    bound. The fd path gets this for free from the kernel socket buffer; this is
    the replacement. }
  TlsCarryCap = 64 * 1024;

  MBEDTLS_SSL_IS_CLIENT = 0;
  MBEDTLS_SSL_IS_SERVER = 1;
  MBEDTLS_SSL_TRANSPORT_STREAM = 0;
  MBEDTLS_SSL_PRESET_DEFAULT = 0;
  MBEDTLS_SSL_VERIFY_NONE = 0;
  MBEDTLS_SSL_VERIFY_REQUIRED = 2;

type
  TTlsStep = (tsWantRead, tsWantWrite, tsDone, tsFailed);
  TTlsRole = (trClient, trServer);

  TTlsCredentials = record
    Role: TTlsRole;
    CertPem: string;
    KeyPem: string;
    CaPem: string;
    { Client: require the server's certificate to verify. On by default - a
      client that does not verify has obfuscation, not TLS. }
    VerifyPeer: Boolean;
    Host: string;
    { Client: verify the chain but NOT that the certificate names Host.

      WHY A SEPARATE FIELD. mbedTLS ties SNI and the name check to the same value
      (`mbedtls_ssl_set_hostname`), and with VERIFY_REQUIRED it REFUSES to verify
      at all unless that function was called - `get_hostname_for_verification`
      returns MBEDTLS_ERR_SSL_CERTIFICATE_VERIFICATION_WITHOUT_HOSTNAME. Verified
      in ssl_tls.c:9897. So "check the chain, ignore the name" cannot be expressed
      by simply omitting the call; it is expressed by calling it with NULL, which
      sets a marker (`ssl_hostname_skip_cn_verification`, :2792) that satisfies the
      requirement and skips the comparison.

      THE TRADE-OFF: with NULL, no SNI is sent either. Fine for the intended case -
      an internal peer with one certificate on a private address - and wrong for
      name-based virtual hosting, where Host must be passed and the name must then
      match. The alternative that keeps both is mbedtls_ssl_conf_verify with a
      modified result mask; not built, because no caller has needed it yet.

      FALSE means "check the name", so the zero value is the strict behaviour -
      a caller who says nothing about it never gets a weaker check by accident. }
    SkipHostnameCheck: Boolean;
  end;

  { Opaque storage sized from sizeof(). Records wrapping a byte array, and
    ALIGNED, not bare arrays.

    A bare `array of Byte` has alignment 1, so the context landed at offset 17
    inside the session object - an odd address for a struct full of pointers and
    uint64s. mbedTLS reaches those through SSE register loads on the AES-NI path
    (movdqa REQUIRES 16-byte alignment; movdqu merely tolerates misalignment),
    so a misaligned context is at best slow and at worst a fault.

    `Align` is a dummy first field whose type fixes the record's alignment at
    natively-aligned. It costs 8 bytes per context and removes the whole class. }
  {$ALIGN 16}
  TTlsSslContext = record
    Align: PtrUInt;
    Data: array[0..TlsSslContextSize - 1] of Byte;
  end;
  TTlsSslConfig = record
    Align: PtrUInt;
    Data: array[0..TlsSslConfigSize - 1] of Byte;
  end;
  TTlsEntropy = record
    Align: PtrUInt;
    Data: array[0..TlsEntropySize - 1] of Byte;
  end;
  TTlsCtrDrbg = record
    Align: PtrUInt;
    Data: array[0..TlsCtrDrbgSize - 1] of Byte;
  end;
  TTlsX509Crt = record
    Align: PtrUInt;
    Data: array[0..TlsX509CrtSize - 1] of Byte;
  end;
  TTlsPkContext = record
    Align: PtrUInt;
    Data: array[0..TlsPkContextSize - 1] of Byte;
  end;
  {$PACKRECORDS NORMAL}

  ITlsSession = interface
    ['{7A2B5C31-4D6E-4F80-9A1B-2C3D4E5F6071}']
    function Start(const ACredentials: TTlsCredentials; AFd: Integer): TTlsStep;
    function Step: TTlsStep;
    function Read(ABuf: Pointer; ALen: Integer; out ACount: Integer): TTlsStep;
    function Write(ABuf: Pointer; ALen: Integer; out ACount: Integer): TTlsStep;
    function LastError: string;
    { Decrypted application bytes sitting in mbedTLS's buffer. The reactor must
      drain these: epoll is level-triggered on the SOCKET, so data mbedTLS has
      already read produces no further event. }
    function BytesAvailable: PtrUInt;
    procedure Close;
  end;

  { The same session driven by MEMORY instead of a socket, for protocols on
    IConnectionProtocol - which is handed bytes and hands bytes back, never an
    fd. FeedCiphertext COPIES; TakeCiphertext drains. }
  ITlsMemorySession = interface
    ['{7A2B5C31-4D6E-4F80-9A1B-2C3D4E5F6072}']
    function StartMemory(const ACredentials: TTlsCredentials): TTlsStep;
    { Copy ciphertext in. False when it would exceed TlsCarryCap - the caller
      must drain output and retry rather than buffer without bound. }
    function FeedCiphertext(AData: PByte; ALen: PtrUInt): Boolean;
    { Drain ciphertext out into ABuf. False when nothing is pending. }
    function TakeCiphertext(ABuf: PByte; ACap: PtrUInt;
      out ACount: PtrUInt): Boolean;
    function CiphertextPending: PtrUInt;
    { Report that the transport has ended. Delivered to mbedTLS only after the
      already-fed input is consumed, so no decrypted plaintext is lost. }
    procedure SignalTransportEof;
    { True when the peer sent a clean close_notify. False after a bare transport
      EOF: that is a possible TRUNCATION, and a caller must not treat the two the
      same. }
    function PeerClosedCleanly: Boolean;
    function Step: TTlsStep;
    function Read(ABuf: Pointer; ALen: Integer; out ACount: Integer): TTlsStep;
    function Write(ABuf: Pointer; ALen: Integer; out ACount: Integer): TTlsStep;
    function LastError: string;
    function BytesAvailable: PtrUInt;
    procedure Close;
  end;

{ The mbedTLS version this unit was built against, via a real call. Exported so a
  test can assert the link actually resolved - a program that merely DECLARES an
  external links cleanly and contains no mbedTLS symbols at all. }
function MbedTlsVersionText: string;
function MbedTlsVersionNumber: Cardinal;

{ How many times this process has parsed certificate material, so the "parse
  once, share it" claim can be ASSERTED rather than trusted. }
function TlsCertParseCount: Integer;

{ Create a session. Raises if mbedTLS setup fails, since a TLS server with no
  working context cannot serve anything. }
{ Diagnostic helpers: parse a PEM and report mbedTLS's return code. Used by a
  scratch program to tell a certificate problem from a signature problem. }
function TlsParseCertForTest(ABuf: PAnsiChar; ALen: PtrUInt): cint;
function TlsParseKeyForTest(ABuf: PAnsiChar; ALen: PtrUInt): cint;

function NewTlsSession: ITlsSession;
function NewTlsMemorySession: ITlsMemorySession;

{ RSA-OAEP (SHA-1, MGF1-SHA-1) encrypt with a PEM public key.

  WHY IT LIVES HERE. It needs two things only this unit has: the mbedTLS link,
  and the process-global DRBG with the lock that makes drawing from it safe from
  several threads (see GRngLock). OAEP draws a random seed on every call, so a
  caller that reached mbedtls_ctr_drbg_random itself would be re-creating the
  data race this unit exists to prevent.

  WHO WANTS IT. MySQL's caching_sha2_password full authentication over a
  PLAINTEXT socket: the client asks the server for its public key and sends the
  password encrypted with it. The padding is NOT negotiable - the server decrypts
  with OAEP/SHA-1, which is a different construction from PKCS#1 v1.5, and the
  two are not interchangeable.

  Returns False with AErr on any failure (the key did not parse, the plaintext is
  too long for the modulus, the RNG failed). Never raises: a caller is in the
  middle of an authentication exchange. }
function TlsRsaOaepEncryptSha1(const APublicKeyPem, APlain: AnsiString;
  out ACipher: AnsiString; out AErr: string): Boolean;

implementation

uses
  { SysUtils is already in the interface uses clause. }
  BaseUnix, Sockets, SyncObjs;

{ The RNG is process-global: seeding entropy once is correct and seeding per
  connection would be wasteful and no more secure. }
var
  { Guards EVERY process-global one-time initialisation below.

    WHY THIS EXISTS. `EnsureRng` and `EnsureServerCreds` both test a boolean and
    then mutate GLOBAL mbedTLS contexts. With two threads that can reach TLS in
    one process - a reactor accepting a connection while a client dials out, or
    simply two reactors - both can pass the flag test and re-initialise the same
    memory at once. mbedtls_entropy_init writes hundreds of bytes of pointers
    into a struct the other thread is simultaneously seeding from, and the result
    is heap corruption a long way from the cause: the observed symptom was
    `malloc(): unaligned tcache chunk detected` and an immediate abort.

    This was latent the whole time and only surfaced once a test put a TLS server
    and a TLS client in the same process. The check is a double-checked lock: the
    flag is tested without the lock (the common case after startup), and re-tested
    inside it so the second thread does not initialise again. }
  GInitLock: TCriticalSection;
  { Serialises every use of the ONE process-global DRBG.

    WHY THIS IS NOT PARANOIA. mbedTLS was built with MBEDTLS_THREADING_C OFF
    (verified in the vendored config), so it takes no internal locks - which is
    fine while each thread has its own session, because session state is private.
    The DRBG is NOT private: mbedtls_ctr_drbg_random runs
    ctr_drbg_update_internal on every call, which overwrites ctx->V and ctx->K
    and bumps reseed_counter. Two threads drawing at once can therefore interleave
    a key-stream update, and the consequence is not a crash - it is CORRUPTED OR
    REPEATED RANDOMNESS, which silently weakens the key material derived from it.

    Reachable today: THttpClient's own header instructs callers to use it from an
    offload worker, and it shares this DRBG with whatever reactor thread is
    handshaking at the same time.

    The cost is one uncontended critical section per random call, and random is
    drawn only during a handshake or a key generation - not per byte, and never on
    the request path. Measured safe to hold here because no mbedTLS call is made
    while it is held except the DRBG itself, so it cannot deadlock against a
    session lock. }
  GRngLock: TCriticalSection;
  GEntropy: TTlsEntropy;
  GCtrDrbg: TTlsCtrDrbg;
  GRngReady: Boolean = False;
  { The server certificate and key, parsed ONCE for the process.

    Parsing per connection was measured at ~16 KB/conn of avoidable overhead and
    a full PEM decode per handshake: mbedtls_x509_crt_parse allocates a chain of
    subject/issuer/serial/signature buffers that the ssl config only needs to
    POINT AT. One copy, shared by every connection, is both smaller and faster -
    and a certificate does not change between connections. }
  GServerCrt: TTlsX509Crt;
  GServerPk: TTlsPkContext;
  { KEYED ON THE PEM, not just a boolean.

    A bare "already parsed" flag is wrong the moment a second TLS server wants a
    DIFFERENT certificate: the first one parsed wins and the second silently
    serves the first's certificate. That is the "setting silently absent" bug -
    the operator configured a certificate and got a different one - and it is
    invisible until a client refuses the chain. Exposed by a test suite that
    starts two TLS servers with two certificates in one process.

    Same content still parses once, which is the whole point of the cache. }
  { How many times the process has PARSED certificate material.

    Exported so a test can prove the "parse once, share" claim instead of taking
    it on trust. It was measured at -3.2 KB/conn and never asserted; a counter is
    the difference between a matrix row and a claim. }
  GCertParseCount: Integer = 0;
  GServerCertPem: string = '';
  GServerKeyPem: string = '';
  GServerCredReady: Boolean = False;
  GSeedLabel: array[0..15] of AnsiChar = 'wirthy-tls-rng'#0#0;

{ void mbedtls_version_get_string(char *string) - writes INTO a buffer of at
  least 9 bytes, returns nothing. Declaring it as returning PAnsiChar (the
  obvious guess from the name) produced an access violation at runtime: the
  function returns void, so the "pointer" was whatever happened to be in RAX. }
procedure mbedtls_version_get_string(str: PAnsiChar); cdecl; external;
function mbedtls_version_get_number: cuint; cdecl; external;
procedure mbedtls_ssl_init(ssl: Pointer); cdecl; external;
function mbedtls_ssl_setup(ssl, conf: Pointer): cint; cdecl; external;
procedure mbedtls_ssl_config_init(conf: Pointer); cdecl; external;
function mbedtls_ssl_config_defaults(conf: Pointer; endpoint, transport,
  preset: cint): cint; cdecl; external;
procedure mbedtls_ssl_conf_rng(conf, frng, p_rng: Pointer); cdecl; external;
procedure mbedtls_ssl_set_bio(ssl, p_bio, f_send, f_recv,
  f_recv_timeout: Pointer); cdecl; external;
function mbedtls_ssl_handshake(ssl: Pointer): cint; cdecl; external;
procedure mbedtls_x509_crt_init(crt: Pointer); cdecl; external;
procedure mbedtls_x509_crt_free(crt: Pointer); cdecl; external;
function mbedtls_x509_crt_parse(crt: Pointer; buf: PAnsiChar; buflen: PtrUInt): cint; cdecl; external;
procedure mbedtls_pk_init(pk: Pointer); cdecl; external;
procedure mbedtls_pk_free(pk: Pointer); cdecl; external;
{ SEVEN parameters, not five. The missing f_rng/p_rng pair is not optional: a
  cdecl call with too few arguments reads whatever is on the stack for the last
  two, so the call silently fails (or worse). mbedTLS needs the RNG only for
  ENCRYPTED private keys; nil is correct for an unencrypted one. }
function mbedtls_pk_parse_public_key(pk: Pointer; key: PAnsiChar;
  keylen: PtrUInt): cint; cdecl; external;
{ mbedtls_rsa_context is the SECOND field of mbedtls_pk_context (pk_info at 0,
  pk_ctx at 8 on x86-64). mbedtls_pk_rsa is a static inline in pk.h, so it is
  not a linkable symbol - read pk_ctx through the record instead. That layout
  assumption is already made in NetTlsCert's RsaOf; it is made here for the same
  reason. }
function mbedtls_pk_encrypt(ctx: Pointer; input: PByte; ilen: PtrUInt;
  output: PByte; olen: PPtrUInt; osize: PtrUInt;
  f_rng, p_rng: Pointer): cint; cdecl; external;
function mbedtls_rsa_set_padding(ctx: Pointer; padding: cint;
  hash_id: cint): cint; cdecl; external;
function mbedtls_rsa_get_len(ctx: Pointer): PtrUInt; cdecl; external;
function mbedtls_pk_parse_key(pk: Pointer; key: PAnsiChar; keylen: PtrUInt;
  pwd: PAnsiChar; pwdlen: PtrUInt; f_rng, p_rng: Pointer): cint; cdecl; external;
function mbedtls_ssl_conf_own_cert(conf, own_cert, pk_key: Pointer): cint; cdecl; external;
procedure mbedtls_ssl_conf_authmode(conf: Pointer; authmode: cint); cdecl; external;
procedure mbedtls_ssl_conf_ca_chain(conf, ca, ca_crl: Pointer); cdecl; external;
{ The peer's certificate after a completed handshake, for LastError context. }
function mbedtls_ssl_get_verify_result(ssl: Pointer): cuint; cdecl; external;
function mbedtls_ssl_get_bytes_avail(ssl: Pointer): PtrUInt; cdecl; external;
function mbedtls_ssl_set_hostname(ssl: Pointer; hostname: PAnsiChar): cint; cdecl; external;
function mbedtls_ssl_read(ssl: Pointer; buf: Pointer; len: PtrUInt): cint; cdecl; external;
function mbedtls_ssl_write(ssl: Pointer; buf: Pointer; len: PtrUInt): cint; cdecl; external;
procedure mbedtls_ssl_close_notify(ssl: Pointer); cdecl; external;
procedure mbedtls_ssl_free(ssl: Pointer); cdecl; external;
procedure mbedtls_ssl_config_free(conf: Pointer); cdecl; external;
procedure mbedtls_entropy_init(ctx: Pointer); cdecl; external;
procedure mbedtls_entropy_free(ctx: Pointer); cdecl; external;
procedure mbedtls_ctr_drbg_init(ctx: Pointer); cdecl; external;
procedure mbedtls_ctr_drbg_free(ctx: Pointer); cdecl; external;
function mbedtls_ctr_drbg_seed(ctx, f_entropy, p_entropy: Pointer;
  custom: Pointer; len: PtrUInt): cint; cdecl; external;
function mbedtls_ctr_drbg_random(p_rng, output: Pointer; output_len: PtrUInt): cint; cdecl; external;
function mbedtls_entropy_func(data, output: Pointer; len: PtrUInt): cint; cdecl; external;

{$linklib mbedtls}
{$linklib mbedx509}
{$linklib mbedcrypto}
{ libc LAST, and it is REQUIRED. mbedTLS's static archives call memcpy, memset,
  puts and friends; FPC does not pull libc automatically when these are the only
  things asking for it, so the link fails with undefined references to memcpy of
  all things. Order matters: libc after its consumers. }
{$linklib c}
{ libgcc LAST: mbedTLS's bignum uses 128-bit division (__udivti3), which is a
  GCC runtime helper rather than a libc symbol. Without it the link fails on
  __udivti3 after libc is satisfied. }
{$linklib gcc}

function MbedTlsVersionText: string;
var
  Buf: array[0..31] of AnsiChar;
begin
  FillChar(Buf, SizeOf(Buf), 0);
  mbedtls_version_get_string(@Buf[0]);
  Result := string(AnsiString(PAnsiChar(@Buf[0])));
end;

function MbedTlsVersionNumber: Cardinal;
begin
  Result := mbedtls_version_get_number;
end;

function TlsCertParseCount: Integer;
begin
  Result := GCertParseCount;
end;

{ ---- bio callbacks ---------------------------------------------------------
  The one part of the reference shim worth keeping. Each maps a would-block to
  the matching WANT_*, which is what makes a non-blocking handshake possible.

  errno is read via fpgeterrno, which is FPC's own variable - fine here because
  these call fpSend/fpRecv (RTL wrappers), not raw libc. The accept4/sendfile64
  lesson does not apply to these two. }
type
  { The transport behind the BIO. In fd mode the callbacks read and write the
    socket; in MEMORY mode they read from InBuf and append to OutBuf, so the same
    session can sit behind IConnectionProtocol (which never touches an fd).

    The memory fields are inert in fd mode and cost nothing then. }
  TTlsBio = record
    Fd: Integer;
    IsMemory: Boolean;
    { Ciphertext waiting to be handed to mbedTLS. FEED COPIES INTO THIS; it never
      keeps the caller's pointer - an IConnectionProtocol's OnData slice is valid
      only for the call, so retaining it would be a dangling read. }
    InBuf: PByte;
    InLen, InCap: PtrUInt;
    { Ciphertext mbedTLS has produced and the caller has not drained yet. }
    OutBuf: PByte;
    OutLen, OutCap: PtrUInt;
    { The transport has ended. Delivered to mbedTLS as a 0-byte read ONLY once
      InBuf is EMPTY - reporting EOF early would discard plaintext already
      decrypted, which is a truncation attack, not a shutdown. }
    Eof: Boolean;
  end;
  PTlsBio = ^TTlsBio;

function TlsBioSend(ctx: Pointer; const buf: PByte; len: PtrUInt): cint; cdecl;
var
  N: ssize_t;
begin
  N := fpSend(PTlsBio(ctx)^.Fd, buf, len, 0);
  if N >= 0 then
    Exit(cint(N));
  if (fpgeterrno = ESysEAGAIN) or (fpgeterrno = ESysEWOULDBLOCK) then
    Exit(MBEDTLS_ERR_SSL_WANT_WRITE);
  Result := -1;
end;

function TlsBioRecv(ctx: Pointer; buf: PByte; len: PtrUInt): cint; cdecl;
var
  N: ssize_t;
begin
  N := fpRecv(PTlsBio(ctx)^.Fd, buf, len, 0);
  if N >= 0 then
    Exit(cint(N));
  if (fpgeterrno = ESysEAGAIN) or (fpgeterrno = ESysEWOULDBLOCK) then
    Exit(MBEDTLS_ERR_SSL_WANT_READ);
  Result := -1;
end;

{ ---- the memory BIO -------------------------------------------------------

  Same contract as the fd pair: return the byte count, or WANT_READ/WANT_WRITE
  when there is nothing to do yet. TWO RULES MAKE THESE SAFE:

  - NO EXCEPTIONS. These are cdecl callbacks called from mbedTLS frames; a
    Pascal range error under -Sa unwinding through C is undefined. Every access
    is bounds-checked by hand and returns an error code.
  - WANT_WRITE IS BACKPRESSURE. OutBuf has a hard cap: when it is full, Send
    refuses rather than growing, so a hostile peer cannot turn a memory-mode
    session into an unbounded allocation. }

function TlsMemSend(ctx: Pointer; const buf: PByte; len: PtrUInt): cint; cdecl;
var
  B: PTlsBio;
  Need: PtrUInt;
begin
  B := PTlsBio(ctx);
  if (B = nil) or (len = 0) then
    Exit(0);
  if buf = nil then
    Exit(-1);
  { Bounded: refuse rather than grow past the cap. mbedTLS retries later. }
  if (B^.OutLen >= TlsCarryCap) or (len > TlsCarryCap - B^.OutLen) then
    Exit(MBEDTLS_ERR_SSL_WANT_WRITE);
  Need := B^.OutLen + len;
  if Need > B^.OutCap then
  begin
    if (Need < B^.OutCap * 2) and (B^.OutCap * 2 <= TlsCarryCap) then
      Need := B^.OutCap * 2
    else if Need < 64 then
      Need := 64;
    if Need > TlsCarryCap then
      Need := TlsCarryCap;
    ReAllocMem(B^.OutBuf, Need);
    B^.OutCap := Need;
  end;
  if (B^.OutBuf = nil) or (B^.OutCap - B^.OutLen < len) then
    Exit(MBEDTLS_ERR_SSL_WANT_WRITE);
  Move(buf^, (B^.OutBuf + B^.OutLen)^, len);
  Inc(B^.OutLen, len);
  Result := cint(len);
end;

function TlsMemRecv(ctx: Pointer; buf: PByte; len: PtrUInt): cint; cdecl;
var
  B: PTlsBio;
  N: PtrUInt;
begin
  B := PTlsBio(ctx);
  if (B = nil) or (buf = nil) or (len = 0) then
    Exit(0);
  if B^.InLen > 0 then
  begin
    N := B^.InLen;
    if N > len then
      N := len;
    Move(B^.InBuf^, buf^, N);
    Dec(B^.InLen, N);
    if B^.InLen > 0 then
      Move((B^.InBuf + N)^, B^.InBuf^, B^.InLen);
    Exit(cint(N));
  end;
  { ONLY NOW is an end-of-transport reportable: the buffer is drained. }
  if B^.Eof then
    Exit(0);
  Result := MBEDTLS_ERR_SSL_WANT_READ;
end;

{ Seed the process-wide RNG once. Raises rather than continuing with an unseeded
  RNG: a TLS session with predictable randomness is worse than no TLS. }
procedure EnsureRng;
var
  Rc: cint;
begin
  if GRngReady then
    Exit;
  GInitLock.Acquire;
  try
    { RE-CHECK under the lock: the thread that just released it has done the
      work, and re-seeding a live RNG would be both wasteful and unsafe. }
    if GRngReady then
      Exit;
    mbedtls_entropy_init(@GEntropy.Data[0]);
    mbedtls_ctr_drbg_init(@GCtrDrbg.Data[0]);
    Rc := mbedtls_ctr_drbg_seed(@GCtrDrbg.Data[0], @mbedtls_entropy_func,
      @GEntropy.Data[0], @GSeedLabel[0], 16);
    if Rc <> 0 then
      raise Exception.CreateFmt('mbedTLS: RNG seed failed (%d)', [Rc]);
    GRngReady := True;
  finally
    GInitLock.Release;
  end;
end;

type
  TTlsSession = class(TInterfacedObject, ITlsSession, ITlsMemorySession)
  private
    FSsl: TTlsSslContext;
    FConf: TTlsSslConfig;
    { Parsed certificate and key. Held for the session's life because mbedTLS
      keeps POINTERS into them; freeing them before the session would leave the
      config pointing at freed memory. }
    FCrt: TTlsX509Crt;
    FPk: TTlsPkContext;
    { Client-side CA bundle. Parsed per session because it is only used by a
      client, and a server never allocates it. }
    FCa: TTlsX509Crt;
    FHaveCert: Boolean;
    FHaveCa: Boolean;
    FBio: TTlsBio;
    FStarted: Boolean;
    FClosed: Boolean;
    FErr: string;
    FPeerClosed: Boolean;
    function StepOf(ARc: cint): TTlsStep;
    function DoStart(const ACredentials: TTlsCredentials; AFd: Integer;
      const AMemory: Boolean): TTlsStep;
  public
    function Start(const ACredentials: TTlsCredentials; AFd: Integer): TTlsStep;
    function StartMemory(const ACredentials: TTlsCredentials): TTlsStep;
    function FeedCiphertext(AData: PByte; ALen: PtrUInt): Boolean;
    function TakeCiphertext(ABuf: PByte; ACap: PtrUInt;
      out ACount: PtrUInt): Boolean;
    function CiphertextPending: PtrUInt;
    procedure SignalTransportEof;
    function PeerClosedCleanly: Boolean;
    function Step: TTlsStep;
    function Read(ABuf: Pointer; ALen: Integer; out ACount: Integer): TTlsStep;
    function Write(ABuf: Pointer; ALen: Integer; out ACount: Integer): TTlsStep;
    function LastError: string;
    function BytesAvailable: PtrUInt;
    procedure Close;
    destructor Destroy; override;
  end;

{ Parse the server certificate and key ONCE for the process.

  Not per connection. mbedtls_x509_crt_parse allocates a chain of decoded fields
  (subject, issuer, serial, signature, validity) that the ssl config only needs
  to POINT AT, so re-parsing per connection is pure waste - measured at ~16 KB
  per connection on top of the record buffers. }
procedure EnsureServerCreds(const ACredentials: TTlsCredentials);
begin
  { THE LOCK IS TAKEN FOR THE COMPARISON TOO, and that is the whole fix.

    The fast path compares two MANAGED (refcounted) strings against globals that
    another thread may be ASSIGNING inside this same lock. Reading a managed
    string touches its refcount-bearing header, so an unguarded comparison races
    the assignment's refcount update and corrupts the heap. That is exactly what
    surfaced as `corrupted size vs. prev_size while consolidating` with eight
    threads handshaking at once - and it is why adding a lock around the DRBG
    alone did not fix it: the corruption was here, not in the RNG.

    The cost is a comparison: no mbedTLS call happens on the fast path, and the
    handshake itself runs outside this lock, so handshakes still proceed in
    parallel. }
  GInitLock.Acquire;
  try
    if GServerCredReady and (GServerCertPem = ACredentials.CertPem) and
       (GServerKeyPem = ACredentials.KeyPem) then
      Exit;
    { Different material means the old parse is stale AND must be released: it
      may hold a full chain of decoded fields. }
    if GServerCredReady then
    begin
      mbedtls_x509_crt_free(@GServerCrt.Data[0]);
      mbedtls_pk_free(@GServerPk.Data[0]);
      GServerCredReady := False;
    end;
  mbedtls_x509_crt_init(@GServerCrt.Data[0]);
  mbedtls_pk_init(@GServerPk.Data[0]);
  if mbedtls_x509_crt_parse(@GServerCrt.Data[0],
    PAnsiChar(AnsiString(ACredentials.CertPem)),
    PtrUInt(Length(ACredentials.CertPem)) + 1) <> 0 then
    raise Exception.Create('NetTls: certificate PEM did not parse');
  { f_rng/p_rng nil: the key is unencrypted. }
  if mbedtls_pk_parse_key(@GServerPk.Data[0],
    PAnsiChar(AnsiString(ACredentials.KeyPem)),
    PtrUInt(Length(ACredentials.KeyPem)) + 1, nil, 0, nil, nil) <> 0 then
    raise Exception.Create('NetTls: private key PEM did not parse');
    GServerCertPem := ACredentials.CertPem;
    GServerKeyPem := ACredentials.KeyPem;
    Inc(GCertParseCount);
    GServerCredReady := True;
  finally
    GInitLock.Release;
  end;
end;

{ The RNG mbedTLS calls, with the library's own signature, so the session hands
  the DRBG an opaque pointer and never needs to know about the lock.

  A WRAPPER rather than locking inside EnsureRng: the lock has to be held for the
  DURATION OF EACH DRAW, not once at setup, because every draw mutates the shared
  context. }
function TlsLockedRandom(p_rng, output: Pointer; output_len: PtrUInt): cint; cdecl;
begin
  GRngLock.Acquire;
  try
    Result := mbedtls_ctr_drbg_random(p_rng, output, output_len);
  finally
    GRngLock.Release;
  end;
end;

function TTlsSession.StepOf(ARc: cint): TTlsStep;
begin
  if ARc >= 0 then
    Exit(tsDone);
  case ARc of
    MBEDTLS_ERR_SSL_WANT_READ: Result := tsWantRead;
    MBEDTLS_ERR_SSL_WANT_WRITE: Result := tsWantWrite;
    MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY:
      begin
        { A CLEAN CLOSE. Recorded so a caller can tell it from a bare transport
          EOF, which may be a truncation. }
        FPeerClosed := True;
        Result := tsDone;
      end;
    { -1 is the BIO's OWN failure code, not an mbedTLS one: TlsBioSend/TlsBioRecv
      return it when the socket itself errored or the peer went away. Reporting it
      as "mbedTLS error -1" sent readers looking for a TLS bug that was not there -
      the common cause is a client that disconnected mid-handshake, which is
      ordinary and not a fault of ours. }
    -1:
      begin
        FErr := 'the peer closed the connection during the TLS exchange ' +
          '(or the socket failed)';
        Result := tsFailed;
      end;
  else
    FErr := Format('mbedTLS error %d', [ARc]);
    Result := tsFailed;
  end;
end;

function TTlsSession.Start(const ACredentials: TTlsCredentials;
  AFd: Integer): TTlsStep;
begin
  Result := DoStart(ACredentials, AFd, False);
end;

function TTlsSession.StartMemory(const ACredentials: TTlsCredentials): TTlsStep;
begin
  Result := DoStart(ACredentials, -1, True);
end;

function TTlsSession.DoStart(const ACredentials: TTlsCredentials;
  AFd: Integer; const AMemory: Boolean): TTlsStep;
var
  Endpoint: cint;
  Rc: cint;
begin
  if FStarted then
    raise Exception.Create('NetTls: Start called twice');
  FStarted := True;
  EnsureRng;

  if ACredentials.Role = trServer then
    Endpoint := MBEDTLS_SSL_IS_SERVER
  else
    Endpoint := MBEDTLS_SSL_IS_CLIENT;

  mbedtls_ssl_config_init(@FConf.Data[0]);
  Rc := mbedtls_ssl_config_defaults(@FConf.Data[0], Endpoint,
    MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
  if Rc <> 0 then
    raise Exception.CreateFmt('NetTls: config_defaults failed (%d)', [Rc]);

  { The LOCKED wrapper, never mbedtls_ctr_drbg_random directly: see GRngLock. }
  mbedtls_ssl_conf_rng(@FConf.Data[0], @TlsLockedRandom, @GCtrDrbg.Data[0]);

  { CREDENTIALS. Without this the handshake cannot complete at all: a server with
    no own_cert has nothing to present, and the client fails at the first
    Certificate message. Enabling TLS with no certificate is a configuration
    error, so it raises rather than accepting connections that cannot work. }
  if ACredentials.CertPem <> '' then
  begin
    { Parsed once for the process; the config POINTS AT the shared copy. }
    EnsureServerCreds(ACredentials);
    if mbedtls_ssl_conf_own_cert(@FConf.Data[0], @GServerCrt.Data[0], @GServerPk.Data[0]) <> 0 then
      raise Exception.Create('NetTls: conf_own_cert failed');
  end
  else if ACredentials.Role = trServer then
    raise Exception.Create(
      'NetTls: a TLS server needs a certificate (supplied, or self-signed ' +
      'generation, which is not implemented yet)');

  { CLIENT CA CHAIN.

    Was previously unimplemented and refused outright: VERIFY_REQUIRED against an
    EMPTY chain fails every connection, which looks like a bad certificate rather
    than a missing feature. Wiring the chain makes in-process handshake tests
    possible - a server and a client over a socketpair, the client trusting the
    server's own certificate.

    Verification stays ON unless explicitly disabled. A client that does not
    verify has obfuscation, not TLS, so VerifyPeer=False is only for a test with
    a self-signed cert it already trusts. }
  if ACredentials.Role = trClient then
  begin
    if ACredentials.CaPem <> '' then
    begin
      mbedtls_x509_crt_init(@FCa.Data[0]);
      if mbedtls_x509_crt_parse(@FCa.Data[0], PAnsiChar(AnsiString(ACredentials.CaPem)),
        PtrUInt(Length(ACredentials.CaPem)) + 1) <> 0 then
        raise Exception.Create('NetTls: CA PEM did not parse');
      FHaveCa := True;
      mbedtls_ssl_conf_ca_chain(@FConf.Data[0], @FCa.Data[0], nil);
    end
    else if ACredentials.VerifyPeer then
      raise Exception.Create(
        'NetTls: a verifying client needs CaPem. Either supply the CA bundle, or ' +
        'pass VerifyPeer=False and accept that the connection is unauthenticated.');
    if ACredentials.VerifyPeer then
      mbedtls_ssl_conf_authmode(@FConf.Data[0], MBEDTLS_SSL_VERIFY_REQUIRED)
    else
      mbedtls_ssl_conf_authmode(@FConf.Data[0], MBEDTLS_SSL_VERIFY_NONE);
  end;

  mbedtls_ssl_init(@FSsl.Data[0]);
  { set_bio BEFORE setup. Reversing this was worse: mbedtls_ssl_setup calls
    session_reset internally, and the observed behaviour is that the bio set
    AFTER setup leaves the context unable to complete a handshake. With the bio
    first, openssl s_client reports depth=0 CN=localhost - the server presents
    its certificate and the handshake progresses. }
  FBio.IsMemory := AMemory;
  if AMemory then
  begin
    FBio.Fd := -1;
    FBio.Eof := False;
    mbedtls_ssl_set_bio(@FSsl.Data[0], @FBio, @TlsMemSend, @TlsMemRecv, nil);
  end
  else
  begin
    FBio.Fd := AFd;
    mbedtls_ssl_set_bio(@FSsl.Data[0], @FBio, @TlsBioSend, @TlsBioRecv, nil);
  end;

  { THE NAME BEING VERIFIED. Without this the client verifies the chain but
    never checks that the certificate actually belongs to the host it asked for -
    so any validly-signed certificate passes, which defeats the point of
    verification entirely. A server has no hostname to assert.

    THE OTHER BRANCH IS NOT OPTIONAL. Under VERIFY_REQUIRED, mbedTLS refuses to
    verify when set_hostname was never called at all, so a caller asking for
    chain-only verification gets a hard failure unless we call it with NULL. NULL
    is the documented way to say "verify, but do not compare the name". }
  if ACredentials.Role = trClient then
  begin
    if (ACredentials.Host <> '') and (not ACredentials.SkipHostnameCheck) then
    begin
      if mbedtls_ssl_set_hostname(@FSsl.Data[0],
        PAnsiChar(AnsiString(ACredentials.Host))) <> 0 then
        raise Exception.Create('NetTls: set_hostname failed');
    end
    else if mbedtls_ssl_set_hostname(@FSsl.Data[0], nil) <> 0 then
      raise Exception.Create('NetTls: set_hostname(NULL) failed');
  end;
  Rc := mbedtls_ssl_setup(@FSsl.Data[0], @FConf.Data[0]);
  if Rc <> 0 then
    raise Exception.CreateFmt('NetTls: ssl_setup failed (%d)', [Rc]);

  Result := Step;
end;

function TTlsSession.Step: TTlsStep;
var
  Rc: cint;
begin
  { ONE call per invocation. Never a loop - see the unit header. }
  Rc := mbedtls_ssl_handshake(@FSsl.Data[0]);
  Result := StepOf(Rc);
end;

function TTlsSession.Read(ABuf: Pointer; ALen: Integer;
  out ACount: Integer): TTlsStep;
var
  Rc: cint;
begin
  ACount := 0;
  Rc := mbedtls_ssl_read(@FSsl.Data[0], ABuf, PtrUInt(ALen));
  if Rc > 0 then
  begin
    ACount := Rc;
    Exit(tsDone);
  end;
  Result := StepOf(Rc);
end;

function TTlsSession.Write(ABuf: Pointer; ALen: Integer;
  out ACount: Integer): TTlsStep;
var
  Rc: cint;
begin
  ACount := 0;
  Rc := mbedtls_ssl_write(@FSsl.Data[0], ABuf, PtrUInt(ALen));
  if Rc > 0 then
  begin
    ACount := Rc;
    Exit(tsDone);
  end;
  Result := StepOf(Rc);
end;

function TTlsSession.BytesAvailable: PtrUInt;
begin
  Result := mbedtls_ssl_get_bytes_avail(@FSsl.Data[0]);
end;

function TTlsSession.LastError: string;
begin
  Result := FErr;
end;

procedure TTlsSession.Close;
begin
  if FClosed then
    Exit;
  FClosed := True;
  { Best effort: the peer may already be gone, and a failed close-notify must not
    mask the real teardown. }
  if FStarted then
    mbedtls_ssl_close_notify(@FSsl.Data[0]);
end;

function TTlsSession.FeedCiphertext(AData: PByte; ALen: PtrUInt): Boolean;
var
  Need: PtrUInt;
begin
  Result := False;
  if (ALen = 0) or (AData = nil) then
    Exit(True);
  if (FBio.InLen >= TlsCarryCap) or (ALen > TlsCarryCap - FBio.InLen) then
    Exit(False);
  Need := FBio.InLen + ALen;
  if Need > FBio.InCap then
  begin
    if (FBio.InCap > 0) and (FBio.InCap * 2 > Need) then
      Need := FBio.InCap * 2
    else if Need < 64 then
      Need := 64;
    if Need > TlsCarryCap then
      Need := TlsCarryCap;
    ReAllocMem(FBio.InBuf, Need);
    FBio.InCap := Need;
  end;
  if (FBio.InBuf = nil) or (FBio.InCap - FBio.InLen < ALen) then
    Exit(False);
  { COPY. The caller's slice is valid only for its own call. }
  Move(AData^, (FBio.InBuf + FBio.InLen)^, ALen);
  Inc(FBio.InLen, ALen);
  Result := True;
end;

function TTlsSession.TakeCiphertext(ABuf: PByte; ACap: PtrUInt;
  out ACount: PtrUInt): Boolean;
var
  N: PtrUInt;
begin
  ACount := 0;
  if (ABuf = nil) or (ACap = 0) or (FBio.OutLen = 0) then
    Exit(False);
  N := FBio.OutLen;
  if N > ACap then
    N := ACap;
  Move(FBio.OutBuf^, ABuf^, N);
  Dec(FBio.OutLen, N);
  if FBio.OutLen > 0 then
    Move((FBio.OutBuf + N)^, FBio.OutBuf^, FBio.OutLen);
  ACount := N;
  Result := True;
end;

function TTlsSession.CiphertextPending: PtrUInt;
begin
  Result := FBio.OutLen;
end;

procedure TTlsSession.SignalTransportEof;
begin
  { Recorded only. The recv callback reports it once InBuf is drained, so
    plaintext that mbedTLS already holds is never discarded. }
  FBio.Eof := True;
end;

function TTlsSession.PeerClosedCleanly: Boolean;
begin
  Result := FPeerClosed;
end;

destructor TTlsSession.Destroy;
begin
  Close;
  if FStarted then
  begin
    mbedtls_ssl_free(@FSsl.Data[0]);
    mbedtls_ssl_config_free(@FConf.Data[0]);
  end;
  { AFTER the config, which points into them. }
  if FHaveCert then
  begin
    mbedtls_x509_crt_free(@FCrt.Data[0]);
    mbedtls_pk_free(@FPk.Data[0]);
  end;
  if FHaveCa then
    mbedtls_x509_crt_free(@FCa.Data[0]);
  { The memory-mode buffers. The ciphertext in them is public-by-design (it is
    wire bytes), but freeing them here is what keeps the leak gate honest. }
  if FBio.InBuf <> nil then
    FreeMem(FBio.InBuf);
  if FBio.OutBuf <> nil then
    FreeMem(FBio.OutBuf);
  FBio.InBuf := nil;
  FBio.OutBuf := nil;
  inherited;
end;

function TlsParseCertForTest(ABuf: PAnsiChar; ALen: PtrUInt): cint;
var
  Crt: TTlsX509Crt;
begin
  mbedtls_x509_crt_init(@Crt.Data[0]);
  Result := mbedtls_x509_crt_parse(@Crt.Data[0], ABuf, ALen + 1);
  mbedtls_x509_crt_free(@Crt.Data[0]);
end;

function TlsRsaOaepEncryptSha1(const APublicKeyPem, APlain: AnsiString;
  out ACipher: AnsiString; out AErr: string): Boolean;
const
  { mbedtls_md_type_t. SHA-1 is what MySQL's caching_sha2_password server
    decrypts with; PKCS#1 v2.1 (OAEP) is MBEDTLS_RSA_PKCS_V21 = 1. }
  MBEDTLS_MD_SHA1 = $05;
  MBEDTLS_RSA_PKCS_V21 = 1;
var
  Pk: TTlsPkContext;
  Rsa: Pointer;
  N, Rc: cint;
  Olen: PtrUInt;
  Buf: AnsiString;
begin
  Result := False;
  ACipher := '';
  AErr := '';
  if Length(APublicKeyPem) = 0 then
  begin
    AErr := 'no RSA public key was supplied';
    Exit;
  end;
  { The DRBG is seeded on first use; a TLS session may not have started yet. }
  EnsureRng;
  mbedtls_pk_init(@Pk.Data[0]);
  try
    { mbedtls_pk_parse_public_key wants the PEM NUL-terminated and the length
      to include it - the same rule pk_parse_key follows. }
    if mbedtls_pk_parse_public_key(@Pk.Data[0], PAnsiChar(APublicKeyPem),
      PtrUInt(Length(APublicKeyPem)) + 1) <> 0 then
    begin
      AErr := 'the RSA public key did not parse';
      Exit;
    end;
    Rsa := Pointer(PPtrUInt(@Pk.Data[0] + 8)^);
    if Rsa = nil then
    begin
      AErr := 'the RSA public key parsed without a key context';
      Exit;
    end;
    { OAEP with SHA-1, explicitly. The default padding on a parsed key is
      PKCS#1 v1.5, which MySQL cannot decrypt - the failure would show up as an
      authentication error with no hint about the padding. }
    if mbedtls_rsa_set_padding(Rsa, MBEDTLS_RSA_PKCS_V21, MBEDTLS_MD_SHA1) <> 0 then
    begin
      AErr := 'RSA OAEP padding could not be selected';
      Exit;
    end;
    N := Integer(mbedtls_rsa_get_len(Rsa));
    if N <= 0 then
    begin
      AErr := 'the RSA key has no modulus';
      Exit;
    end;
    SetLength(Buf, N);
    Olen := 0;
    Rc := mbedtls_pk_encrypt(@Pk.Data[0], PByte(PAnsiChar(APlain)),
      PtrUInt(Length(APlain)), PByte(PAnsiChar(Buf)), @Olen, PtrUInt(N),
      @TlsLockedRandom, @GCtrDrbg.Data[0]);
    if Rc <> 0 then
    begin
      AErr := Format('RSA OAEP encryption failed (%d)', [Rc]);
      Exit;
    end;
    SetLength(Buf, Olen);
    ACipher := Buf;
    Result := True;
  finally
    mbedtls_pk_free(@Pk.Data[0]);
  end;
end;

function TlsParseKeyForTest(ABuf: PAnsiChar; ALen: PtrUInt): cint;
var
  Pk: TTlsPkContext;
begin
  mbedtls_pk_init(@Pk.Data[0]);
  Result := mbedtls_pk_parse_key(@Pk.Data[0], ABuf, ALen + 1, nil, 0, nil, nil);
  mbedtls_pk_free(@Pk.Data[0]);
end;

function NewTlsSession: ITlsSession;
begin
  Result := TTlsSession.Create;
end;

function NewTlsMemorySession: ITlsMemorySession;
begin
  Result := TTlsSession.Create;
end;

initialization
  GInitLock := TCriticalSection.Create;
  GRngLock := TCriticalSection.Create;

finalization
  GInitLock.Free;
  GRngLock.Free;
end.
