unit Arm.Mmu;

// The memory that a kernel sees: RAM and devices at physical addresses, and the translation of
// stage 1 for EL1 and EL0 (4 KiB pages). Each exception level has a TLB of its own, because the
// rights differ; an entry of the TLB is a page that this level may read, write or run.

{$R-}
{$Q-}

interface

uses
  Arm.Memory,
  System.Generics.Collections;

type
  TAccess = (Load, Store, Run);

  // Registers of a device. Address is from its start
  TDevice = class(TRefObject)
    Start: Int64;
    Size: Int64;
    function Read(Address: Int64; Size: Integer): Int64; virtual; abstract;
    procedure Write(Address: Int64; Size: Integer; Value: Int64); virtual; abstract;
  end;

  TSystemMemory = class(TGuestMemory)
  private
    FRamStart: Int64;
    FRamEnd: Int64;
    FDevices: TArray<TDevice>;
    FLevel: Integer;
    // The level whose TLB is in use; not FLevel during LDTR and STTR
    FActive: Integer;
    // The parts of the TLB of EL0 and EL1; those of the current level are also in the fields of
    // TGuestMemory
    FSetReads: TArray<TArray<Int64>>;
    FSetWrites: TArray<TArray<Int64>>;
    FSetPages: TArray<TArray<TArray<Int64>>>;
    FSetExecs: TArray<TArray<Int64>>;
    FSetExecPages: TArray<TArray<Integer>>;
    // The places of low addresses in the TLB of EL1
    FLowWays: TArray<Integer>;
    FLowCount: Integer;
    // The regions of 2 MiB that came from a block, whose entries go together
    FBlocks: THashSet<Int64>;
    // A block of 1 GiB or an address with a tag was used: single entries cannot be dropped
    FCoarse: Boolean;
    // What Translate found
    FFound: Int64;
    FFromBlock: Boolean;
    FCodePages: TList<Integer>;
    procedure Select(Level: Integer);
    procedure FlushSet(Level: Integer);
    procedure Note(Address: Int64; Way: Integer);
    function PageOfRam(Address: Int64): TArray<Int64>;
    function Fill(Address: Int64; Access: TAccess): Boolean;
    function FindDevice(Address: Int64): TDevice;
  public
    // SCTLR_EL1.M, and TCR_EL1
    Enabled: Boolean;
    Tcr: Int64;
    // The last fault: the address, the status code (DFSC, IFSC) and whether it was a store
    FaultAddress: Int64;
    FaultStatus: Integer;
    FaultStore: Boolean;
    constructor Create(RamStart, RamSize: Int64);
    destructor Destroy; override;
    procedure AddDevice(Device: TDevice; Start, Size: Int64);
    // The exception level whose rights count
    procedure SetLevel(Level: Integer);
    // The physical address, or -1: a fault, with FaultStatus
    function Translate(Address: Int64; Access: TAccess; Level: Integer): Int64;
    procedure FlushTlb; override;
    // Drops what TTBR0 maps
    procedure FlushLow;
    // Drops one virtual page (the number of it)
    procedure FlushPage(Page: Int64);
    // Forgets decoded instructions: of all pages / of the page of a virtual address
    procedure FlushCode;
    procedure FlushCodeAt(Address: Int64);
    procedure WritePhysical(Address: Int64; const Bytes: TArray<Byte>);

    function MissRead(Address: Int64): Boolean; override;
    function MissWrite(Address: Int64): Boolean; override;
    function MissExec(Address: Int64): Integer; override;
    function MissedLoad(Address: Int64; Size: Integer): Int64; override;
    procedure MissedStore(Address: Int64; Size: Integer; Value: Int64); override;
    procedure BeginUnprivileged; override;
    procedure EndUnprivileged; override;
  end;

implementation

uses
  System.SysUtils;

