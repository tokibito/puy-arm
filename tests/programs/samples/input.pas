program Input;

begin
  var Name: string;
  ReadLn(Name);
  WriteLn('[', Name, '] ', Eof);
  Halt(3);
end.
