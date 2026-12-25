unit Arm.Compare;

// Runs the built puy-arm, and qemu on the same guest program.

interface

uses
  Puy.Process,
  System.SysUtils;

const
  Emulator = 'dist/linux-x64/puy-arm';
  Programs = 'build/tests/';
  PuyFolder = 'build/puy-arm64';

function RunEmulator(const Args: TArray<string>): TProcessOutput;
function RunQemu(const Args: TArray<string>): TProcessOutput;
// The same exit code and the same bytes on standard output, on both
procedure CheckSame(const Args: TArray<string>);

implementation

uses
  Puy.Testing,
  System.IOUtils;

procedure Need(const Path, Script: string);
begin
  if not TFile.Exists(Path) then
    raise Exception.Create(Path + ' is missing: run ' + Script);
end;

function RunEmulator(const Args: TArray<string>): TProcessOutput;
begin
  Need(Emulator, 'puy build');
  Result := TCommand.Create(Emulator).Args(Args).Output(False);
end;

function RunQemu(const Args: TArray<string>): TProcessOutput;
begin
  var All: TArray<string> := ['-cpu', 'cortex-a53'];
  All := All + Args;
  Result := TCommand.Create('qemu-aarch64-static').Env(
    'PUY_HOME',
    TPath.GetFullPath('build/qemu-home')
  ).Args(All).Output(False);
end;

procedure CheckSame(const Args: TArray<string>);
begin
  Need(Args[0], 'scripts/build-tests.sh');
  var Expected := RunQemu(Args);
  var Actual := RunEmulator(Args);
  Assert(Actual.Status.Code = Expected.Status.Code, Actual.StderrText);
  Assert(
    Length(Actual.Stdout) = Length(Expected.Stdout),
    Format('%d bytes instead of %d', [Length(Actual.Stdout), Length(Expected.Stdout)])
  );
  for var I := 0 to High(Expected.Stdout) do
    if Actual.Stdout[I] <> Expected.Stdout[I] then
      raise Exception.Create(Format('%s: byte %d differs', [Args[0], I]));
end;

end.
