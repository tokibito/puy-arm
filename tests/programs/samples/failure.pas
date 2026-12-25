program Failure;

procedure Fail(N: Integer);
begin
  var A: TArray<Integer> := [1, 2, 3];
  WriteLn(A[N]);
end;

begin
  Fail(1);
  Fail(3);
end.
