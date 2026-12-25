program Floats;

uses
  System.Math,
  System.SysUtils;

function Integrate(Steps: Integer): Double;
begin
  Result := 0;
  var H := 1.0 / Steps;
  for var I := 0 to Steps - 1 do
  begin
    var X := (I + 0.5) * H;
    Result := Result + 4 / (1 + X * X) * H;
  end;
end;

begin
  WriteLn(Integrate(100):0:10);
  WriteLn(Sin(1.0):0:12, ' ', Cos(1.0):0:12, ' ', ArcTan(1.0) * 4);
  WriteLn(Exp(1.0), ' ', Ln(10.0), ' ', Power(2.0, 0.5):0:8);
  WriteLn(Round(2.5), ' ', Trunc(-2.7), ' ', Floor(-2.5), ' ', Ceil(2.1), ' ', Frac(3.25):0:2);
  var S: Single := 0.1;
  WriteLn(S, ' ', S * 3 > 0.3, ' ', Max(1.5, -2.5):0:1, ' ', Abs(-3.5));
  WriteLn(StrToFloat('3.25e2') - 1, ' ', FloatToStr(1 / 3), ' ', 1e100, ' ', -0.0);
  WriteLn(Format('%.3f %e %g', [2.0 / 3, 12345.678, 0.0001]));
  try
    var Zero := 0.0;
    WriteLn(1 / Zero);
  except
    on E: Exception do
      WriteLn(E.ClassName);
  end;
end.
