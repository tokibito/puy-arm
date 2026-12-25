unit Arm.Puy_test;

// The official arm64 Linux release of Puy compiles and runs programs.

interface

implementation

uses
  Arm.Compare,
  Puy.Process,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

[Test]
procedure RunsHello;
begin
  for var I := 1 to 3 do
  begin
    // As in the goal: the name is found in PATH
    var Output := TCommand.Create(Emulator).Env(
      'PATH',
      TPath.GetFullPath(PuyFolder) + ':' + GetEnvironmentVariable('PATH')
    ).Args(['puy', 'run', 'tests/programs/hello.pas']).Output(False);
    Assert(Output.Status.Code = 0, Output.StderrText);
    Assert(Output.StdoutText = 'Hello'#10);
    Assert(Output.StderrText = '');
  end;
  CheckSame([PuyFolder + '/puy', 'run', 'tests/programs/hello.pas']);
end;

[Test]
procedure RunsCalculationsAndStrings;
begin
  CheckSame([PuyFolder + '/puy', 'run', 'tests/programs/calc.pas']);
end;

[Test]
procedure ReportsACompileError;
begin
  CheckSame([PuyFolder + '/puy', 'run', 'tests/programs/broken.pas']);
end;

end.
