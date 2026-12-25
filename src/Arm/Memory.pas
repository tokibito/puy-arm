unit Arm.Memory;

// The memory of the guest: physical pages of 4 KiB, reached through page tables in the format of
// arm64 (4 KiB pages, 48-bit addresses, 4 levels) and a software TLB. The part of the operating
// system is still played here: a mapping is a mark for each page of the low 4 GiB, and a page gets
// its memory and its entry in the tables once it is touched.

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

  // The TLB is direct mapped. A tag is a virtual page number, or NoTag
  TlbSize = 1024;
  TlbMask = TlbSize - 1;
  NoTag = -1;
  // Bits of the entries of the page tables
  EntryValid = 1;
  EntryTable = 2; // at level 3: a page
  EntryUser = $40;
  EntryReadOnly = $80;
  EntryAccessed = $400;
  EntryNoExec = Int64(1) shl 54;
  EntryAddress = $FFFFFFFFF000;

type
  EGuestFault = class(Exception);

  // A part of a file that appears in memory, zero beyond FileSize
  TSegment = record
    Address: Int64;
    Offset: Int64;
    FileSize: Int64;
  end;

  TGuestMemory = class(TRefObject)
  protected
    // The little-endian 64-bit words of each physical page
    FPhysical: TArray<TArray<Int64>>;
    // The decoded instructions of a physical page, for Arm.Cpu; nil until it runs
    FCode: TArray<TArray<Int64>>;
    FUsed: Integer;
    FFree: TArray<Integer>;
    FFreeCount: Integer;
    // A set of entries for each kind of access; a page that may be written is in both of the first
    // two, so they share FTlbPages
    FReadTags: TArray<Int64>;
    FWriteTags: TArray<Int64>;
    FTlbPages: TArray<TArray<Int64>>;
    FExecTags: TArray<Int64>;
    FExecPages: TArray<Integer>;
    FNoTags: TArray<Int64>;
    FMarks: TBytes;
    FImage: TBytes;
    FSegments: TArray<TSegment>;
    FTouched: Integer;
    // The physical page and the index of the level 3 entry; False: no table is there
    function FindEntry(Address: Int64; Make: Boolean; out Table, Index: Integer): Boolean;
    procedure Forget(Page: Int64);
    function EntryFor(Physical: Int64; Prot: Integer): Int64;
    function Touch(Address: Int64): Boolean;
  public
    // The roots of the tables for the low and the high addresses; 0: none
    Ttbr0: Int64;
    Ttbr1: Int64;
    // How often the TLB did not have the page: loads, stores, instructions
    Misses: array[0..2] of Int64;
    constructor Create;
    // Walks the page tables: the entry (with the address of the 4 KiB page also for a block), or 0
    function Walk(Address: Int64): Int64;
    // Brings the page into the TLB. False: a fault
    function MissRead(Address: Int64): Boolean; virtual;
    function MissWrite(Address: Int64): Boolean; virtual;
    // The physical page to run, or -1: a fault
    function MissExec(Address: Int64): Integer; virtual;
    // What a load or store does whose page MissRead or MissWrite refused: a fault, or a device
    function MissedLoad(Address: Int64; Size: Integer): Int64; virtual;
    procedure MissedStore(Address: Int64; Size: Integer; Value: Int64); virtual;
    // LDTR and STTR access memory with the rights of EL0
    procedure BeginUnprivileged; virtual;
    procedure EndUnprivileged; virtual;
    procedure FlushTlb; virtual;
    // A free physical page, full of zeros
    function NewPage: Integer;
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

    property Physical: TArray<TArray<Int64>> read FPhysical;
    property Code: TArray<TArray<Int64>> read FCode;
    property ReadTags: TArray<Int64> read FReadTags;
    property WriteTags: TArray<Int64> read FWriteTags;
    property TlbPages: TArray<TArray<Int64>> read FTlbPages;
    property ExecTags: TArray<Int64> read FExecTags;
    property ExecPages: TArray<Integer> read FExecPages;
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
  SetLength(FMarks, PageCount);
  SetLength(FNoTags, TlbSize);
  for var I := 0 to TlbSize - 1 do
    FNoTags[I] := NoTag;
  SetLength(FTlbPages, TlbSize);
  SetLength(FExecPages, TlbSize);
  FlushTlb;
  NewPage; // 0 is no table
  Ttbr0 := Int64(NewPage) shl 12;
