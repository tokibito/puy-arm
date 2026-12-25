program PuyArm;

// The command line of puy-arm: puy-arm [--stats] <program> [args...]

uses
  Arm.Cpu,
  Arm.Elf,
  Arm.Memory,
  Arm.Process,
  Puy.OS,
  System.Diagnostics,
  System.IOUtils,
  System.SysUtils;

const
  Usage = 'usage: puy-arm [--stats] <arm64 program> [arguments...]';

function IsProgram(const Path: string): Boolean;
begin
  if not TFile.Exists(Path) then
    Exit(False);
  var Bytes: TBytes := nil;
  SetLength(Bytes, 20);
  try
    var Stream := TFile.OpenRead(Path);
    var Count := Stream.Read(Bytes, 0, 20);
    Stream.Close;
    Result := IsArm64Elf(Bytes, Count);
  except
    on Exception do
      Result := False;
  end;
end;

// The program: a path, or a name that PATH has as an arm64 executable (it may have others of the
// same name for this computer)
function FindProgram(const Name: string): string;
begin
  if Name.Contains('/') then
    Exit(Name);
  for var Dir in GetEnvironmentVariable('PATH').Split([':']) do
    if (Dir <> '') and IsProgram(TPath.Combine(Dir, Name)) then
      Exit(TPath.Combine(Dir, Name));
  Result := '';
end;

begin
  var First := 1;
  var Stats := False;
  if (ParamCount >= 1) and (ParamStr(1) = '--stats') then
  begin
    Stats := True;
    First := 2;
  end;
  if (ParamCount < First) or ParamStr(First).StartsWith('-') then
  begin
    WriteLn(ErrOutput, Usage);
    Halt(2);
  end;
  var Name := ParamStr(First);
  var Path := FindProgram(Name);
  if Path = '' then
  begin
    WriteLn(ErrOutput, 'puy-arm: no arm64 executable named ', Name, ' in PATH');
    Halt(127);
  end;
  var Args: TArray<string> := nil;
  for var I := First to ParamCount do
    Args := Args + [ParamStr(I)];

  // The guest writes only to the working directory and to this one (DECISIONS.md D-05)
  var Temporary := TPath.Combine(TPath.GetTempPath, 'puy-arm-' + IntToStr(GetCurrentUser.UserId));
  var Environment: TArray<string> := nil;
  for var V in GetEnvironmentVariables do
    if (V.Name <> 'PUY_HOME') and (V.Name <> 'TMPDIR') then
      Environment := Environment + [V.Name + '=' + V.Value];
  Environment := Environment + ['PUY_HOME=' + Temporary + '/home', 'TMPDIR=' + Temporary];

  var Watch := TStopwatch.StartNew;
  var Code := 0;
  var Process: TGuestProcess := nil;
  try
    TDirectory.CreateDirectory(Temporary);
    Process := TGuestProcess.Create(
      Path,
      Args,
      Environment,
      [TDirectory.GetCurrentDirectory, Temporary]
    );
    Code := Process.Run;
  except
    on E: Exception do
    begin
      if Process = nil then
        WriteLn(ErrOutput, 'puy-arm: ', E.Message)
      else
        WriteLn(ErrOutput, 'puy-arm: ', Process.Location, ': ', E.Message);
      Code := 125;
    end;
  end;
  if Stats and (Process <> nil) then
  begin
    var Milliseconds := Watch.ElapsedMilliseconds + 1;
    WriteLn(
      ErrOutput,
      Format(
        'puy-arm: %d instructions, %d ms, %.2f million/s, %d system calls, %d pages',
        [
          Process.Instructions,
          Milliseconds,
          Process.Instructions / Milliseconds / 1000,
          Length(Process.UsedCalls),
          Process.Memory.TouchedPages
        ]
      )
    );
  end;
  Halt(Code);
end.
