unit Arm.Kernel_test;

// A program without an operating system (tests/kernel): the levels, exceptions with their syndromes,
// rights of pages, changes of page tables and of code. Its output is that of qemu-system-aarch64.

interface

implementation

uses
  Arm.Compare,
  Puy.Process,
  Puy.Testing;

[Test]
procedure ExceptionsAndPageTables;
begin
  var Actual := RunEmulator(['--kernel', Programs + 'kernel']);
  var Expected := TCommand.Create('qemu-system-aarch64').Args(
    [
      '-M',
      'virt',
      '-cpu',
      'cortex-a53',
      '-m',
      '128',
      '-display',
      'none',
      '-monitor',
      'none',
      '-serial',
      'stdio',
      '-kernel',
      Programs + 'kernel'
    ]
  ).Output(False);
  Assert(Actual.Status.Code = 0, Actual.StderrText);
  Assert(Expected.StdoutText.EndsWith('end'#10), Expected.StdoutText);
  Assert(Actual.StdoutText = Expected.StdoutText, Actual.StdoutText);
end;

end.