end;

procedure TGuestMemory.FlushTlb;
begin
  FReadTags := Copy(FNoTags);
  FWriteTags := Copy(FNoTags);
  FExecTags := Copy(FNoTags);
end;

function TGuestMemory.NewPage: Integer;
begin
  if FFreeCount > 0 then
  begin
    Dec(FFreeCount);
    Result := FFree[FFreeCount];
  end
  else
  begin
    Result := FUsed;
    Inc(FUsed);
    if FUsed > Length(FPhysical) then
    begin
      SetLength(FPhysical, FUsed * 2);
      SetLength(FCode, FUsed * 2);
    end;
  end;
  var Words: TArray<Int64> := nil;
  SetLength(Words, PageSize div 8);
  FPhysical[Result] := Words;
end;

function TGuestMemory.FindEntry(Address: Int64; Make: Boolean; out Table, Index: Integer): Boolean;
begin
  Table := Integer(Ttbr0 shr 12);
  var Shift := 39;
  while Shift > 12 do
  begin
    Index := Integer((Address shr Shift) and 511);
    var Entry := FPhysical[Table][Index];
    if Entry = 0 then
    begin
      if not Make then
        Exit(False);
      Entry := (Int64(NewPage) shl 12) or EntryValid or EntryTable;
      FPhysical[Table][Index] := Entry;
    end;
    Table := Integer((Entry and EntryAddress) shr 12);
    Shift := Shift - 9;
  end;
  Index := Integer((Address shr 12) and 511);
  Result := True;
end;

function TGuestMemory.EntryFor(Physical: Int64; Prot: Integer): Int64;
begin
  Result := (Physical shl 12) or EntryTable or EntryUser or EntryAccessed;
  if (Prot and 7) <> 0 then
    Result := Result or EntryValid;
  if (Prot and ProtWrite) = 0 then
    Result := Result or EntryReadOnly;
  if (Prot and ProtExec) = 0 then
    Result := Result or EntryNoExec;
end;

// Drops a virtual page from the TLB
procedure TGuestMemory.Forget(Page: Int64);
begin
  var At := Page and TlbMask;
  if FReadTags[At] = Page then
    FReadTags[At] := NoTag;
  if FWriteTags[At] = Page then
    FWriteTags[At] := NoTag;
  if FExecTags[At] = Page then
    FExecTags[At] := NoTag;
end;

function TGuestMemory.Walk(Address: Int64): Int64;
begin
  var Table := Ttbr0;
  var Top := Address shr 48;
  if Top = $FFFF then
    Table := Ttbr1
  else if Top <> 0 then
    Exit(0);
  if Table = 0 then
    Exit(0);
  var Entry := FPhysical[Table shr 12][(Address shr 39) and 511];
  if Entry and 3 <> 3 then
    Exit(0);
  Entry := FPhysical[(Entry and EntryAddress) shr 12][(Address shr 30) and 511];
  if Entry and 3 <> 3 then
  begin
    if Entry and 1 = 0 then
      Exit(0);
    Exit(Entry or (Address and $3FFFF000)); // a block of 1 GiB
  end;
  Entry := FPhysical[(Entry and EntryAddress) shr 12][(Address shr 21) and 511];
  if Entry and 3 <> 3 then
  begin
    if Entry and 1 = 0 then
      Exit(0);
    Exit(Entry or (Address and $1FF000)); // a block of 2 MiB
  end;
  Entry := FPhysical[(Entry and EntryAddress) shr 12][(Address shr 12) and 511];
  if Entry and 3 <> 3 then
    Exit(0);
  Result := Entry;
end;

