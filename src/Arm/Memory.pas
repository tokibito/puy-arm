unit Arm.Memory;

// The address space of the guest: 4 GiB of 4 KiB pages. A page takes memory only once it is
// touched. A mapping is a mark for each page; a page of the program file is copied on first use.

{$R-}
{$Q-}

interface

uses
  System.SysUtils;

const
  PageSize = 4096;
  PageCount = $100000;
  // The marks of a page (the protection bits are those of mmap)
  ProtRead = 1;
  ProtWrite = 2;
  ProtExec = 4;
  PageMapped = 8;
  // The first touch copies the program file (cleared when something else is mapped there)
  PageImage = 16;

type
  EGuestFault = class(Exception);

  // A part of a file that appears in memory, zero beyond FileSize
  TSegment = record
    Address: Int64;
    Offset: Int64;
    FileSize: Int64;
  end;

  TGuestMemory = class(TRefObject)
  private
    // The little-endian 64-bit words of each page; nil until it is touched
    FPages: TArray<TArray<Int64>>;
    FMarks: TBytes;
    // The decoded instructions of a page, for Arm.Cpu; nil until it runs. A change of the mapping
    // drops them; a write does not (a guest that changes its code needs IC IVAU, which stops)
    FCode: TArray<TArray<Int64>>;
    FImage: TBytes;
    FSegments: TArray<TSegment>;
    FTouched: Integer;
    procedure Touch(Address: Int64);
  public
    constructor Create;
    // Sets the pages that hold these addresses; Prot is PROT_*
    procedure Map(Address, Size: Int64; Prot: Integer);
    procedure Unmap(Address, Size: Int64);
    procedure Protect(Address, Size: Int64; Prot: Integer);
    // Moves pages with what they hold to free addresses
    procedure Move(Source, Target, Size: Int64);
    // Whether all of these pages are mapped / free
    function IsMapped(Address, Size: Int64): Boolean;
    function IsFree(Address, Size: Int64): Boolean;
    procedure SetImage(const Image: TBytes; const Segments: TArray<TSegment>);

    // Loads give the bits without a sign
    function Load8(Address: Int64): Int64;
    function Load16(Address: Int64): Int64;
    function Load32(Address: Int64): Int64;
    function Load64(Address: Int64): Int64;
    procedure Store8(Address, Value: Int64);
    procedure Store16(Address, Value: Int64);
    procedure Store32(Address, Value: Int64);
    procedure Store64(Address, Value: Int64);

    function LoadBytes(Address: Int64; Count: Integer): TBytes;
    procedure StoreBytes(Address: Int64; const Bytes: TBytes; Count: Integer);
    // The bytes up to a zero
    function LoadText(Address: Int64): string;

    // The words of the pages: a page that has no memory yet is nil
    property Pages: TArray<TArray<Int64>> read FPages;
    property Code: TArray<TArray<Int64>> read FCode;
    // The pages that take memory
    property TouchedPages: Integer read FTouched;
  end;

implementation

function LastPage(Address, Size: Int64): Int64;
begin
  Result := (Address + Size - 1) shr 12;
  if (Address < 0) or (Size <= 0) or (Result >= PageCount) then
    raise EGuestFault.Create(Format('mapping out of range: 0x%x + 0x%x', [Address, Size]));
end;

constructor TGuestMemory.Create;
begin
  inherited Create;
  SetLength(FPages, PageCount);
  SetLength(FMarks, PageCount);
  SetLength(FCode, PageCount);
end;

procedure TGuestMemory.SetImage(const Image: TBytes; const Segments: TArray<TSegment>);
begin
  FImage := Image;
  FSegments := Segments;
  for var S in Segments do
    for var I := S.Address shr 12 to LastPage(S.Address, S.FileSize) do
      FMarks[I] := FMarks[I] or PageImage;
end;

procedure TGuestMemory.Map(Address, Size: Int64; Prot: Integer);
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
    begin
      FMarks[I] := Byte(PageMapped or (Prot and 7));
      FCode[I] := nil;
    end;
end;

procedure TGuestMemory.Unmap(Address, Size: Int64);
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
  begin
    FMarks[I] := 0;
    FCode[I] := nil;
    if FPages[I] <> nil then
    begin
      FPages[I] := nil;
      Dec(FTouched);
    end;
  end;
end;

procedure TGuestMemory.Protect(Address, Size: Int64; Prot: Integer);
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
    begin
      FMarks[I] := Byte((FMarks[I] and not 7) or (Prot and 7));
      FCode[I] := nil;
    end;
end;

procedure TGuestMemory.Move(Source, Target, Size: Int64);
begin
  LastPage(Target, Size);
  for var I := 0 to LastPage(Source, Size) - (Source shr 12) do
  begin
    var From := (Source shr 12) + I;
    var To_ := (Target shr 12) + I;
    if (FMarks[From] and PageImage) <> 0 then
      raise EGuestFault.Create('a page of the program file cannot move');
    FMarks[To_] := FMarks[From];
    FPages[To_] := FPages[From];
    FMarks[From] := 0;
    FCode[From] := nil;
    FPages[From] := nil;
  end;
end;

