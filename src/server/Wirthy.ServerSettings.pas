unit Wirthy.ServerSettings;
{ The reactor wiring an app hands over, in ONE place.

  Why this exists. The same settings were applied twice: once by the app's
  WireReactor for the single-process path, and once field by field onto TCluster
  for the forked path. Two copies of one truth drift, and they did - twice. The
  router was dropped first, then TLS: `--workers N` with a certificate started
  four PLAINTEXT servers and printed "listening" with no hint that the encryption
  it was configured with was absent. A server that advertises TLS and serves
  plaintext is worse than one without TLS.

  Two things make the class of bug unrepeatable rather than the instance:

  1. ApplyTo is the ONLY writer of a reactor's settings, and both paths call it -
     the single-process reactor directly, the cluster's per-worker reactor through
     TCluster.Configure, which is invoked in the child after the fork.
  2. It is a record with a name, so a test can build one and assert the wiring
     without forking, listening, or spawning anything. A procedure living in the
     app's .lpr cannot be tested at all, which is why the drift went unnoticed.

  NOT configuration, deliberately: this is reactor wiring, and every field must
  cross a fork. The Configuration feature sources these VALUES from env/files
  later; it does not replace this record. Keep the boundary - otherwise this
  grows into a config library with a fork-shaped API. }

{$mode delphi}{$H+}

interface

uses
  SysUtils, Wirthy.HttpTypes, Wirthy.HttpResponse, Wirthy.HttpLifecycle,
  Wirthy.HttpRouter, Wirthy.HttpContext, Wirthy.HttpMiddleware,
  Wirthy.ContainerRegistry, Wirthy.NetTls, Wirthy.NetTlsCert, Wirthy.NetProtocol,
  Wirthy.ServerHttpReactor, Wirthy.ConfigStore;

type
  { Everything an app sets on a reactor. Defaults are the do-nothing defaults, so
    a caller fills in only what it uses. }
  TReactorSettings = record
    { The plain handler. Required: it is what answers a request nothing else
      claims. }
    Handler: TRequestHandler;
    FileHook: TFileHook;
    ResponseHandler: TResponseHandler;
    ContextHandler: TContextHandler;
    Router: TRouter;
    Container: TServiceContainer;
    OnStage: TStageObserver;
    { MIDDLEWARE AROUND THE HANDLER. Nil leaves the direct dispatch path
      untouched. This field exists because the firewall's link had NO WAY to
      reach a real request: TReactor has had a `Middleware` property since the
      chain landed, but the settings record - the ONE writer every path
      (single process, forked worker) goes through - never carried it, so a
      firewall could only be installed by a test that wired the reactor by
      hand. A deployment needs it here, beside Router, or the gate is not on. }
    Middleware: TMiddlewareChain;
    { Drive connections through an IConnectionProtocol instead of the reactor's
      built-in byte path.

      THIS IS OPT-IN AND THE REASON MATTERS. The built-in path is the fast one:
      it reuses reactor state and allocates nothing per connection. Setting a
      factory gives every connection its own THttpProtocol with its own arena,
      which is what makes a protocol UPGRADE (WebSocket) possible at all - the
      reactor can only swap protocols that it is driving. So a WebSocket endpoint
      costs the whole server the protocol path, and that trade belongs to the
      operator, not to a default. }
    ProtocolFactory: TProtocolFactory;
    { Drive outbound calls without blocking. Nil means the app makes none and
      pays one Assigned test per request. Carried here for the same reason
      ProtocolFactory is: both paths must apply it, and a setting the cluster
      path drops is a setting that silently differs between --workers 1 and N. }
    Outbound: TOutboundHook;
    Offload: TOffloadHook;
    OffloadEnabled: Boolean;
    OffloadThreads: Integer;
    OffloadDirect: Boolean;
    { TLS, as PEM TEXT rather than paths. The app reads the files (raising if it
      cannot, before any reactor exists); what crosses the fork is the material
      itself, so a child never re-reads the disk. }
    TlsCertPem: string;
    TlsKeyPem: string;
    { Turn TLS on with a GENERATED self-signed certificate. No effect when both
      PEMs are present: an operator certificate always wins. }
    TlsGenerate: Boolean;
    { True when TLS should be enabled: a real pair, or asked to generate one. }
    function TlsOn: Boolean;
    { Mint a self-signed pair when TLS is on and no certificate was supplied.

      CALL THIS BEFORE A FORK, never in a child. A 2048-bit generation costs ~450 ms
      and produces DIFFERENT material every time, so generating per worker would
      mean N workers each presenting a different certificate for the same service -
      a load balancer or a client that pinned one would fail on every other
      request, intermittently. Generating in the parent gives every worker the same
      pair, and pays the cost once. }
    procedure EnsureCertificate;
    { Refuse a configuration that cannot serve the traffic it advertises.

      Half a certificate is the dangerous case: enabling TLS with no key would
      start a server that completes no handshake, and enabling nothing while the
      operator believes they enabled TLS is worse still. Both are boot failures,
      not warnings - a server must not start unable to do what it was told. }
    procedure Validate;
    { Write these settings onto a reactor. The only writer, for every path. }
    procedure ApplyTo(AReactor: TReactor);
  end;

  { The reactor-shaped hook TCluster calls per worker, after the fork. }
