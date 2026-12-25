unit Arm.Programs_test;

// Static programs from gcc, and what puy-arm refuses.

interface

implementation

uses
  Arm.Compare,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

[Test]
procedure HelloFromC;
begin
  CheckSame([Programs + 'hello', 'a', 'b c']);
end;

[Test]
procedure ControlFlowArithmeticAndMemory;
begin
  CheckSame([Programs + 'compute', 'one', 'two']);
end;

[Test]
procedure ThreadsFutexesAndPipes;
begin
  CheckSame([Programs + 'threads']);
end;

[Test]
procedure WritesOnlyBelowTheAllowedDirectories;
begin
  var Outside := '/tmp/puy-arm-outside-' + IntToStr(Random(1000000000));
  var Inside := 'build/tests/written';
  var Output := RunEmulator([Programs + 'files', Inside, Outside, 'build/../../outside']);
  Assert(Output.StdoutText = 'written'#10'refused'#10'refused'#10, Output.StdoutText);
  Assert(TFile.ReadAllText(Inside) = 'text');
  Assert(not TFile.Exists(Outside));
end;

[Test]
procedure StopsAtWhatItDoesNotHave;
begin
  var Output := RunEmulator([Programs + 'unknown']);
  Assert(Output.Status.Code = 125);
  Assert(Output.StderrText.Contains('unimplemented instruction 0x5E282820'), Output.StderrText);
  Assert(Output.StderrText.Contains('pc 0x4'), Output.StderrText);
  Output := RunEmulator([Programs + 'unknown', 'call']);
  Assert(Output.Status.Code = 125);
  Assert(Output.StderrText.Contains('system call 1000'), Output.StderrText);
end;

end.
