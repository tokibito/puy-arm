program Pack;

// Compresses a file with Zstandard: puy run tools/pack.pas <file> <packed file>

uses
  Puy.Zstd,
  System.IOUtils,
  System.SysUtils;

begin
  var Packed_: TBytes;
  ZstdCompress(TFile.ReadAllBytes(ParamStr(1)), Packed_);
  TFile.WriteAllBytes(ParamStr(2), Packed_);
end.