constructor TSystemMemory.Create(RamStart, RamSize: Int64);
begin
  FSetReads := [nil, nil];
  FSetWrites := [nil, nil];
  FSetPages := [nil, nil];
  FSetExecs := [nil, nil];
  FSetExecPages := [nil, nil];
  for var I := 0 to 1 do
  begin
    var Pages: TArray<TArray<Int64>> := nil;
    SetLength(Pages, TlbSize);
    FSetPages[I] := Pages;
    var Numbers: TArray<Integer> := nil;
    SetLength(Numbers, TlbSize);
    FSetExecPages[I] := Numbers;
  end;
  SetLength(FLowWays, TlbSize);
  FBlocks := THashSet<Int64>.Create;
  FCodePages := TList<Integer>.Create;
  FLevel := 1;
  inherited Create;
  Ttbr0 := 0;
  FRamStart := RamStart;
  FRamEnd := RamStart + RamSize;
  FPhysical := nil;
  FCode := nil;
  SetLength(FPhysical, FRamEnd shr 12);
  SetLength(FCode, FRamEnd shr 12);
  Select(1);
end;

destructor TSystemMemory.Destroy;
begin
  FBlocks.Free;
  FCodePages.Free;
  inherited Destroy;
end;

procedure TSystemMemory.AddDevice(Device: TDevice; Start, Size: Int64);
begin
  Device.Start := Start;
  Device.Size := Size;
  FDevices := FDevices + [Device];
end;

procedure TSystemMemory.Select(Level: Integer);
begin
  FActive := Level;
  FReadTags := FSetReads[Level];
  FWriteTags := FSetWrites[Level];
  FTlbPages := FSetPages[Level];
  FExecTags := FSetExecs[Level];
  FExecPages := FSetExecPages[Level];
end;

procedure TSystemMemory.SetLevel(Level: Integer);
begin
  FLevel := Level;
  Select(Level);
end;

procedure TSystemMemory.BeginUnprivileged;
begin
  Select(0);
end;

procedure TSystemMemory.EndUnprivileged;
begin
  Select(FLevel);
end;

procedure TSystemMemory.FlushSet(Level: Integer);
begin
  FSetReads[Level] := Copy(FNoTags);
  FSetWrites[Level] := Copy(FNoTags);
  FSetExecs[Level] := Copy(FNoTags);
end;

procedure TSystemMemory.FlushTlb;
begin
  FlushSet(0);
  FlushSet(1);
  FLowCount := 0;
  FBlocks.Clear;
  FCoarse := False;
  Select(FLevel);
end;

procedure TSystemMemory.FlushLow;
begin
  FlushSet(0);
  if FLowCount >= TlbSize then
    FlushSet(1)
  else
    for var I := 0 to FLowCount - 1 do
    begin
      var Way := FLowWays[I];
      FSetReads[1][Way] := NoTag;
      FSetWrites[1][Way] := NoTag;
      FSetExecs[1][Way] := NoTag;
    end;
  FLowCount := 0;
  Select(FLevel);
end;

procedure TSystemMemory.FlushPage(Page: Int64);
begin
  if FCoarse or FBlocks.Contains(Page shr 9) then
  begin
    FlushTlb;
    Exit;
  end;
  var Way := Page and TlbMask;
  for var I := 0 to 1 do
  begin
    if FSetReads[I][Way] = Page then
      FSetReads[I][Way] := NoTag;
    if FSetWrites[I][Way] = Page then
      FSetWrites[I][Way] := NoTag;
    if FSetExecs[I][Way] = Page then
      FSetExecs[I][Way] := NoTag;
  end;
end;

procedure TSystemMemory.FlushCode;
begin
  for var Page in FCodePages do
    FCode[Page] := nil;
  FCodePages.Clear;
end;

procedure TSystemMemory.FlushCodeAt(Address: Int64);
begin
  var Found := Translate(Address, TAccess.Load, FLevel);
  if Found < 0 then
    raise EGuestFault.Create('instruction cache');
  if (Found >= FRamStart) and (Found < FRamEnd) then
    FCode[Found shr 12] := nil;
end;

// The words of a page of RAM, or nil: no RAM is there
function TSystemMemory.PageOfRam(Address: Int64): TArray<Int64>;
begin
  if (Address < FRamStart) or (Address >= FRamEnd) then
    Exit(nil);
  Result := FPhysical[Address shr 12];
  if Result = nil then
  begin
    SetLength(Result, PageSize div 8);
    FPhysical[Address shr 12] := Result;
    Inc(FTouched);
  end;
