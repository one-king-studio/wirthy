unit Wirthy.Version;
{ The project identity: the one place a version string lives.

  The server's `--version`, the startup banner and the tests all read it from
  here, so a release is a one-line edit and nothing can drift. }

{$mode delphi}{$H+}

interface

const
  { Semantic version. Bump on release; CHANGELOG.md carries the why. }
  WirthyVersion = '0.1.0';
  { The name the framework answers to, on the wire and in docs. }
  WirthyName = 'wirthy';

{ "wirthy 0.1.0" — the string a `--version` flag prints. }
function VersionBanner: string;

implementation

uses
  SysUtils;

function VersionBanner: string;
begin
  Result := WirthyName + ' ' + WirthyVersion;
end;

end.
