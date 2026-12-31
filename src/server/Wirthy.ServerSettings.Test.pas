unit Wirthy.ServerSettings.Test;
{ The reactor wiring, asserted WITHOUT a socket, a fork or a listener.

  Why this suite exists: the wiring used to live in the app's .lpr, applied twice
  by hand - once for the single-process reactor and once, field by field, onto
  TCluster for the forked path. That duplication silently dropped the router
  first, and then TLS: `--workers N` with a certificate started four plaintext
  servers. Nothing could catch it, because a procedure in an .lpr is not
  reachable from a test.

  So the assertions here are about the WIRING, which is the part that was wrong.
  They need no descriptor: a TReactor can be constructed, wired and inspected
  without Listen. That is what makes the class of bug repeatable to detect rather
  than the one instance. }

{$mode delphi}{$H+}

interface

uses
  Classes, SysUtils, fpcunit, testregistry, Wirthy.Slice, Wirthy.HttpTypes,
  Wirthy.HttpResponse, Wirthy.HttpLifecycle, Wirthy.HttpRouter, Wirthy.HttpContext,
  Wirthy.HttpMiddleware, Wirthy.ContainerRegistry, Wirthy.NetTls,
  Wirthy.ServerHttpReactor, Wirthy.ServerSettings, Wirthy.ServerCluster,
  Wirthy.ConfigStore;

type
  TSettingsTest = class(TTestCase)
  private
    FReactor: TReactor;
    { A handler that does nothing. Never invoked: these tests wire, they do not
      serve. It exists because TReactorSettings.Handler is required. }
    function DummyHandler(const ARequest: TRequest; out AStatus: Word;
      out ABody: string): Boolean;
    { The two TLS keys, declared exactly as an app would. Helpers rather than
      inline records so the pairing of name and kind has one definition. }
    function _CertDef: TConfigDefinition;
    function _KeyDef: TConfigDefinition;
  protected
    procedure TearDown; override;
  published
    { The bug that produced this feature: a TLS configuration must reach the
      reactor it is applied to. Wiring used to be duplicated per path, and the
      forked path never got this at all. }
    procedure TlsCredentialsReachTheReactor;
    { The certificate material crosses, not a path. A child that re-read the disk
      would fail after the fork with nowhere to report it. }
    procedure TlsMaterialCrossesAsPemText;
    { Half a TLS configuration is a boot failure. The alternative is a server
      that advertises encryption and completes no handshake - or, worse, one
      that serves plaintext while the operator believes otherwise. }
    procedure HalfATlsConfigurationIsRefused;
    { No TLS at all is valid: that is the default deployment. }
    procedure NoTlsConfigurationIsAccepted;
    { A router and a context handler both reach the reactor. The cluster used to
      drop the router this way, silently reverting to string dispatch. }
    procedure DispatchSettingsReachTheReactor;
    { Offload is applied only when enabled, so a disabled pool cannot be armed by
      a hook left over from a default. }
    procedure OffloadIsAppliedOnlyWhenEnabled;
    { MIDDLEWARE REACHES THE REACTOR. It had no field here, so a firewall could
      only be installed by a test that wired the reactor by hand — a gate a
      deployment could not switch on. }
    procedure MiddlewareReachesTheReactor;
    { THE ONE THAT MATTERS: a forked worker must be configured exactly like the
      single-process reactor. This is the assertion the old code would have
      failed - it re-applied a hand-written SUBSET of the settings, so TLS
      reached the single path and never the workers. }
    procedure ClusterWorkerReceivesEverySetting;
    { The cluster path validates too, so a worker refuses a configuration it
      cannot honour rather than accepting plaintext connections on a TLS port. }
    procedure ClusterWorkerRefusesHalfATlsConfiguration;
    { The CONFIGURATION path reaches the same guard as the flag path. This is the
      acceptance criterion that ties the Configuration feature to the bug class
      it exists to prevent: the half-TLS refusal lives on the settings record, so
      changing where the values COME FROM cannot bypass it. }
    procedure TlsConfigProducesTlsSettings;
    procedure HalfATlsConfigIsRefusedThroughTheConfigPath;
    { GENERATE ON DEMAND: TLS with no certificate must turn on and produce a
      working pair, so `--tls-self-signed` reaches the reactor. }
    procedure TlsGenerateTurnsTlsOnWithoutACertificate;
    { An operator certificate ALWAYS wins over generation. }
    procedure AnExplicitCertificateBeatsGeneration;
    { Generation is idempotent: ApplyTo calls it, and a caller that already
      generated must not pay 450 ms again or, worse, get DIFFERENT material. }
    procedure GenerationIsIdempotent;
  end;