end;

procedure TSystemMemory.WritePhysical(Address: Int64; const Bytes: TArray<Byte>);
begin
  if (Address < FRamStart) or (Address + Length(Bytes) > FRamEnd) then
    raise Exception.Create('the RAM is too small');
  var I := 0;
  while I < Length(Bytes) do
  begin
    var At := Address + I;
    var Words := PageOfRam(At);
    var Offset := At and 4095;
    if (Offset and 7 = 0) and (I + 8 <= Length(Bytes)) then
    begin
      Words[Offset shr 3] := Int64(Bytes[I]) or (Int64(Bytes[I + 1]) shl 8) or
          (Int64(Bytes[I + 2]) shl 16) or (Int64(Bytes[I + 3]) shl 24) or
          (Int64(Bytes[I + 4]) shl 32) or (Int64(Bytes[I + 5]) shl 40) or
          (Int64(Bytes[I + 6]) shl 48) or (Int64(Bytes[I + 7]) shl 56);
      Inc(I, 8);
      Continue;
    end;
    var Shift := (Offset and 7) shl 3;
    Words[Offset shr 3] := (Words[Offset shr 3] and not (Int64(255) shl Shift)) or
        (Int64(Bytes[I]) shl Shift);
    Inc(I);
  end;
end;

function TSystemMemory.Translate(Address: Int64; Access: TAccess; Level: Integer): Int64;
begin
  Result := -1;
  FFromBlock := False;
  if not Enabled then
    Exit(Address and $FFFFFFFFFFFF);
  FaultAddress := Address;
  FaultStore := Access = TAccess.Store;
  FaultStatus := 4; // a translation fault of level 0

  // Bit 55 chooses the root; the bits above the size of the region must be the same
  var IsHigh := (Address shr 55) and 1 <> 0;
  var Settings := Tcr;
  var Root := Ttbr0;
  if IsHigh then
  begin
    Settings := Tcr shr 16;
    Root := Ttbr1;
    if (Tcr shr 30) and 3 <> 2 then
      raise Exception.Create('only pages of 4 KiB are implemented (TCR_EL1.TG1)');
  end
  else if (Tcr shr 14) and 3 <> 0 then
    raise Exception.Create('only pages of 4 KiB are implemented (TCR_EL1.TG0)');
  if Settings and $80 <> 0 then
    Exit; // EPD
  var Bits := 64 - Integer(Settings and 63);
  var Rest := Address;
  if IsHigh then
    Rest := not Address;
  if (Tcr shr (37 + Ord(IsHigh))) and 1 <> 0 then
    Rest := Rest and $FFFFFFFFFFFFFF; // TBI: the top byte does not count
  if Rest shr Bits <> 0 then
    Exit;

  var Shift := 12 + 9 * ((Bits - 13) div 9);
  var Index := (Address shr Shift) and ((Int64(1) shl (Bits - Shift)) - 1);
  // A root may be smaller than a page
  Index := Index + ((Root and $FFE) shr 3);
  var Table := Root and EntryAddress;
  var TableRights: Int64 := 0;
  var Entry: Int64 := 0;
  while True do
  begin
    var Step := 3 - (Shift - 12) div 9;
    var Words := PageOfRam(Table);
    if Words = nil then
    begin
      FaultStatus := 20 + Step; // an external abort in the walk
      Exit;
    end;
    Entry := Words[Index];
    FaultStatus := 4 + Step;
    if Entry and 1 = 0 then
      Exit;
    if Shift = 12 then
    begin
      if Entry and 2 = 0 then
        Exit;
      Break;
    end;
    if Entry and 2 = 0 then
    begin
      if Step = 0 then
        Exit;
      FFromBlock := True;
      if Shift = 30 then
        FCoarse := True;
      Break;
    end;
    TableRights := TableRights or Entry;
    Table := Entry and EntryAddress;
    Shift := Shift - 9;
    Index := (Address shr Shift) and 511;
  end;

  var Status := FaultStatus;
  FaultStatus := Status + 4; // the access flag
  if Entry and EntryAccessed = 0 then
    Exit;
  FaultStatus := Status + 8; // the rights
  var ForUser := (Entry and EntryUser <> 0) and ((TableRights shr 61) and 1 = 0);
  var ReadOnly := (Entry and EntryReadOnly <> 0) or ((TableRights shr 62) and 1 <> 0);
  if Access = TAccess.Run then
  begin
    if Level = 0 then
    begin
      if not ForUser or (((Entry shr 54) or (TableRights shr 60)) and 1 <> 0) then
        Exit;
    end
    else if (((Entry shr 53) or (TableRights shr 59)) and 1 <> 0) or (ForUser and not ReadOnly) then
      Exit;
  end
  else
  begin
    if (Level = 0) and not ForUser then
      Exit;
    if (Access = TAccess.Store) and ReadOnly then
      Exit;
  end;
  var Inside := (Int64(1) shl Shift) - 1;
  Result := (Entry and EntryAddress and not Inside) or (Address and Inside);
