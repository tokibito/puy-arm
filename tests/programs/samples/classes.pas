program Classes;

uses
  System.Generics.Collections,
  System.SysUtils;

type
  TShape = class(TRefObject)
    function Area: Integer; virtual; abstract;
    function Name: string; virtual;
  end;

  TBox = class(TShape)
    W, H: Integer;
    constructor Create(AW, AH: Integer);
    function Area: Integer; override;
  end;

  TPoint3 = record
    X, Y, Z: Int64;
  end;

function TShape.Name: string;
begin
  Result := ClassName;
end;

constructor TBox.Create(AW, AH: Integer);
begin
  inherited Create;
  W := AW;
  H := AH;
end;

function TBox.Area: Integer;
begin
  Result := W * H;
end;

begin
  var Shapes := TList<TShape>.Create;
  for var I := 1 to 5 do
    Shapes.Add(TBox.Create(I, I + 1));
  var Total := 0;
  for var Shape in Shapes do
    Inc(Total, Shape.Area);
  WriteLn(Shapes[0].Name, ' ', Total);

  var Ages := TDictionary<string, Integer>.Create;
  Ages.Add('one', 1);
  Ages.Add('two', 2);
  Ages.AddOrSetValue('one', 11);
  WriteLn(Ages['one'] + Ages['two'], ' ', Ages.ContainsKey('three'));

  var Numbers: TArray<Integer> := [5, 3, 9, -1, 7];
  TArray.Sort<Integer>(Numbers);
  for var N in Numbers do
    Write(N, ' ');
  WriteLn;

  var P := Default(TPoint3);
  P.Y := Int64(1) shl 40;
  var Q := P;
  Q.X := -7;
  WriteLn(Q.X div 2, ' ', Q.Y, ' ', P.X, ' ', -7 mod 3, ' ', $FF xor 15);
  try
    raise EArgumentException.Create('expected');
  except
    on E: EArgumentException do
      WriteLn(E.ClassName, ': ', E.Message);
  end;
  try
    WriteLn(StrToInt('12x'));
  except
    on E: Exception do
      WriteLn(E.Message);
  end;
end.