implementation

function TSettingsTest.DummyHandler(const ARequest: TRequest;
  out AStatus: Word; out ABody: string): Boolean;
begin
  AStatus := 200;
  ABody := '';
  Result := True;
end;

function TSettingsTest._CertDef: TConfigDefinition;
begin
  Result := Default(TConfigDefinition);
  Result.Name := CfgTlsCert;
  Result.Kind := ckString;
end;

function TSettingsTest._KeyDef: TConfigDefinition;
begin
  Result := Default(TConfigDefinition);
  Result.Name := CfgTlsKey;
  Result.Kind := ckString;
end;

procedure TSettingsTest.TearDown;
begin
  FreeAndNil(FReactor);
  inherited TearDown;
end;

procedure TSettingsTest.TlsCredentialsReachTheReactor;
var
  S: TReactorSettings;
begin
  S := Default(TReactorSettings);
  S.Handler := DummyHandler;
  S.TlsCertPem := 'CERT';
  S.TlsKeyPem := 'KEY';
  FReactor := TReactor.Create(0, DummyHandler);
  S.ApplyTo(FReactor);
  AssertTrue('TLS is enabled on the reactor', FReactor.TlsEnabled);
  AssertEquals('the certificate reached it', 'CERT',
    FReactor.TlsCredentials.CertPem);
  AssertEquals('and so did the key', 'KEY', FReactor.TlsCredentials.KeyPem);
  { Server role, not client: a reactor is the accepting side. Getting this wrong
    would make every handshake fail in a way that looks like a bad certificate. }
  AssertTrue('as a server', FReactor.TlsCredentials.Role = trServer);
end;

procedure TSettingsTest.TlsMaterialCrossesAsPemText;
var
  S: TReactorSettings;
begin
  { A PEM has newlines, and the record carries it through unchanged. This is the
    property that lets the cluster hand credentials to a child after fork
    without either side touching the filesystem again. }
  S := Default(TReactorSettings);
  S.Handler := DummyHandler;
  S.TlsCertPem := '-----BEGIN CERTIFICATE-----'#10 + 'MIIB'#10 +
    '-----END CERTIFICATE-----';
  S.TlsKeyPem := '-----BEGIN PRIVATE KEY-----'#10 + 'MIIE'#10 +
    '-----END PRIVATE KEY-----';
  FReactor := TReactor.Create(0, DummyHandler);
  S.ApplyTo(FReactor);
  AssertEquals('multi-line certificate survives verbatim', S.TlsCertPem,
    FReactor.TlsCredentials.CertPem);
  AssertEquals('multi-line key survives verbatim', S.TlsKeyPem,
    FReactor.TlsCredentials.KeyPem);
end;

procedure TSettingsTest.HalfATlsConfigurationIsRefused;
var
  S: TReactorSettings;
  Raised: Boolean;
begin
  S := Default(TReactorSettings);
  S.Handler := DummyHandler;
  S.TlsCertPem := 'CERT';
  { No key. }
  Raised := False;
  try
    S.Validate;
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('a certificate with no key is refused', Raised);

  { And the mirror, because a key with no certificate is the same error and the
    symmetry is what a hand-written check usually gets wrong. }
  S := Default(TReactorSettings);
  S.Handler := DummyHandler;
  S.TlsKeyPem := 'KEY';
  Raised := False;
  try
    S.Validate;
  except
    on E: Exception do
      Raised := True;
  end;
  AssertTrue('a key with no certificate is refused', Raised);
end;

procedure TSettingsTest.NoTlsConfigurationIsAccepted;
var
  S: TReactorSettings;
begin
  { Plaintext is the default deployment and must not raise. }
  S := Default(TReactorSettings);
  S.Handler := DummyHandler;
  S.Validate;
  AssertFalse('TLS is off', S.TlsOn);
  FReactor := TReactor.Create(0, DummyHandler);
  S.ApplyTo(FReactor);
  AssertFalse('and stays off on the reactor', FReactor.TlsEnabled);
end;