function TGuestMemory.MissRead(Address: Int64): Boolean;
begin
  Inc(Misses[0]);
  var Entry := Walk(Address);
  if Entry = 0 then
  begin
    if not Touch(Address) then
      Exit(False);
    Entry := Walk(Address);
  end;
  if Entry and EntryUser = 0 then
    Exit(False);
  var Page := Address shr 12;
  var At := Page and TlbMask;
  FReadTags[At] := Page;
  if FWriteTags[At] <> Page then
    FWriteTags[At] := NoTag;
  FTlbPages[At] := FPhysical[(Entry and EntryAddress) shr 12];
  Result := True;
end;

function TGuestMemory.MissWrite(Address: Int64): Boolean;
begin
  Inc(Misses[1]);
  var Entry := Walk(Address);
  if Entry = 0 then
  begin
    if not Touch(Address) then
      Exit(False);
    Entry := Walk(Address);
  end;
  if Entry and (EntryUser or EntryReadOnly) <> EntryUser then
    Exit(False);
  var Page := Address shr 12;
  var At := Page and TlbMask;
  FReadTags[At] := Page;
  FWriteTags[At] := Page;
  FTlbPages[At] := FPhysical[(Entry and EntryAddress) shr 12];
  Result := True;
end;

function TGuestMemory.MissExec(Address: Int64): Integer;
begin
  Inc(Misses[2]);
  var Entry := Walk(Address);
  if Entry = 0 then
  begin
    if not Touch(Address) then
      Exit(-1);
    Entry := Walk(Address);
  end;
  if Entry and (EntryUser or EntryNoExec) <> EntryUser then
    Exit(-1);
  var Page := Address shr 12;
  var At := Page and TlbMask;
  Result := Integer((Entry and EntryAddress) shr 12);
  FExecTags[At] := Page;
  FExecPages[At] := Result;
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
    FMarks[I] := Byte(PageMapped or (Prot and 7));
end;

procedure TGuestMemory.Unmap(Address, Size: Int64);
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
  begin
    if FMarks[I] = 0 then
      Continue;
    FMarks[I] := 0;
    var Table: Integer;
    var Index: Integer;
    if not FindEntry(I shl 12, False, Table, Index) or (FPhysical[Table][Index] = 0) then
      Continue;
    var Page := Integer((FPhysical[Table][Index] and EntryAddress) shr 12);
    FPhysical[Table][Index] := 0;
    FPhysical[Page] := nil;
    FCode[Page] := nil;
    if FFreeCount = Length(FFree) then
      SetLength(FFree, FFreeCount * 2 + 16);
    FFree[FFreeCount] := Page;
    Inc(FFreeCount);
    Dec(FTouched);
    Forget(I);
  end;
end;

procedure TGuestMemory.Protect(Address, Size: Int64; Prot: Integer);
begin
  for var I := Address shr 12 to LastPage(Address, Size) do
  begin
    FMarks[I] := Byte((FMarks[I] and not 7) or (Prot and 7));
    var Table: Integer;
    var Index: Integer;
    if not FindEntry(I shl 12, False, Table, Index) or (FPhysical[Table][Index] = 0) then
      Continue;
    FPhysical[Table][Index] := EntryFor((FPhysical[Table][Index] and EntryAddress) shr 12, Prot);
    Forget(I);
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
    FMarks[From] := 0;
    var Table: Integer;
    var Index: Integer;
    if not FindEntry(From shl 12, False, Table, Index) then
      Continue;
    var Entry := FPhysical[Table][Index];
    if Entry = 0 then
      Continue;
    FPhysical[Table][Index] := 0;
    Forget(From);
    FindEntry(To_ shl 12, True, Table, Index);
    FPhysical[Table][Index] := Entry;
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

// Gives the page of an address its memory. False: nothing is mapped there
function TGuestMemory.Touch(Address: Int64): Boolean;
begin
  var Index := Address shr 12;
  if (Index >= PageCount) or ((FMarks[Index] and 7) = 0) then
    Exit(False);
  var Table: Integer;
  var At3: Integer;
  FindEntry(Address, True, Table, At3);
  if FPhysical[Table][At3] <> 0 then
    Exit(False);
  var Page := NewPage;
  FPhysical[Table][At3] := EntryFor(Page, FMarks[Index]);
  var Words := FPhysical[Page];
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
  Inc(FTouched);
  Result := True;
