program Primes;

function IsPrime(N: Integer): Boolean;
begin
  var D := 2;
  while D * D <= N do
  begin
    if N mod D = 0 then
      Exit(False);
    Inc(D);
  end;
  Result := N > 1;
end;

begin
  var Line := '';
  var Count := 0;
  for var I := 1 to 60 do
    if IsPrime(I) then
    begin
      Line := Line + '*';
      Inc(Count);
      WriteLn(Line, ' ', I);
    end;
  WriteLn(Count, ' primes');
end.