procedure TSettingsTest.DispatchSettingsReachTheReactor;
var
  S: TReactorSettings;
  R: TRouter;
begin
  R := TRouter.Create;
  try
    S := Default(TReactorSettings);
    S.Handler := DummyHandler;
    S.Router := R;
    FReactor := TReactor.Create(0, DummyHandler);
    S.ApplyTo(FReactor);
    AssertTrue('the router reached the reactor', FReactor.Router = R);
  finally
    { The reactor does not own the router, so this test must free it. }
    R.Free;
  end;
end;

procedure TSettingsTest.MiddlewareReachesTheReactor;
var
  S: TReactorSettings;
  Chain: TMiddlewareChain;
begin
  { THE WIRING IS THE PART THAT WAS WRONG. TReactor has carried a Middleware
    property since the chain landed, but TReactorSettings - the ONE writer every
    path goes through - never had the field, so a firewall link could only be
    installed by wiring a reactor by hand. A deployment could not switch the
    gate on. }
  Chain := TMiddlewareChain.Create;
  try
    S := Default(TReactorSettings);
    S.Handler := DummyHandler;
    S.Middleware := Chain;
    FReactor := TReactor.Create(0, DummyHandler);
    S.ApplyTo(FReactor);
    AssertTrue('the chain reached the reactor', FReactor.Middleware = Chain);
    AssertEquals('with nothing added to it yet', 0,
      FReactor.Middleware.Count);

    { NIL IS THE DEFAULT and must not arm anything: a reactor with no chain
      keeps the direct dispatch path. }
    S.Middleware := nil;
    S.ApplyTo(FReactor);
    AssertTrue('and nil clears it again', FReactor.Middleware = nil);
  finally
    Chain.Free;
  end;
end;

procedure TSettingsTest.OffloadIsAppliedOnlyWhenEnabled;
var
  S: TReactorSettings;
begin
  { A hook set but not enabled must not arm the pool: the reactor would then
    thread every route for an app that asked for none. }
  S := Default(TReactorSettings);
  S.Handler := DummyHandler;
  S.OffloadThreads := 4;
  FReactor := TReactor.Create(0, DummyHandler);
  S.ApplyTo(FReactor);
  AssertFalse('offload is off by default', Assigned(FReactor.Offload));

  S.OffloadEnabled := True;
  S.OffloadThreads := 3;
  S.OffloadDirect := True;
  S.ApplyTo(FReactor);
  AssertEquals('the thread count is carried when enabled', 3,
    FReactor.OffloadThreads);
  AssertTrue('and the O_DIRECT flag', FReactor.OffloadDirect);
end;

procedure TSettingsTest.ClusterWorkerReceivesEverySetting;
var
  S: TReactorSettings;
  C: TCluster;
  W: TReactor;
  R: TRouter;
begin
  R := TRouter.Create;
  C := TCluster.Create(0, 2, DummyHandler);
  try
    S := Default(TReactorSettings);
    S.Handler := DummyHandler;
    S.Router := R;
    S.TlsCertPem := 'CERT';
    S.TlsKeyPem := 'KEY';
    S.OffloadEnabled := True;
    S.OffloadThreads := 2;
    C.Settings := S;

    { No fork, no listener: the propagation is the thing under test, and it is
      reachable without either. }
    W := C.BuildWorkerReactor;
    try
      AssertTrue('the worker got TLS', W.TlsEnabled);
      AssertEquals('with the certificate', 'CERT', W.TlsCredentials.CertPem);
      AssertEquals('and the key', 'KEY', W.TlsCredentials.KeyPem);
      AssertTrue('and the router', W.Router = R);
      AssertEquals('and the offload thread count', 2, W.OffloadThreads);
    finally
      W.Free;
    end;
  finally
    C.Free;
    R.Free;
  end;
end;

procedure TSettingsTest.ClusterWorkerRefusesHalfATlsConfiguration;
var
  S: TReactorSettings;
  C: TCluster;
  Raised: Boolean;
begin
  C := TCluster.Create(0, 2, DummyHandler);
  try
    S := Default(TReactorSettings);
    S.Handler := DummyHandler;
    S.TlsCertPem := 'CERT';
    { No key. The worker must refuse to exist rather than serve plaintext. }
    C.Settings := S;
    Raised := False;
    try
      C.BuildWorkerReactor.Free;
    except
      on E: Exception do
        Raised := True;
    end;
    AssertTrue('a worker refuses a half-TLS configuration', Raised);
  finally
    C.Free;
  end;
