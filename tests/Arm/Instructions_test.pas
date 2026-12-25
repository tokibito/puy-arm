unit Arm.Instructions_test;

// Random variants of every instruction form that Puy uses, on random registers and memory: the
// state after each of them is that of qemu (tools/gentest.py makes the programs; when a byte
// differs, the record number byte div 736 is the line of build/tests/random<n>.txt).

interface

implementation

uses
  Arm.Compare,
  Puy.Testing;

[Test]
procedure RandomInstructions1;
begin
  CheckSame([Programs + 'random1']);
end;

[Test]
procedure RandomInstructions2;
begin
  CheckSame([Programs + 'random2']);
end;

[Test]
procedure RandomInstructions3;
begin
  CheckSame([Programs + 'random3']);
end;

end.
