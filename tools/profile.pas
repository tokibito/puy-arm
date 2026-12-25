program Profile;

// Counts the operations of the instruction loop while the arm64 `puy` runs the given programs, and
// writes src/Arm/Loop.weights. Only for scripts/tune-loop.sh, which prepares the loop.

uses
  Arm.Cpu,
  Arm.Files,
  Arm.Process,
  System.IOUtils,
  System.SysUtils;

begin
  SetLength(OpCounts, 128);
  for var I := 1 to ParamCount do
  begin
    var Files := TMemoryFiles.Create('/work');
    Files.Add('/bin/puy', TFile.ReadAllBytes('build/puy-arm64/puy'));
    Files.Add('/work/main.pas', TFile.ReadAllBytes(ParamStr(I)));
    Files.AddDirectory('/tmp');
    TGuestProcess.Create(Files, '/bin/puy', ['puy', 'run', 'main.pas'], ['PUY_HOME=/tmp/home']).Run;
  end;
  var Names := OperationNames.Split([' ']);
  var Text := '';
  var Used := 0;
  while Used < Length(Names) do
  begin
    var Best := 0;
    for var I := 0 to High(Names) do
      if OpCounts[I] > OpCounts[Best] then
        Best := I;
    Text := Text + Names[Best] + ' ' + IntToStr(OpCounts[Best]) + #10;
    OpCounts[Best] := -1;
    Inc(Used);
  end;
  TFile.WriteAllText('src/Arm/Loop.weights', Text);
end.
