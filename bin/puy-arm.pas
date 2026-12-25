program PuyArm;

// The command line of puy-arm: puy-arm [--stats] <program> [args...]

uses
  Arm.Cpu,
  Arm.Elf,
  Arm.Files,
  Arm.Machine,
  Arm.Memory,
  Arm.Process,
  Puy.Net.HttpClient,
  Puy.OS,
  Puy.Platform,
  Puy.Zstd,
  System.Diagnostics,
  System.IOUtils,
  System.SysUtils;

const
  Usage = 'usage: puy-arm [--stats] <arm64 program> [arguments...]'#10 +
      '       puy-arm [--stats] --kernel <image>';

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

var
  Files: TGuestFiles;
  Path: string;
  Args: TArray<string>;
  Environment: TArray<string>;
  Stats: Boolean;

// In the browser there are no files and no environment. The arguments are the URL of the arm64
// `puy`, compressed with Zstandard, and the source code to run.
procedure PrepareBrowser;
begin
  var Response := THTTPClient.Create.Get(ParamStr(1));
  if Response.StatusCode <> 200 then
    raise Exception.Create(Format('%s: status %d', [ParamStr(1), Response.StatusCode]));
  var Image: TBytes;
  ZstdDecompress(Response.ContentAsBytes, Image);
  var Memory := TMemoryFiles.Create('/work');
  Path := '/bin/puy';
  Memory.Add(Path, Image);
  Memory.Add('/work/main.pas', TEncoding.UTF8.GetBytes(ParamStr(2)));
  Memory.AddDirectory('/tmp');
  Files := Memory;
  Args := ['puy', 'run', 'main.pas'];
  Environment := ['PATH=/bin', 'HOME=/tmp', 'PUY_HOME=/tmp/home'];
  Stats := True;
end;

procedure PrepareNative;
begin
  var First := 1;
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
  Path := FindProgram(ParamStr(First));
  if Path = '' then
  begin
    WriteLn(ErrOutput, 'puy-arm: no arm64 executable named ', ParamStr(First), ' in PATH');
    Halt(127);
  end;
  for var I := First to ParamCount do
    Args := Args + [ParamStr(I)];

  // The guest writes only to the working directory and to this one (DECISIONS.md D-05)
  var Temporary := TPath.Combine(TPath.GetTempPath, 'puy-arm-' + IntToStr(GetCurrentUser.UserId));
  TDirectory.CreateDirectory(Temporary);
  Files := THostFiles.Create([TDirectory.GetCurrentDirectory, Temporary]);
  for var V in GetEnvironmentVariables do
    if (V.Name <> 'PUY_HOME') and (V.Name <> 'TMPDIR') then
      Environment := Environment + [V.Name + '=' + V.Value];
  Environment := Environment + ['PUY_HOME=' + Temporary + '/home', 'TMPDIR=' + Temporary];
end;

// A program that runs without an operating system
procedure RunKernel(const Image: string);
begin
  var Watch := TStopwatch.StartNew;
  var Machine := TMachine.Create(128 * 1024 * 1024);
  var Code := 0;
  try
    Machine.LoadKernel(TFile.ReadAllBytes(Image));
    Machine.Run;
  except
    on E: Exception do
    begin
      WriteLn(ErrOutput, 'puy-arm: ', Machine.Location, ': ', E.Message);
      Code := 125;
    end;
  end;
  if ParamStr(1) = '--stats' then
  begin
    var Milliseconds := Watch.ElapsedMilliseconds + 1;
    WriteLn(
      ErrOutput,
      Format(
        'puy-arm: %d instructions, %d ms, %.2f million/s, %d pages',
        [
          Machine.Cpu.Instructions,
          Milliseconds,
          Machine.Cpu.Instructions / Milliseconds / 1000,
          Machine.Memory.TouchedPages
        ]
      )
    );
    WriteLn(
      ErrOutput,
      Format(
        'puy-arm: TLB misses: %d loads, %d stores, %d instructions',
        [Machine.Memory.Misses[0], Machine.Memory.Misses[1], Machine.Memory.Misses[2]]
      )
    );
  end;
  Halt(Code);
end;

begin
  if (ParamCount >= 2) and (ParamStr(ParamCount - 1) = '--kernel') then
    RunKernel(ParamStr(ParamCount));
  var Watch := TStopwatch.StartNew;
  var Code := 0;
  var Process: TGuestProcess := nil;
  try
    if TCapabilities.Has(TCapability.FileSystem) then
      PrepareNative
    else
      PrepareBrowser;
    Process := TGuestProcess.Create(Files, Path, Args, Environment);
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
  if Stats and (Process <> nil) then
    WriteLn(
      ErrOutput,
      Format(
        'puy-arm: TLB misses: %d loads, %d stores, %d instructions',
        [Process.Memory.Misses[0], Process.Memory.Misses[1], Process.Memory.Misses[2]]
      )
    );
  Halt(Code);
end.
