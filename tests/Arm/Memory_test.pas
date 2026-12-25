unit Arm.Memory_test;

// The page tables and the TLB, with tables made by hand as a kernel would.

interface

implementation

uses
  Arm.Memory,
  Puy.Testing;

const
  High = -$1000000000000;
  Table = EntryValid or EntryTable;
  Leaf = EntryUser or EntryAccessed or EntryValid;

// Puts tables for the high addresses into M: a page at High + $5000 and a block of 2 MiB at
// High + $200000. The results are the level 3 table and the physical page
procedure Prepare(M: TGuestMemory; out Level3, Page: Integer; Block: Int64);
begin
  var Level0 := M.NewPage;
  var Level1 := M.NewPage;
  var Level2 := M.NewPage;
  Level3 := M.NewPage;
  Page := M.NewPage;
  var P := M.Physical;
  P[Level0][0] := (Int64(Level1) shl 12) or Table;
  P[Level1][0] := (Int64(Level2) shl 12) or Table;
  P[Level2][0] := (Int64(Level3) shl 12) or Table;
  P[Level2][1] := Block or Leaf;
  P[Level3][5] := (Int64(Page) shl 12) or Leaf or EntryTable;
  M.Ttbr1 := Int64(Level0) shl 12;
end;

procedure SetWord(M: TGuestMemory; Page, Index: Integer; Value: Int64);
begin
  var P := M.Physical;
  P[Page][Index] := Value;
end;

function Stores(M: TGuestMemory; Address: Int64): Boolean;
begin
  try
    M.Store64(Address, 7);
    Result := True;
  except
    on EGuestFault do
      Result := False;
  end;
end;

[Test]
procedure HighAddressesUseTheSecondRoot;
begin
  var M := TGuestMemory.Create;
  var Level3: Integer;
  var Page: Integer;
  Prepare(M, Level3, Page, 0);
  M.Store64(High + $5008, $1122334455667788);
  Assert(M.Physical[Page][1] = $1122334455667788);
  Assert(M.Load16(High + $500A) = $5566);
  Assert(not Stores(M, High + $6000));
  Assert(not Stores(M, $5000));
  // Neither root covers it
  Assert(not Stores(M, Int64(1) shl 50));
end;

[Test]
procedure BlockOf2MiB;
begin
  var M := TGuestMemory.Create;
  var Level3: Integer;
  var Page: Integer;
  Prepare(M, Level3, Page, 0);
  Assert((M.Walk(High + $200000 + $3008) and EntryAddress) = $3000);
  Assert((M.Walk(High + $3FF123) and EntryAddress) = $1FF000);
end;

[Test]
procedure ReadOnlyPagesRefuseStoresAfterALoad;
begin
  var M := TGuestMemory.Create;
  var Level3: Integer;
  var Page: Integer;
  Prepare(M, Level3, Page, 0);
  SetWord(M, Level3, 5, M.Physical[Level3][5] or EntryReadOnly);
  SetWord(M, Page, 0, 42);
  // The load puts the page into the TLB
  Assert(M.Load64(High + $5000) = 42);
  Assert(not Stores(M, High + $5000));
  Assert(M.Physical[Page][0] = 42);
end;

[Test]
procedure AChangedEntryCountsAfterAFlush;
begin
  var M := TGuestMemory.Create;
  var Level3: Integer;
  var Page: Integer;
  Prepare(M, Level3, Page, 0);
  M.Store64(High + $5000, 1);
  var Other := M.NewPage;
  SetWord(M, Other, 0, 2);
  SetWord(M, Level3, 5, (Int64(Other) shl 12) or Leaf or EntryTable);
  Assert(M.Load64(High + $5000) = 1);
  M.FlushTlb;
  Assert(M.Load64(High + $5000) = 2);
end;

end.
