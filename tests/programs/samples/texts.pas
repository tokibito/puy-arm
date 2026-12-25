program Texts;

uses
  System.StrUtils,
  System.SysUtils;

begin
  var S := 'こんにちは, Puy! The quick brown fox jumps over the lazy dog.';
  WriteLn(Length(S), ' ', S.ToUpper, ' ', S.ToLower);
  WriteLn(S.IndexOf('fox'), ' ', S.Substring(6, 5), ' ', S.Contains('lazy'), ' ', Pos('Puy', S));
  for var Part in 'a,bb,,ccc'.Split([',']) do
    Write('[', Part, ']');
  WriteLn;
  WriteLn(string.Join('-', ['x', 'y', 'z']), ' ', '  trim '.Trim, '|', ReverseString('abc'));
  WriteLn(Format('%5d|%-5d|%.4d|%x|%s', [42, 42, 42, 48879, 'text']));
  WriteLn(
    IntToHex(255, 4),
    ' ',
    StrToInt('$1F'),
    ' ',
    StringReplace('aaa', 'a', 'b', [TReplaceFlag.rfReplaceAll])
  );
  var Builder := TStringBuilder.Create;
  for var I := 1 to 20 do
    Builder.Append(I).Append(' ');
  WriteLn(Builder.ToString.TrimRight);
  var Counts: TArray<Integer> := nil;
  SetLength(Counts, 26);
  for var C in S.ToLower do
    if (C >= 'a') and (C <= 'z') then
      Inc(Counts[Ord(C) - Ord('a')]);
  for var I := 0 to 25 do
    Write(Counts[I]);
  WriteLn;
  WriteLn(CompareText('ABC', 'abd') < 0, ' ', 'abc' < 'abd', ' ', QuotedStr('it''s'));
end.
