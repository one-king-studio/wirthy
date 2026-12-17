program probe_srv;
{$mode delphi}{$H+}
uses cthreads, SysUtils, Classes, Wirthy.NetTls, Wirthy.HttpTypes, Wirthy.ServerHttpReactor;
type
  TH = class
    function Handle(const ARequest: TRequest; out AStatus: Word; out ABody: string): Boolean;
  end;
function TH.Handle(const ARequest: TRequest; out AStatus: Word; out ABody: string): Boolean;
begin AStatus := 200; ABody := 'ok'#10; Result := True; end;
var H: TH; R: TReactor; Cred: TTlsCredentials; FS: TFileStream; S: string;
  CertPem, KeyPem: string;
begin
  H := TH.Create;
  R := TReactor.Create(StrToInt(ParamStr(1)), H.Handle);
  if ParamCount >= 2 then R.HandshakeTimeoutMs_ := StrToInt(ParamStr(2));
  FS := TFileStream.Create(ParamStr(3), fmOpenRead); SetLength(CertPem, FS.Size);
  FS.ReadBuffer(CertPem[1], FS.Size); FS.Free;
  FS := TFileStream.Create(ParamStr(4), fmOpenRead); SetLength(KeyPem, FS.Size);
  FS.ReadBuffer(KeyPem[1], FS.Size); FS.Free;
  Cred := Default(TTlsCredentials); Cred.Role := trServer;
  Cred.CertPem := CertPem; Cred.KeyPem := KeyPem;
  R.TlsCredentials := Cred; R.TlsEnabled := True;
  if not R.Listen then begin WriteLn(StdErr,'listen failed'); Halt(1); end;
  WriteLn('PORT=', R.BoundPort, ' deadline=', R.HandshakeTimeoutMs_); Flush(Output);
  R.Run;
end.
