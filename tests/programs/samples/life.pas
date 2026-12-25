program Life;

const
  Size = 20;

type
  TGrid = array[0..Size - 1, 0..Size - 1] of Boolean;

function Next(const G: TGrid): TGrid;
begin
  Result := Default(TGrid);
  for var Y := 0 to Size - 1 do
    for var X := 0 to Size - 1 do
    begin
      var Count := 0;
      for var DY := -1 to 1 do
        for var DX := -1 to 1 do
          if ((DX <> 0) or (DY <> 0)) and G[(Y + DY + Size) mod Size, (X + DX + Size) mod Size] then
            Inc(Count);
      Result[Y, X] := (Count = 3) or (G[Y, X] and (Count = 2));
    end;
end;

begin
  var G := Default(TGrid);
  G[0, 1] := True;
  G[1, 2] := True;
  G[2, 0] := True;
  G[2, 1] := True;
  G[2, 2] := True;
  for var I := 1 to 12 do
    G := Next(G);
  for var Y := 0 to 9 do
  begin
    for var X := 0 to 9 do
      if G[Y, X] then
        Write('#')
      else
        Write('.');
    WriteLn;
  end;
end.