end;

function TGuestMemory.MissedLoad(Address: Int64; Size: Integer): Int64;
begin
  Result := 0;
  raise EGuestFault.Create(Format('no memory at 0x%x', [Address]));
end;

procedure TGuestMemory.MissedStore(Address: Int64; Size: Integer; Value: Int64);
begin
  raise EGuestFault.Create(Format('no memory at 0x%x', [Address]));
end;

procedure TGuestMemory.BeginUnprivileged;
begin
end;

procedure TGuestMemory.EndUnprivileged;
begin
end;

function TGuestMemory.Load8(Address: Int64): Int64;
begin
  var Page := Address shr 12;
  var Way := Page and TlbMask;
  if (FReadTags[Way] <> Page) and not MissRead(Address) then
    Exit(MissedLoad(Address, 1));
  Result := (FTlbPages[Way][(Address and 4095) shr 3] shr ((Address and 7) shl 3)) and 255;
end;

function TGuestMemory.Load16(Address: Int64): Int64;
begin
  if (Address and 7) = 7 then
    Exit(Load8(Address) or (Load8(Address + 1) shl 8));
  var Page := Address shr 12;
  var Way := Page and TlbMask;
  if (FReadTags[Way] <> Page) and not MissRead(Address) then
    Exit(MissedLoad(Address, 2));
  Result := (FTlbPages[Way][(Address and 4095) shr 3] shr ((Address and 7) shl 3)) and $FFFF;
end;

function TGuestMemory.Load32(Address: Int64): Int64;
begin
  if (Address and 7) > 4 then
    Exit(Load16(Address) or (Load16(Address + 2) shl 16));
  var Page := Address shr 12;
  var Way := Page and TlbMask;
  if (FReadTags[Way] <> Page) and not MissRead(Address) then
    Exit(MissedLoad(Address, 4));
  Result := (FTlbPages[Way][(Address and 4095) shr 3] shr ((Address and 7) shl 3)) and $FFFFFFFF;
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
  var Way := Page and TlbMask;
  if (FReadTags[Way] <> Page) and not MissRead(Address) then
    Exit(MissedLoad(Address, 8));
  Result := FTlbPages[Way][(Address and 4095) shr 3];
end;

procedure TGuestMemory.Store8(Address, Value: Int64);
begin
  var Page := Address shr 12;
  var Way := Page and TlbMask;
  if (FWriteTags[Way] <> Page) and not MissWrite(Address) then
  begin
    MissedStore(Address, 1, Value);
    Exit;
  end;
  var At := (Address and 4095) shr 3;
  var Shift := (Address and 7) shl 3;
  FTlbPages[Way][At] := (FTlbPages[Way][At] and not (Int64(255) shl Shift)) or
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
  var Way := Page and TlbMask;
  if (FWriteTags[Way] <> Page) and not MissWrite(Address) then
  begin
    MissedStore(Address, 2, Value);
    Exit;
  end;
  var At := (Address and 4095) shr 3;
  var Shift := (Address and 7) shl 3;
  FTlbPages[Way][At] := (FTlbPages[Way][At] and not (Int64($FFFF) shl Shift)) or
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
  var Way := Page and TlbMask;
  if (FWriteTags[Way] <> Page) and not MissWrite(Address) then
  begin
    MissedStore(Address, 4, Value);
    Exit;
  end;
  var At := (Address and 4095) shr 3;
  var Shift := (Address and 7) shl 3;
  FTlbPages[Way][At] := (FTlbPages[Way][At] and not (Int64($FFFFFFFF) shl Shift)) or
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
  var Way := Page and TlbMask;
  if (FWriteTags[Way] <> Page) and not MissWrite(Address) then
  begin
    MissedStore(Address, 8, Value);
    Exit;
  end;
  FTlbPages[Way][(Address and 4095) shr 3] := Value;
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