end;

// Remembers what a flush has to know about a new entry of the TLB
procedure TSystemMemory.Note(Address: Int64; Way: Integer);
begin
  if FFromBlock then
    FBlocks.Add(Address shr 21);
  var Top := Address shr 56;
  if (Top <> 0) and (Top <> 255) then
    FCoarse := True;
  if (FActive = 1) and ((Address shr 55) and 1 = 0) and (FLowCount < TlbSize) then
  begin
    FLowWays[FLowCount] := Way;
    Inc(FLowCount);
  end;
end;

function TSystemMemory.Fill(Address: Int64; Access: TAccess): Boolean;
begin
  FFound := Translate(Address, Access, FActive);
  if FFound < 0 then
    Exit(False);
  var Words := PageOfRam(FFound);
  if Words = nil then
    Exit(False);
  var Page := Address shr 12;
  var Way := Integer(Page and TlbMask);
  FReadTags[Way] := Page;
  if Access = TAccess.Store then
    FWriteTags[Way] := Page
  else if FWriteTags[Way] <> Page then
    FWriteTags[Way] := NoTag;
  FTlbPages[Way] := Words;
  Note(Address, Way);
  Result := True;
end;

function TSystemMemory.MissRead(Address: Int64): Boolean;
begin
  Inc(Misses[0]);
  Result := Fill(Address, TAccess.Load);
end;

function TSystemMemory.MissWrite(Address: Int64): Boolean;
begin
  Inc(Misses[1]);
  Result := Fill(Address, TAccess.Store);
end;

function TSystemMemory.MissExec(Address: Int64): Integer;
begin
  Inc(Misses[2]);
  FFound := Translate(Address, TAccess.Run, FLevel);
  if FFound < 0 then
    Exit(-1);
  if PageOfRam(FFound) = nil then
    raise Exception.Create(Format('instructions in a device at 0x%x', [FFound]));
  Result := Integer(FFound shr 12);
  if FCode[Result] = nil then
    FCodePages.Add(Result);
  var Page := Address shr 12;
  var Way := Integer(Page and TlbMask);
  FExecTags[Way] := Page;
  FExecPages[Way] := Result;
  Note(Address, Way);
end;

function TSystemMemory.FindDevice(Address: Int64): TDevice;
begin
  for var D in FDevices do
    if (Address >= D.Start) and (Address < D.Start + D.Size) then
      Exit(D);
  Result := nil;
end;

function TSystemMemory.MissedLoad(Address: Int64; Size: Integer): Int64;
begin
  if FFound < 0 then
    raise EGuestFault.Create('load');
  var Device := FindDevice(FFound);
  if Device = nil then
    raise Exception.Create(Format('load from the physical address 0x%x', [FFound]));
  Result := Device.Read(FFound - Device.Start, Size);
end;

procedure TSystemMemory.MissedStore(Address: Int64; Size: Integer; Value: Int64);
begin
  if FFound < 0 then
    raise EGuestFault.Create('store');
  var Device := FindDevice(FFound);
  if Device = nil then
    raise Exception.Create(Format('store to the physical address 0x%x', [FFound]));
  Device.Write(FFound - Device.Start, Size, Value);
end;

end.
