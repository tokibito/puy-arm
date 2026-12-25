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
  CheckProgram('hello');
end;

[Test]
procedure CalculationsAndStrings;
begin
  CheckProgram('calc');
end;

[Test]
procedure CompileError;
begin
  CheckProgram('broken');
end;

[Test]
procedure Primes;
begin
  CheckProgram('samples/primes');
end;

[Test]
procedure FloatingPoint;
begin
  CheckProgram('samples/floats');
end;

[Test]
procedure ClassesAndCollections;
begin
  CheckProgram('samples/classes');
end;

[Test]
procedure Texts;
begin
  CheckProgram('samples/texts');
end;

[Test]
procedure StandardInputAndExitCode;
begin
  CheckProgram('samples/input');
end;

[Test]
procedure UncaughtException;
begin
  CheckProgram('samples/failure');
end;

[Test]
procedure Arrays;
begin
  CheckProgram('samples/life');
end;

end.
