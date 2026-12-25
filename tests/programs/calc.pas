program Calc;

uses
  System.SysUtils;

function Fib(N: Integer): Integer;
begin
  if N < 2 then
    Exit(N);
  Result := Fib(N - 1) + Fib(N - 2);
end;

begin
  var Total := 0;
  var Text := '';
  for var I := 1 to 10 do
  begin
    Total := Total + I * I;
    Text := Text + IntToStr(I) + ',';
  end;
  WriteLn(Total, ' ', Fib(12), ' ', Total / 7:0:3);
  WriteLn(Text.ToUpper, Length(Text), ' ', Text.Replace(',', ';'));
  WriteLn(Format('%d %s %.2f', [42, 'puy', Sqrt(2.0)]));
end.