procedure ApplySettings(AReactor: TReactor; const ASettings: TReactorSettings);

{ The configuration keys this unit reads, in ONE place so a declaration and its
  consumer cannot drift. The STORE knows nothing of these - it resolves strings
  by key - so the names live here, above it, which is what the one-way rule
  requires.
  ponytail: only TLS is ported so far, because TLS is the setting whose silent
  absence caused a shipped bug. The remaining reactor fields keep their flags
  until Server_Kernel owns boot. }
const
  CfgTlsCert = 'tls.cert-pem';
  CfgTlsKey  = 'tls.key-pem';
  { Any non-empty value asks for a generated certificate. A boolean key would be
    more natural, but the store's declaration helpers in the app are strings and
    integers, and adding a third kind for one flag is not worth it. }
  CfgTlsSelfSigned = 'tls.self-signed';

{ Fill the TLS half of ASettings from AStore. Declares nothing: the caller
  declares the keys, so a deployment that does not use TLS never has to supply
  them. Absent keys simply leave TLS off, and HALF a configuration is caught by
  Validate exactly as it is for flags - which is the point: the guard is on the
  settings record, so it cannot be bypassed by changing where the values came
  from. }
procedure LoadTlsFromConfig(var ASettings: TReactorSettings;
  AStore: TConfigStore; AWithTls: Boolean);

implementation

function TReactorSettings.TlsOn: Boolean;
begin
  Result := ((TlsCertPem <> '') and (TlsKeyPem <> '')) or TlsGenerate;
end;

procedure TReactorSettings.EnsureCertificate;
var
  Pair: TSelfSignedCert;
  Err: string;
begin
  { Already complete, or TLS is off: nothing to do. }
  if (TlsCertPem <> '') or (not TlsGenerate) then
    Exit;
  if not GenerateLocalhostCert(Pair, Err) then
    raise Exception.Create(
      'ServerSettings: could not generate a self-signed certificate: ' + Err);
  TlsCertPem := Pair.CertPem;
  TlsKeyPem := Pair.KeyPem;
end;

procedure TReactorSettings.Validate;
begin
  { Accepted: neither half, meaning no TLS. Refused: exactly one half. }
  if (TlsCertPem = '') <> (TlsKeyPem = '') then
    raise Exception.Create(
      'ServerSettings: TLS needs BOTH a certificate and a key; only one was ' +
      'supplied. Refusing to start, because the alternative is a server that ' +
      'advertises TLS and either serves plaintext or completes no handshake.');
end;

procedure TReactorSettings.ApplyTo(AReactor: TReactor);
var
  Cred: TTlsCredentials;
begin
  if AReactor = nil then
    Exit;
  Validate;
  AReactor.FileHook := FileHook;
  AReactor.ResponseHandler := ResponseHandler;
  AReactor.ContextHandler := ContextHandler;
  AReactor.Router := Router;
  AReactor.Middleware := Middleware;
  AReactor.Container := Container;
  AReactor.OnStage := OnStage;
  { Only when assigned: nil keeps the built-in byte path, which is the fast one. }
  AReactor.ProtocolFactory := ProtocolFactory;
  AReactor.Outbound := Outbound;
  if OffloadEnabled then
  begin
    AReactor.Offload := Offload;
    AReactor.OffloadThreads := OffloadThreads;
    AReactor.OffloadDirect := OffloadDirect;
  end;
  { Only when BOTH halves are present: Validate has already refused the mixed
    case, so reaching here with one half is impossible. }
  if TlsOn then
  begin
    { ApplyTo may be reached without EnsureCertificate having run - the single
      process path and the tests both do - so the generation happens here too. It
      is idempotent: a second call sees the PEMs it wrote and returns. }
    EnsureCertificate;
    Cred := Default(TTlsCredentials);
    Cred.Role := trServer;
    Cred.CertPem := TlsCertPem;
    Cred.KeyPem := TlsKeyPem;
    AReactor.TlsCredentials := Cred;
    AReactor.TlsEnabled := True;
  end;
end;

procedure ApplySettings(AReactor: TReactor; const ASettings: TReactorSettings);
begin
  ASettings.ApplyTo(AReactor);
end;

procedure LoadTlsFromConfig(var ASettings: TReactorSettings;
  AStore: TConfigStore; AWithTls: Boolean);
begin
  if not AWithTls then
    Exit;
  ASettings.TlsCertPem := AStore.AsString(CfgTlsCert);
  ASettings.TlsKeyPem := AStore.AsString(CfgTlsKey);
  { GUARDED, because an undeclared key is a hard error in the store - and it is
    right that it is. A deployment that predates this flag, or a test that declares
    only the two PEM keys, must not fail merely because a newer key exists; the
    question "was it declared" is the caller's to answer. }
  if AStore.IsDeclared(CfgTlsSelfSigned) then
    ASettings.TlsGenerate := AStore.AsString(CfgTlsSelfSigned) <> '';
end;

end.