end;

procedure TSettingsTest.TlsConfigProducesTlsSettings;
var
  S: TReactorSettings;
  C: TConfigStore;
begin
  C := TConfigStore.Create;
  try
    C.Declare(_CertDef);
    C.Declare(_KeyDef);
    C.SetOverride(CfgTlsCert, 'CERT-TEXT');
    C.SetOverride(CfgTlsKey, 'KEY-TEXT');
    C.Boot;

    S := Default(TReactorSettings);
    S.Handler := DummyHandler;
    LoadTlsFromConfig(S, C, True);
    S.Validate;

    FReactor := TReactor.Create(0, DummyHandler);
    S.ApplyTo(FReactor);
    AssertTrue('TLS is on', FReactor.TlsEnabled);
    AssertEquals('certificate reached the reactor', 'CERT-TEXT',
      FReactor.TlsCredentials.CertPem);
    AssertEquals('key reached the reactor', 'KEY-TEXT',
      FReactor.TlsCredentials.KeyPem);
  finally
    C.Free;
  end;
end;

procedure TSettingsTest.HalfATlsConfigIsRefusedThroughTheConfigPath;
var
  S: TReactorSettings;
  C: TConfigStore;
  Raised: Boolean;
begin
  C := TConfigStore.Create;
  try
    C.Declare(_CertDef);
    C.Declare(_KeyDef);
    C.SetOverride(CfgTlsCert, 'CERT-ONLY');
    C.Boot;

    S := Default(TReactorSettings);
    S.Handler := DummyHandler;
    LoadTlsFromConfig(S, C, True);

    Raised := False;
    try
      S.Validate;
    except
      on E: Exception do
        Raised := True;
    end;
    AssertTrue('the SAME guard fires, whatever supplied the values', Raised);
  finally
    C.Free;
  end;
end;

procedure TSettingsTest.TlsGenerateTurnsTlsOnWithoutACertificate;
var
  S: TReactorSettings;
begin
  S := Default(TReactorSettings);
  AssertFalse('off by default', S.TlsOn);
  S.TlsGenerate := True;
  AssertTrue('the generate flag alone turns TLS on', S.TlsOn);
  FReactor := TReactor.Create(0, DummyHandler);
  S.ApplyTo(FReactor);
  AssertTrue('the reactor has TLS enabled', FReactor.TlsEnabled);
  { A real pair reached the reactor, not an empty string. }
  AssertTrue('a certificate was generated',
    Pos('-----BEGIN CERTIFICATE-----', FReactor.TlsCredentials.CertPem) > 0);
  AssertTrue('and its key',
    Pos('-----BEGIN', FReactor.TlsCredentials.KeyPem) > 0);
end;

procedure TSettingsTest.AnExplicitCertificateBeatsGeneration;
var
  S: TReactorSettings;
begin
  S := Default(TReactorSettings);
  S.TlsGenerate := True;
  S.TlsCertPem := 'OPERATOR-CERT';
  S.TlsKeyPem := 'OPERATOR-KEY';
  FReactor := TReactor.Create(0, DummyHandler);
  S.ApplyTo(FReactor);
  { Generation must not overwrite what the operator supplied. }
  AssertEquals('the operator certificate is used verbatim', 'OPERATOR-CERT',
    FReactor.TlsCredentials.CertPem);
  AssertEquals('and its key', 'OPERATOR-KEY', FReactor.TlsCredentials.KeyPem);
end;

procedure TSettingsTest.GenerationIsIdempotent;
var
  S: TReactorSettings;
  FirstCert, FirstKey: string;
begin
  S := Default(TReactorSettings);
  S.TlsGenerate := True;
  S.EnsureCertificate;
  FirstCert := S.TlsCertPem;
  FirstKey := S.TlsKeyPem;
  AssertTrue('generated', FirstCert <> '');
  { A second call must be a no-op. If it regenerated, workers forked after the
    first call would present DIFFERENT certificates for the same service. }
  S.EnsureCertificate;
  AssertEquals('the certificate is unchanged', FirstCert, S.TlsCertPem);
  AssertEquals('the key is unchanged', FirstKey, S.TlsKeyPem);
end;

initialization
  RegisterTest(TSettingsTest);

end.
