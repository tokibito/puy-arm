unit Arm.Elf;

// Loads a statically linked arm64 executable (ELF, ET_EXEC) and builds the first stack.

interface

uses
  Arm.Memory,
  System.SysUtils;

const
  StackTop = $FFFF0000;
  StackSize = 8 * 1024 * 1024;

type
  EElfError = class(Exception);

  TProgram = record
    Entry: Int64;
    HeaderAddress: Int64;
    HeaderSize: Integer;
    HeaderCount: Integer;
    // The first page behind the program
    HeapStart: Int64;
  end;

  TStartInfo = record
    Path: string;
    Args: TArray<string>;
    Environment: TArray<string>;
    UserId: Int64;
    GroupId: Int64;
    // 16 bytes
    Random: TBytes;
  end;

// Whether these are the first bytes of an arm64 executable
function IsArm64Elf(const Bytes: TBytes; Count: Integer): Boolean;
function LoadElf(Memory: TGuestMemory; const Image: TBytes): TProgram;
// Writes argv, envp and auxv; gives the stack pointer
function BuildStack(Memory: TGuestMemory; const Loaded: TProgram; const Info: TStartInfo): Int64;

implementation

function Get(const B: TBytes; At, Size: Int64): Int64;
begin
  if (At < 0) or (At + Size > Length(B)) then
    raise EElfError.Create('the executable is truncated');
  Result := 0;
  for var I := 0 to Size - 1 do
    Result := Result or (Int64(B[At + I]) shl (I * 8));
end;

function IsArm64Elf(const Bytes: TBytes; Count: Integer): Boolean;
begin
  Result := (Count >= 20) and (Get(Bytes, 0, 4) = $464C457F) and (Bytes[4] = 2) and
      (Bytes[5] = 1) and (Get(Bytes, 18, 2) = 183);
end;

function LoadElf(Memory: TGuestMemory; const Image: TBytes): TProgram;
begin
  if not IsArm64Elf(Image, Length(Image)) then
    raise EElfError.Create('not an arm64 executable');
  if Get(Image, 16, 2) <> 2 then
    raise EElfError.Create('not a statically linked executable at a fixed address (ET_EXEC)');
  Result := Default(TProgram);
  Result.Entry := Get(Image, 24, 8);
  Result.HeaderSize := Integer(Get(Image, 54, 2));
  Result.HeaderCount := Integer(Get(Image, 56, 2));
  var Table := Get(Image, 32, 8);
  var Segments: TArray<TSegment> := nil;
  for var I := 0 to Result.HeaderCount - 1 do
  begin
    var P := Table + I * Result.HeaderSize;
    var Kind := Get(Image, P, 4);
    if Kind = 3 then
      raise EElfError.Create('dynamically linked executables are not supported');
    if Kind <> 1 then
      Continue;
    var Flags := Get(Image, P + 4, 4);
    var Offset := Get(Image, P + 8, 8);
    var Address := Get(Image, P + 16, 8);
    var FileSize := Get(Image, P + 32, 8);
    var MemorySize := Get(Image, P + 40, 8);
    if (Offset < 0) or (FileSize < 0) or ((FileSize > 0) and (Offset + FileSize > Length(Image))) or
        (FileSize > MemorySize) then
      raise EElfError.Create('a segment is outside of the file');
    if MemorySize = 0 then
      Continue;
    // The flags are X, W, R from bit 0; those of mmap R, W, X
    var Prot := ((Flags shr 2) and 1) or (Flags and 2) or ((Flags and 1) shl 2);
    var Start := Address and -PageSize;
    Memory.Map(Start, Address + MemorySize - Start, Integer(Prot));
    if FileSize > 0 then
    begin
      var S := Default(TSegment);
      S.Address := Address;
      S.Offset := Offset;
      S.FileSize := FileSize;
      Segments := Segments + [S];
    end;
    if (Table >= Offset) and (Table < Offset + FileSize) then
      Result.HeaderAddress := Address + Table - Offset;
    var Finish := (Address + MemorySize + PageSize - 1) and -PageSize;
    if Finish > Result.HeapStart then
      Result.HeapStart := Finish;
  end;
  Memory.SetImage(Image, Segments);
end;

function BuildStack(Memory: TGuestMemory; const Loaded: TProgram; const Info: TStartInfo): Int64;
begin
  Memory.Map(StackTop - StackSize, StackSize, ProtRead or ProtWrite);
  var SP: Int64 := StackTop - 16;
  var Words: TArray<Int64> := [Length(Info.Args)];
  for var Pass := 0 to 1 do
  begin
    var Texts := Info.Args;
    if Pass = 1 then
      Texts := Info.Environment;
    for var Text in Texts do
    begin
      var Bytes := TEncoding.UTF8.GetBytes(Text);
      SP := SP - Length(Bytes) - 1;
      Memory.StoreBytes(SP, Bytes, Length(Bytes));
      Memory.Store8(SP + Length(Bytes), 0);
      Words := Words + [SP];
    end;
    Words := Words + [Int64(0)];
  end;
  var PathBytes := TEncoding.UTF8.GetBytes(Info.Path);
  SP := SP - Length(PathBytes) - 1;
  Memory.StoreBytes(SP, PathBytes, Length(PathBytes));
  var PathAddress := SP;
  SP := (SP - 16) and -16;
  Memory.StoreBytes(SP, Info.Random, 16);
  var Auxiliary: TArray<Int64> := [
    3,
    Loaded.HeaderAddress, // AT_PHDR
    4,
    Loaded.HeaderSize, // AT_PHENT
    5,
    Loaded.HeaderCount, // AT_PHNUM
    6,
    PageSize, // AT_PAGESZ
    7,
    0, // AT_BASE
    8,
    0, // AT_FLAGS
    9,
    Loaded.Entry, // AT_ENTRY
    11,
    Info.UserId, // AT_UID
    12,
    Info.UserId, // AT_EUID
    13,
    Info.GroupId, // AT_GID
    14,
    Info.GroupId, // AT_EGID
    16,
    3, // AT_HWCAP: FP and ASIMD
    17,
    100, // AT_CLKTCK
    23,
    0, // AT_SECURE
    25,
    SP, // AT_RANDOM
    31,
    PathAddress, // AT_EXECFN
    0,
    0 // AT_NULL
  ];
  Words := Words + Auxiliary;
  SP := (SP - Length(Words) * 8) and -16;
  for var I := 0 to High(Words) do
    Memory.Store64(SP + I * 8, Words[I]);
  Result := SP;
end;

end.