function TGuestMemory.IsMapped(Address, Size: Int64): Boolean;
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
    if FMarks[I] = 0 then
      Exit(False);
  Result := True;
end;

function TGuestMemory.IsFree(Address, Size: Int64): Boolean;
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
    if FMarks[I] <> 0 then
      Exit(False);
  Result := True;
end;

// Gives the page of an address its memory
procedure TGuestMemory.Touch(Address: Int64);
begin
  var Index := Address shr 12;
  if Index >= PageCount then
    raise EGuestFault.Create(Format('no memory at 0x%x', [Address]));
  if FPages[Index] <> nil then
    Exit;
  if (FMarks[Index] and 7) = 0 then
    raise EGuestFault.Create(Format('no memory at 0x%x', [Address]));
  var Words: TArray<Int64> := nil;
  SetLength(Words, PageSize div 8);
  var Base := Index shl 12;
  if (FMarks[Index] and PageImage) <> 0 then
    for var S in FSegments do
    begin
      var First := S.Address;
      if First < Base then
        First := Base;
      var Limit := S.Address + S.FileSize;
      if Limit > Base + PageSize then
        Limit := Base + PageSize;
      var A := First;
      while A < Limit do
      begin
        var At := (A - Base) shr 3;
        var Shift := (A and 7) shl 3;
        Words[At] := Words[At] or (Int64(FImage[A - S.Address + S.Offset]) shl Shift);
        Inc(A);
      end;
    end;
  FPages[Index] := Words;
  Inc(FTouched);
end;

function TGuestMemory.Load8(Address: Int64): Int64;
begin
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  Result := (FPages[Page][(Address and 4095) shr 3] shr ((Address and 7) shl 3)) and 255;
end;

function TGuestMemory.Load16(Address: Int64): Int64;
begin
  if (Address and 7) = 7 then
    Exit(Load8(Address) or (Load8(Address + 1) shl 8));
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  Result := (FPages[Page][(Address and 4095) shr 3] shr ((Address and 7) shl 3)) and $FFFF;
end;

function TGuestMemory.Load32(Address: Int64): Int64;
begin
  if (Address and 7) > 4 then
    Exit(Load16(Address) or (Load16(Address + 2) shl 16));
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  Result := (FPages[Page][(Address and 4095) shr 3] shr ((Address and 7) shl 3)) and $FFFFFFFF;
end;

function TGuestMemory.Load64(Address: Int64): Int64;
begin
  var Shift := (Address and 7) shl 3;
  if Shift <> 0 then
  begin
    var Low := Address and -8;
    Exit((Load64(Low) shr Shift) or (Load64(Low + 8) shl (64 - Shift)));
  end;
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  Result := FPages[Page][(Address and 4095) shr 3];
end;

procedure TGuestMemory.Store8(Address, Value: Int64);
begin
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  var At := (Address and 4095) shr 3;
  var Shift := (Address and 7) shl 3;
  FPages[Page][At] := (FPages[Page][At] and not (Int64(255) shl Shift)) or
      ((Value and 255) shl Shift);
end;

procedure TGuestMemory.Store16(Address, Value: Int64);
begin
  if (Address and 7) = 7 then
  begin
    Store8(Address, Value);
    Store8(Address + 1, Value shr 8);
    Exit;
  end;
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  var At := (Address and 4095) shr 3;
  var Shift := (Address and 7) shl 3;
  FPages[Page][At] := (FPages[Page][At] and not (Int64($FFFF) shl Shift)) or
      ((Value and $FFFF) shl Shift);
end;

procedure TGuestMemory.Store32(Address, Value: Int64);
begin
  if (Address and 7) > 4 then
  begin
    Store16(Address, Value);
    Store16(Address + 2, Value shr 16);
    Exit;
  end;
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  var At := (Address and 4095) shr 3;
  var Shift := (Address and 7) shl 3;
  FPages[Page][At] := (FPages[Page][At] and not (Int64($FFFFFFFF) shl Shift)) or
      ((Value and $FFFFFFFF) shl Shift);
end;

procedure TGuestMemory.Store64(Address, Value: Int64);
begin
  if (Address and 7) <> 0 then
  begin
    Store32(Address, Value);
    Store32(Address + 4, Value shr 32);
    Exit;
  end;
  var Page := Address shr 12;
  if (Page >= PageCount) or (FPages[Page] = nil) then
    Touch(Address);
  FPages[Page][(Address and 4095) shr 3] := Value;
end;

function TGuestMemory.LoadBytes(Address: Int64; Count: Integer): TBytes;
begin
  Result := nil;
  SetLength(Result, Count);
  for var I := 0 to Count - 1 do
    Result[I] := Byte(Load8(Address + I));
end;

procedure TGuestMemory.StoreBytes(Address: Int64; const Bytes: TBytes; Count: Integer);
begin
  for var I := 0 to Count - 1 do
    Store8(Address + I, Bytes[I]);
end;

function TGuestMemory.LoadText(Address: Int64): string;
begin
  var Count := 0;
  while Load8(Address + Count) <> 0 do
    Inc(Count);
  Result := TEncoding.UTF8.GetString(LoadBytes(Address, Count));
end;

end.
