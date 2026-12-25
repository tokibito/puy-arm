unit Arm.Cpu;

// The user-mode state of one A64 thread and the instructions that Puy uses. Written from the Arm
// Architecture Reference Manual. Anything else raises EUnimplemented (DECISIONS.md D-02).

{$R-}
{$Q-}

interface

uses
  Arm.Memory,
  System.Classes,
  System.SysUtils;

const
  // The registers in X beyond X0 to X30: number 31 is either of them
  RegZero = 31;
  RegSP = 32;

type
  EUnimplemented = class(Exception);

  TCpu = class(TRefObject)
  private
    FMemory: TGuestMemory;
    // The result of a vector instruction before it goes to a register
    FLow: Int64;
    FHigh: Int64;
    FBits: TMemoryStream;
    procedure Undefined(W: Int64);
    function Condition(Code: Integer): Boolean;
    function AddFlags(A, B: Int64; Carry: Integer; Wide: Boolean): Int64;
    procedure SetLogicFlags(Value: Int64; Wide: Boolean);
    function Extend(Value: Int64; Option, Shift: Integer): Int64;

    procedure Immediate(W: Int64);
    procedure Branch(W: Int64);
    procedure Register(W: Int64);
    procedure LoadStore(W: Int64);
    procedure LoadStorePair(W: Int64);
    procedure Exclusive(W: Int64);
    procedure Structures(W: Int64);
    procedure Vector(W: Int64);
    procedure ThreeSame(W: Int64);
    procedure TwoMisc(W: Int64);
    procedure Copy(W: Int64);
    procedure Permute(W: Int64);
    procedure ModifiedImmediate(W: Int64);
    procedure ShiftImmediate(W: Int64);
    procedure FloatingPoint(W: Int64);
    procedure ZeroBlock(Address: Int64);

    function Lane(R, Size, Index: Integer): Int64;
    procedure SetLane(Size, Index: Integer; Value: Int64);
    procedure Finish(R, Quad: Integer);
    procedure LoadVector(R, Size: Integer; Address: Int64);
    procedure StoreVector(R, Size: Integer; Address: Int64);
    function ToDouble(Bits: Int64): Double;
    function FromDouble(const Value: Double): Int64;
  public
    X: TArray<Int64>;
    VLow: TArray<Int64>;
    VHigh: TArray<Int64>;
    PC: Int64;
    // N, Z, C and V in bits 3 to 0
    Flags: Integer;
    // TPIDR_EL0
    ThreadPointer: Int64;
    // The address that LDXR marked, or -1
    Reservation: Int64;
    Instructions: Int64;

    constructor Create(AMemory: TGuestMemory);
    // A copy of the registers, for clone
    function Fork: TCpu;
    // Runs up to Count instructions. True: it stopped behind an SVC
    function Run(Count: Integer): Boolean;
  end;

implementation

const
  Low32 = $FFFFFFFF;
  TopBit = Int64(-9223372036854775808);

function Ones(Count: Integer): Int64;
begin
  if Count >= 64 then
    Exit(-1);
  Result := (Int64(1) shl Count) - 1;
end;

// The arithmetic right shift (FRICTION.md of puy-rv, R-05)
function Sar(Value: Int64; Count: Integer): Int64;
begin
  if Value >= 0 then
    Exit(Value shr Count);
  Result := not ((not Value) shr Count);
end;

function SignExtend(Value: Int64; Bits: Integer): Int64;
begin
  if Bits >= 64 then
    Exit(Value);
  if (Value shr (Bits - 1)) and 1 <> 0 then
    Exit(Value or not Ones(Bits));
  Result := Value and Ones(Bits);
end;

// Bits must be 32 or 64; the value has no bits beyond them
function RotateRight(Value: Int64; Count, Bits: Integer): Int64;
begin
  if Count = 0 then
    Exit(Value);
  Result := ((Value shr Count) or (Value shl (Bits - Count))) and Ones(Bits);
end;

function ShiftBy(Value: Int64; Kind, Count: Integer; Wide: Boolean): Int64;
begin
  if Count = 0 then
    Exit(Value);
  if Kind = 0 then
    Exit(Value shl Count);
  if not Wide then
    Value := Value and Low32;
  if Kind = 1 then
    Exit(Value shr Count);
  if Kind = 2 then
  begin
    if Wide then
      Exit(Sar(Value, Count));
    Exit(Sar(SignExtend(Value, 32), Count) and Low32);
  end;
  if Wide then
    Exit(RotateRight(Value, Count, 64));
  Result := RotateRight(Value, Count, 32);
end;

function CountLeadingZeros(Value: Int64; Bits: Integer): Integer;
begin
  Result := 0;
  var Probe := Int64(1) shl (Bits - 1);
  while (Probe <> 0) and ((Value and Probe) = 0) do
  begin
    Inc(Result);
    Probe := Probe shr 1;
  end;
end;

function ReverseBits(Value: Int64; Bits: Integer): Int64;
begin
  Result := 0;
  for var I := 0 to Bits - 1 do
    Result := Result or (((Value shr I) and 1) shl (Bits - 1 - I));
end;

// Reverses the bytes in each group of Bits
function ReverseBytes(Value: Int64; Bits: Integer): Int64;
begin
  Result := 0;
  for var I := 0 to 7 do
    Result := Result or (((Value shr (I * 8)) and 255) shl ((I * 8) xor (Bits - 8)));
end;

function MultiplyHigh(A, B: Int64): Int64;
begin
  var A0 := A and Low32;
  var A1 := A shr 32;
  var B0 := B and Low32;
  var B1 := B shr 32;
  var Middle := A1 * B0 + ((A0 * B0) shr 32);
  var Middle2 := A0 * B1 + (Middle and Low32);
  Result := A1 * B1 + (Middle shr 32) + (Middle2 shr 32);
end;

// The mask of a logical immediate; False: the encoding is reserved
function BitMask(N, ImmR, ImmS: Integer; out Mask: Int64): Boolean;
begin
  Mask := 0;
  var Size := 64;
  if N = 0 then
  begin
    Size := 32;
    while (Size > 1) and ((ImmS and Size) <> 0) do
      Size := Size shr 1;
    if Size < 2 then
      Exit(False);
  end;
  var S := ImmS and (Size - 1);
  var R := ImmR and (Size - 1);
  if S = Size - 1 then
    Exit(False);
  var Element := Ones(S + 1);
  if R <> 0 then
    Element := ((Element shr R) or (Element shl (Size - R))) and Ones(Size);
  while Size < 64 do
  begin
    Element := Element or (Element shl Size);
    Size := Size * 2;
  end;
  Mask := Element;
  Result := True;
end;

constructor TCpu.Create(AMemory: TGuestMemory);
begin
  inherited Create;
  FMemory := AMemory;
  FBits := TMemoryStream.Create;
  SetLength(X, 33);
  SetLength(VLow, 32);
  SetLength(VHigh, 32);
  Reservation := -1;
end;

function TCpu.Fork: TCpu;
begin
  Result := TCpu.Create(FMemory);
  for var I := 0 to 32 do
    Result.X[I] := X[I];
  for var I := 0 to 31 do
  begin
    Result.VLow[I] := VLow[I];
    Result.VHigh[I] := VHigh[I];
  end;
  Result.PC := PC;
  Result.Flags := Flags;
  Result.ThreadPointer := ThreadPointer;
end;

procedure TCpu.Undefined(W: Int64);
begin
  raise EUnimplemented.Create(Format('unimplemented instruction 0x%.8x', [W]));
end;

function TCpu.Run(Count: Integer): Boolean;
begin
  for var I := 1 to Count do
  begin
    var W := FMemory.Load32(PC);
    var Group := (W shr 25) and 15;
    if (Group and 5) = 4 then
    begin
      LoadStore(W);
      PC := PC + 4;
    end
    else if (Group and 14) = 8 then
    begin
      Immediate(W);
      PC := PC + 4;
    end
    else if (Group and 14) = 10 then
    begin
      if (W and Int64($FFE0001F)) = $D4000001 then
      begin
        PC := PC + 4;
        Inc(Instructions, I);
        Exit(True);
      end;
      Branch(W);
    end
    else if (Group and 7) = 5 then
    begin
      Register(W);
      PC := PC + 4;
    end
    else if (Group and 7) = 7 then
    begin
      Vector(W);
      PC := PC + 4;
    end
    else
      Undefined(W);
  end;
  Inc(Instructions, Count);
  Result := False;
end;

function TCpu.Condition(Code: Integer): Boolean;
begin
  var Kind := Code shr 1;
  if Kind = 0 then
    Result := (Flags and 4) <> 0
  else if Kind = 1 then
    Result := (Flags and 2) <> 0
  else if Kind = 4 then
    Result := (Flags and 6) = 2
  else if Kind = 5 then
    Result := ((Flags shr 3) and 1) = (Flags and 1)
  else if Kind = 6 then
    Result := ((Flags and 4) = 0) and (((Flags shr 3) and 1) = (Flags and 1))
  else if Kind = 2 then
    Result := (Flags and 8) <> 0
  else if Kind = 3 then
    Result := (Flags and 1) <> 0
  else
    Exit(True);
  if (Code and 1) <> 0 then
    Result := not Result;
end;

// A + B + Carry; a subtraction passes the complement of B
function TCpu.AddFlags(A, B: Int64; Carry: Integer; Wide: Boolean): Int64;
begin
  var F := 0;
  if Wide then
  begin
    Result := A + B + Carry;
    if Result < 0 then
      F := 8;
    if ((A and B) or ((A or B) and not Result)) < 0 then
      F := F or 2;
    if ((A xor Result) and (B xor Result)) < 0 then
      F := F or 1;
  end
  else
  begin
    A := A and Low32;
    B := B and Low32;
    var Sum := A + B + Carry;
    Result := Sum and Low32;
    if (Result shr 31) <> 0 then
      F := 8;
    if (Sum shr 32) <> 0 then
      F := F or 2;
    if (((A xor Result) and (B xor Result)) shr 31) <> 0 then
      F := F or 1;
  end;
  if Result = 0 then
    F := F or 4;
  Flags := F;
end;

procedure TCpu.SetLogicFlags(Value: Int64; Wide: Boolean);
begin
  Flags := 0;
  if Value = 0 then
    Flags := 4
  else if (Wide and (Value < 0)) or (not Wide and ((Value shr 31) <> 0)) then
    Flags := 8;
end;

function TCpu.Extend(Value: Int64; Option, Shift: Integer): Int64;
begin
  var Bits := 8 shl (Option and 3);
  if (Option and 4) <> 0 then
    Result := SignExtend(Value, Bits)
  else
    Result := Value and Ones(Bits);
  Result := Result shl Shift;
end;

procedure TCpu.Immediate(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Wide := (W and $80000000) <> 0;
  var Kind := (W shr 23) and 7;
  if Kind = 2 then
  begin
    // ADD, ADDS, SUB, SUBS (immediate)
    var Imm := (W shr 10) and $FFF;
    if (W and $400000) <> 0 then
      Imm := Imm shl 12;
    if Rn = 31 then
      Rn := RegSP;
    var R: Int64;
    if (W and $20000000) <> 0 then
    begin
      if (W and $40000000) <> 0 then
        R := AddFlags(X[Rn], not Imm, 1, Wide)
      else
        R := AddFlags(X[Rn], Imm, 0, Wide);
      if Rd = 31 then
        Exit;
    end
    else
    begin
      if (W and $40000000) <> 0 then
        R := X[Rn] - Imm
      else
        R := X[Rn] + Imm;
      if not Wide then
        R := R and Low32;
      if Rd = 31 then
        Rd := RegSP;
    end;
    X[Rd] := R;
    Exit;
  end;
  if Kind <= 1 then
  begin
    // ADR, ADRP
    var Imm := SignExtend((((W shr 5) and $7FFFF) shl 2) or ((W shr 29) and 3), 21);
    if Rd = 31 then
      Exit;
    if Wide then
      X[Rd] := (PC and -4096) + (Imm shl 12)
    else
      X[Rd] := PC + Imm;
    Exit;
  end;
  if Kind = 5 then
  begin
    // MOVN, MOVZ, MOVK
    var Shift := Integer((W shr 21) and 3) * 16;
    var Imm := ((W shr 5) and $FFFF) shl Shift;
    var Op := (W shr 29) and 3;
    if (Op = 1) or (not Wide and (Shift > 16)) then
      Undefined(W);
    if Op = 0 then
      Imm := not Imm
    else if Op = 3 then
      Imm := (X[Rd] and not (Int64($FFFF) shl Shift)) or Imm;
    if not Wide then
      Imm := Imm and Low32;
    if Rd <> 31 then
      X[Rd] := Imm;
    Exit;
  end;
  var ImmR := Integer((W shr 16) and 63);
  var ImmS := Integer((W shr 10) and 63);
  var N := Integer((W shr 22) and 1);
  if Kind = 4 then
  begin
    // AND, ORR, EOR, ANDS (immediate)
    var Mask: Int64;
    if not BitMask(N, ImmR, ImmS, Mask) or (not Wide and (N <> 0)) then
      Undefined(W);
    var Op := (W shr 29) and 3;
    var R: Int64;
    if Op = 1 then
      R := X[Rn] or Mask
    else if Op = 2 then
      R := X[Rn] xor Mask
    else
      R := X[Rn] and Mask;
    if not Wide then
      R := R and Low32;
    if Op = 3 then
    begin
      SetLogicFlags(R, Wide);
      if Rd = 31 then
        Exit;
    end
    else if Rd = 31 then
      Rd := RegSP;
    X[Rd] := R;
    Exit;
  end;
  if (N <> 0) <> Wide then
    Undefined(W);
  var Bits := 32;
  if Wide then
    Bits := 64
  else if (ImmR > 31) or (ImmS > 31) then
    Undefined(W);
  if Kind = 6 then
  begin
    // SBFM, BFM, UBFM
    var Width := ImmS + 1;
    var Position := 0;
    var Field := X[Rn];
    if ImmS >= ImmR then
    begin
      Width := ImmS - ImmR + 1;
      Field := Field shr ImmR;
    end
    else
      Position := Bits - ImmR;
    Field := Field and Ones(Width);
    var Op := (W shr 29) and 3;
    if Op = 0 then
      Field := SignExtend(Field, Width) shl Position
    else if Op = 1 then
      Field := (X[Rd] and not (Ones(Width) shl Position)) or (Field shl Position)
    else if Op = 2 then
      Field := Field shl Position
    else
      Undefined(W);
    if not Wide then
      Field := Field and Low32;
    if Rd <> 31 then
      X[Rd] := Field;
    Exit;
  end;
  if (Kind = 7) and ((W and $60200000) = 0) then
  begin
    // EXTR
    var Low := X[Integer((W shr 16) and 31)];
    var R := Low;
    if not Wide then
      Low := Low and Low32;
    if ImmS <> 0 then
      R := (Low shr ImmS) or (X[Rn] shl (Bits - ImmS));
    if not Wide then
      R := R and Low32;
    if Rd <> 31 then
      X[Rd] := R;
    Exit;
  end;
  Undefined(W);
end;

procedure TCpu.ZeroBlock(Address: Int64);
begin
  Address := Address and -64;
  for var I := 0 to 7 do
    FMemory.Store64(Address + I * 8, 0);
end;

procedure TCpu.Branch(W: Int64);
begin
  var Kind := (W shr 29) and 7;
  if (Kind = 1) or (Kind = 5) then
  begin
    var Rt := Integer(W and 31);
    var Taken: Boolean;
    if (W and $2000000) = 0 then
    begin
      // CBZ, CBNZ
      if (W and $80000000) <> 0 then
        Taken := X[Rt] = 0
      else
        Taken := (X[Rt] and Low32) = 0;
      if (W and $1000000) <> 0 then
        Taken := not Taken;
      if Taken then
        PC := PC + SignExtend((W shr 5) and $7FFFF, 19) * 4
      else
        PC := PC + 4;
      Exit;
    end;
    // TBZ, TBNZ
    var Bit := Integer(((W shr 19) and 31) or ((W shr 26) and 32));
    Taken := ((X[Rt] shr Bit) and 1) = ((W shr 24) and 1);
    if Taken then
      PC := PC + SignExtend((W shr 5) and $3FFF, 14) * 4
    else
      PC := PC + 4;
    Exit;
  end;
  if (W and $FF000010) = $54000000 then
  begin
    // B.cond
    if Condition(Integer(W and 15)) then
      PC := PC + SignExtend((W shr 5) and $7FFFF, 19) * 4
    else
      PC := PC + 4;
    Exit;
  end;
  if (W and $7C000000) = $14000000 then
  begin
    // B, BL
    if Kind = 4 then
      X[30] := PC + 4;
    PC := PC + SignExtend(W and $3FFFFFF, 26) * 4;
    Exit;
  end;
  if (W and $FF9FFC1F) = $D61F0000 then
  begin
    // BR, BLR, RET
    var Op := (W shr 21) and 3;
    if Op = 3 then
      Undefined(W);
    var Target := X[Integer((W shr 5) and 31)];
    if Op = 1 then
      X[30] := PC + 4;
    PC := Target;
    Exit;
  end;
  var Rt := Integer(W and 31);
  if ((W and $FFFFF01F) = $D503201F) or ((W and $FFFFF0FF) = $D50330BF) then
    // HINT (the pointer authentication in it does nothing on this CPU); DMB
  else if (W and $FFFFFFE0) = $D53BD040 then
  begin
    // MRS TPIDR_EL0
    if Rt <> 31 then
      X[Rt] := ThreadPointer;
  end
  else if (W and $FFFFFFE0) = $D51BD040 then
    ThreadPointer := X[Rt]
  else if (W and $FFFFFFE0) = $D53B00E0 then
  begin
    // MRS DCZID_EL0: DC ZVA clears 64 bytes
    if Rt <> 31 then
      X[Rt] := 4;
  end
  else if (W and $FFFFFFE0) = $D50B7420 then
    ZeroBlock(X[Rt])
  else
    Undefined(W);
  PC := PC + 4;
end;

procedure TCpu.Register(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Rm := Integer((W shr 16) and 31);
  var Wide := (W and $80000000) <> 0;
  var Bits := 32;
  if Wide then
    Bits := 64;
  var Op := (W shr 29) and 3;
  var R: Int64;
  if (W and $10000000) = 0 then
  begin
    var Amount := Integer((W shr 10) and 63);
    if ((W and $1200000) <> $1200000) and (Amount >= Bits) then
      Undefined(W);
    if (W and $1000000) = 0 then
    begin
      // AND, ORR, EOR, ANDS and with the complement: BIC, ORN, EON, BICS
      var B := ShiftBy(X[Rm], Integer((W shr 22) and 3), Amount, Wide);
      if (W and $200000) <> 0 then
        B := not B;
      if Op = 1 then
        R := X[Rn] or B
      else if Op = 2 then
        R := X[Rn] xor B
      else
        R := X[Rn] and B;
      if not Wide then
        R := R and Low32;
      if Op = 3 then
        SetLogicFlags(R, Wide);
      if Rd <> 31 then
        X[Rd] := R;
      Exit;
    end;
    // ADD, ADDS, SUB, SUBS
    var B: Int64;
    if (W and $200000) = 0 then
    begin
      if (W and $C00000) = $C00000 then
        Undefined(W);
      B := ShiftBy(X[Rm], Integer((W shr 22) and 3), Amount, Wide);
    end
    else
    begin
      if ((W and $C00000) <> 0) or ((Amount and 7) > 4) then
        Undefined(W);
      B := Extend(X[Rm], Amount shr 3, Amount and 7);
      if Rn = 31 then
        Rn := RegSP;
      if (Rd = 31) and ((Op and 1) = 0) then
        Rd := RegSP;
    end;
    if (Op and 1) <> 0 then
    begin
      if (Op and 2) <> 0 then
        R := AddFlags(X[Rn], not B, 1, Wide)
      else
        R := AddFlags(X[Rn], B, 0, Wide);
    end
    else
    begin
      if (Op and 2) <> 0 then
        R := X[Rn] - B
      else
        R := X[Rn] + B;
      if not Wide then
        R := R and Low32;
    end;
    if Rd <> 31 then
      X[Rd] := R;
    Exit;
  end;

  var Group := (W shr 21) and 15;
  if Group = 4 then
  begin
    // CSEL, CSINC, CSINV, CSNEG
    if ((W and $800) <> 0) or ((Op and 1) <> 0) then
      Undefined(W);
    if Condition(Integer((W shr 12) and 15)) then
      R := X[Rn]
    else
    begin
      R := X[Rm];
      if (Op and 2) <> 0 then
        R := not R;
      if (W and $400) <> 0 then
        R := R + 1;
      // ~x + 1 is the negation; ~x alone the inversion
    end;
  end
  else if Group = 2 then
  begin
    // CCMN, CCMP
    if ((W and $410) <> 0) or ((Op and 1) = 0) then
      Undefined(W);
    if not Condition(Integer((W shr 12) and 15)) then
    begin
      Flags := Integer(W and 15);
      Exit;
    end;
    var B := Int64(Rm);
    if (W and $800) = 0 then
      B := X[Rm];
    if (Op and 2) <> 0 then
      AddFlags(X[Rn], not B, 1, Wide)
    else
      AddFlags(X[Rn], B, 0, Wide);
    Exit;
  end
  else if Group = 0 then
  begin
    // ADC, ADCS, SBC, SBCS
    if (W and $FC00) <> 0 then
      Undefined(W);
    var B := X[Rm];
    if (Op and 2) <> 0 then
      B := not B;
    var Carry := (Flags shr 1) and 1;
    if (Op and 1) <> 0 then
      R := AddFlags(X[Rn], B, Carry, Wide)
    else
      R := X[Rn] + B + Carry;
  end
  else if Group >= 8 then
  begin
    if Op <> 0 then
      Undefined(W);
    var A := X[Rn];
    var B := X[Rm];
    if Group = 9 then
    begin
      // SMADDL, SMSUBL
      A := SignExtend(A, 32);
      B := SignExtend(B, 32);
    end
    else if Group = 13 then
    begin
      // UMADDL, UMSUBL
      A := A and Low32;
      B := B and Low32;
    end
    else if (Group = 14) and Wide then
    begin
      // UMULH
      if Rd <> 31 then
        X[Rd] := MultiplyHigh(A, B);
      Exit;
    end
    else if Group <> 8 then
      Undefined(W);
    if (Group <> 8) and not Wide then
      Undefined(W);
    // MADD, MSUB
    var C := X[Integer((W shr 10) and 31)];
    if (W and $8000) <> 0 then
      R := C - A * B
    else
      R := C + A * B;
  end
  else if (Group = 6) and (Op = 2) and (Rm = 0) then
  begin
    var Kind := (W shr 10) and 63;
    if Kind = 0 then
      R := ReverseBits(X[Rn], Bits)
    else if Kind = 4 then
      R := CountLeadingZeros(X[Rn], Bits)
    else if (Kind = 2) and not Wide then
      R := ReverseBytes(X[Rn], 32)
    else if (Kind = 3) and Wide then
      R := ReverseBytes(X[Rn], 64)
    else
    begin
      R := 0;
      Undefined(W);
    end;
  end
  else if (Group = 6) and (Op = 0) then
  begin
    var Kind := (W shr 10) and 63;
    if Kind = 2 then
    begin
      // UDIV
      var A := X[Rn] and Ones(Bits);
      var B := X[Rm] and Ones(Bits);
      if B = 0 then
        R := 0
      else
        R := Int64(UInt64(A) div UInt64(B));
    end
    else if (Kind >= 8) and (Kind <= 11) then
      // LSLV, LSRV, ASRV, RORV
      R := ShiftBy(X[Rn], Integer(Kind - 8), Integer(X[Rm] and (Bits - 1)), Wide)
    else
    begin
      R := 0;
      Undefined(W);
    end;
  end
  else
  begin
    R := 0;
    Undefined(W);
  end;
  if not Wide then
    R := R and Low32;
  if Rd <> 31 then
    X[Rd] := R;
end;

procedure TCpu.LoadVector(R, Size: Integer; Address: Int64);
begin
  var Low: Int64;
  var High: Int64 := 0;
  if Size = 4 then
  begin
    Low := FMemory.Load64(Address);
    High := FMemory.Load64(Address + 8);
  end
  else if Size = 3 then
    Low := FMemory.Load64(Address)
  else if Size = 2 then
    Low := FMemory.Load32(Address)
  else if Size = 1 then
    Low := FMemory.Load16(Address)
  else
    Low := FMemory.Load8(Address);
  VLow[R] := Low;
  VHigh[R] := High;
end;

procedure TCpu.StoreVector(R, Size: Integer; Address: Int64);
begin
  if Size >= 3 then
  begin
    FMemory.Store64(Address, VLow[R]);
    if Size = 4 then
      FMemory.Store64(Address + 8, VHigh[R]);
  end
  else if Size = 2 then
    FMemory.Store32(Address, VLow[R])
  else if Size = 1 then
    FMemory.Store16(Address, VLow[R])
  else
    FMemory.Store8(Address, VLow[R]);
end;

procedure TCpu.LoadStore(W: Int64);
begin
  var Kind := (W shr 27) and 7;
  if Kind = 5 then
  begin
    LoadStorePair(W);
    Exit;
  end;
  if Kind <> 7 then
  begin
    if (W and $3F000000) = $08000000 then
      Exclusive(W)
    else if (W and $BE000000) = $0C000000 then
      Structures(W)
    else
      Undefined(W);
    Exit;
  end;

  var Rt := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  if Rn = 31 then
    Rn := RegSP;
  var Size := Integer((W shr 30) and 3);
  var Op := (W shr 22) and 3;
  var IsVector := (W and $4000000) <> 0;
  if IsVector and (Op >= 2) then
  begin
    if Size <> 0 then
      Undefined(W);
    Size := 4;
  end;
  var Address := X[Rn];
  var WriteBack := False;
  var After: Int64 := 0;
  if (W and $1000000) <> 0 then
    Address := Address + (((W shr 10) and $FFF) shl Size)
  else if (W and $200000) = 0 then
  begin
    var Imm := SignExtend((W shr 12) and $1FF, 9);
    var Mode := (W shr 10) and 3;
    if Mode = 2 then
      Undefined(W);
    After := Address + Imm;
    WriteBack := Mode <> 0;
    if Mode <> 1 then
      Address := After;
  end
  else
  begin
    if ((W and $C00) <> $800) or ((W and $4000) = 0) then
      Undefined(W);
    var Shift := 0;
    if (W and $1000) <> 0 then
      Shift := Size;
    Address := Address + Extend(X[Integer((W shr 16) and 31)], Integer((W shr 13) and 7), Shift);
  end;

  if IsVector then
  begin
    if (Op and 1) <> 0 then
      LoadVector(Rt, Size, Address)
    else
      StoreVector(Rt, Size, Address);
  end
  else if Op = 0 then
  begin
    if Size = 3 then
      FMemory.Store64(Address, X[Rt])
    else if Size = 2 then
      FMemory.Store32(Address, X[Rt])
    else if Size = 0 then
      FMemory.Store8(Address, X[Rt])
    else
      FMemory.Store16(Address, X[Rt]);
  end
  else
  begin
    var R: Int64;
    if Size = 3 then
    begin
      if Op <> 1 then
        Undefined(W);
      R := FMemory.Load64(Address);
    end
    else if Size = 2 then
      R := FMemory.Load32(Address)
    else if Size = 0 then
      R := FMemory.Load8(Address)
    else
      R := FMemory.Load16(Address);
    if Op >= 2 then
    begin
      R := SignExtend(R, 8 shl Size);
      if Op = 3 then
      begin
        if Size = 2 then
          Undefined(W);
        R := R and Low32;
      end;
    end;
    if Rt <> 31 then
      X[Rt] := R;
  end;
  if WriteBack then
    X[Rn] := After;
end;

procedure TCpu.LoadStorePair(W: Int64);
begin
  var Rt := Integer(W and 31);
  var Rt2 := Integer((W shr 10) and 31);
  var Rn := Integer((W shr 5) and 31);
  if Rn = 31 then
    Rn := RegSP;
  var Op := Integer((W shr 30) and 3);
  var IsVector := (W and $4000000) <> 0;
  var Size: Integer;
  if IsVector then
    Size := 2 + Op
  else
    Size := 2 + (Op shr 1);
  var Mode := (W shr 23) and 3;
  if (Op = 3) or (not IsVector and (Op = 1)) or (Mode = 0) then
    Undefined(W);
  var Step := Int64(1) shl Size;
  var After := X[Rn] + (SignExtend((W shr 15) and 127, 7) shl Size);
  var Address := After;
  if Mode = 1 then
    Address := X[Rn];
  var IsLoad := (W and $400000) <> 0;
  if IsVector then
  begin
    if IsLoad then
    begin
      LoadVector(Rt, Size, Address);
      LoadVector(Rt2, Size, Address + Step);
    end
    else
    begin
      StoreVector(Rt, Size, Address);
      StoreVector(Rt2, Size, Address + Step);
    end;
  end
  else if IsLoad then
  begin
    var A: Int64;
    var B: Int64;
    if Size = 3 then
    begin
      A := FMemory.Load64(Address);
      B := FMemory.Load64(Address + 8);
    end
    else
    begin
      A := FMemory.Load32(Address);
      B := FMemory.Load32(Address + 4);
    end;
    if Rt <> 31 then
      X[Rt] := A;
    if Rt2 <> 31 then
      X[Rt2] := B;
  end
  else if Size = 3 then
  begin
    FMemory.Store64(Address, X[Rt]);
    FMemory.Store64(Address + 8, X[Rt2]);
  end
  else
  begin
    FMemory.Store32(Address, X[Rt]);
    FMemory.Store32(Address + 4, X[Rt2]);
  end;
  if Mode <> 2 then
    X[Rn] := After;
end;

// The threads run one at a time, so only a switch between them can break a reservation
// (Arm.Process clears it)
procedure TCpu.Exclusive(W: Int64);
begin
  var Rt := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  if Rn = 31 then
    Rn := RegSP;
  var Size := Integer((W shr 30) and 3);
  var IsOrdered := (W and $800000) <> 0; // LDAR, STLR
  if ((W and $200000) <> 0) or (IsOrdered and ((W and $8000) = 0)) then
    Undefined(W);
  var Address := X[Rn];
  if (Address and Ones(Size)) <> 0 then
    raise EGuestFault.Create(Format('misaligned atomic access at 0x%x', [Address]));
  if (W and $400000) <> 0 then
  begin
    // LDXR, LDAXR, LDAR
    if not IsOrdered then
      Reservation := Address;
    var R: Int64;
    if Size = 3 then
      R := FMemory.Load64(Address)
    else if Size = 2 then
      R := FMemory.Load32(Address)
    else if Size = 1 then
      R := FMemory.Load16(Address)
    else
      R := FMemory.Load8(Address);
    if Rt <> 31 then
      X[Rt] := R;
    Exit;
  end;
  if not IsOrdered then
  begin
    // STXR, STLXR
    var Rs := Integer((W shr 16) and 31);
    var Holds := Reservation = Address;
    Reservation := -1;
    if Rs <> 31 then
      X[Rs] := Ord(not Holds);
    if not Holds then
      Exit;
  end;
  if Size = 3 then
    FMemory.Store64(Address, X[Rt])
  else if Size = 2 then
    FMemory.Store32(Address, X[Rt])
  else if Size = 1 then
    FMemory.Store16(Address, X[Rt])
  else
    FMemory.Store8(Address, X[Rt]);
end;

// LD1, ST1 (whole registers; one S lane) and ST2 of bytes
procedure TCpu.Structures(W: Int64);
begin
  var Rt := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  if Rn = 31 then
    Rn := RegSP;
  var Quad := Integer((W shr 30) and 1);
  var IsLoad := (W and $400000) <> 0;
  var Address := X[Rn];
  var Op := (W shr 12) and 15;
  var Bytes: Integer;
  if (W and $1000000) <> 0 then
  begin
    // One lane: LD1 {Vt.S}[index]
    if (W and $60EC00) <> $408000 then
      Undefined(W);
    var Index := Quad * 2 + Integer((W shr 12) and 1);
    FLow := VLow[Rt];
    FHigh := VHigh[Rt];
    SetLane(2, Index, FMemory.Load32(Address));
    Finish(Rt, 1);
    Bytes := 4;
  end
  else
  begin
    if (W and $200000) <> 0 then
      Undefined(W);
    var Count := 0;
    if Op = 7 then
      Count := 1
    else if Op = 10 then
      Count := 2
    else if Op = 6 then
      Count := 3
    else if Op = 2 then
      Count := 4;
    var Size := 3 + Quad;
    if Count > 0 then
      for var I := 0 to Count - 1 do
      begin
        var R := (Rt + I) and 31;
        if IsLoad then
          LoadVector(R, Size, Address + (Int64(I) shl Size))
        else
          StoreVector(R, Size, Address + (Int64(I) shl Size));
      end
    else if (Op = 8) and not IsLoad and ((W and $C00) = 0) then
    begin
      Count := 2;
      for var I := 0 to 8 * (Quad + 1) - 1 do
      begin
        FMemory.Store8(Address + I * 2, Lane(Rt, 0, I));
        FMemory.Store8(Address + I * 2 + 1, Lane((Rt + 1) and 31, 0, I));
      end;
    end
    else
      Undefined(W);
    Bytes := Count shl Size;
  end;
  var Rm := Integer((W shr 16) and 31);
  if (W and $800000) = 0 then
  begin
    if Rm <> 0 then
      Undefined(W);
  end
  else if Rm = 31 then
    X[Rn] := Address + Bytes
  else
    X[Rn] := Address + X[Rm];
end;

function TCpu.Lane(R, Size, Index: Integer): Int64;
begin
  if Size = 3 then
  begin
    if Index = 0 then
      Exit(VLow[R]);
    Exit(VHigh[R]);
  end;
  var At := Index shl (3 + Size);
  if At < 64 then
    Result := VLow[R] shr At
  else
    Result := VHigh[R] shr (At - 64);
  Result := Result and Ones(8 shl Size);
end;

// Writes a lane of the result (FLow, FHigh)
procedure TCpu.SetLane(Size, Index: Integer; Value: Int64);
begin
  if Size = 3 then
  begin
    if Index = 0 then
      FLow := Value
    else
      FHigh := Value;
    Exit;
  end;
  var At := Index shl (3 + Size);
  var Mask := Ones(8 shl Size);
  Value := Value and Mask;
  if At < 64 then
    FLow := (FLow and not (Mask shl At)) or (Value shl At)
  else
    FHigh := (FHigh and not (Mask shl (At - 64))) or (Value shl (At - 64));
end;

procedure TCpu.Finish(R, Quad: Integer);
begin
  VLow[R] := FLow;
  if Quad <> 0 then
    VHigh[R] := FHigh
  else
    VHigh[R] := 0;
end;

procedure TCpu.Vector(W: Int64);
begin
  var Group := (W shr 24) and $1F;
  if ((W and $7F000000) = $1E000000) or ((W and $7F000000) = $5E000000) then
  begin
    FloatingPoint(W);
    Exit;
  end;
  if (W and $80000000) <> 0 then
    Undefined(W);
  if Group = $0F then
  begin
    if (W and $10800400) <> $400 then
      Undefined(W);
    if (W and $780000) = 0 then
      ModifiedImmediate(W)
    else
      ShiftImmediate(W);
  end
  else if Group <> $0E then
    Undefined(W)
  else if (W and $200400) = $200400 then
    ThreeSame(W)
  else if (W and $200000) <> 0 then
    TwoMisc(W)
  else if (W and $E08400) = $400 then
    Copy(W)
  else if (W and $8400) = 0 then
    Permute(W)
  else
    Undefined(W);
end;

procedure TCpu.ThreeSame(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Rm := Integer((W shr 16) and 31);
  var Quad := Integer((W shr 30) and 1);
  var U := (W and $20000000) <> 0;
  var Size := Integer((W shr 22) and 3);
  var Op := (W shr 11) and 31;
  if Op = 3 then
  begin
    var N0 := VLow[Rn];
    var N1 := VHigh[Rn];
    var M0 := VLow[Rm];
    var M1 := VHigh[Rm];
    var D0 := VLow[Rd];
    var D1 := VHigh[Rd];
    var Kind := Size;
    if U then
      Inc(Kind, 4);
    if Kind = 0 then
    begin
      // AND
      FLow := N0 and M0;
      FHigh := N1 and M1;
    end
    else if Kind = 1 then
    begin
      // BIC
      FLow := N0 and not M0;
      FHigh := N1 and not M1;
    end
    else if Kind = 2 then
    begin
      // ORR
      FLow := N0 or M0;
      FHigh := N1 or M1;
    end
    else if Kind = 4 then
    begin
      // EOR
      FLow := N0 xor M0;
      FHigh := N1 xor M1;
    end
    else if Kind = 5 then
    begin
      // BSL
      FLow := (N0 and D0) or (M0 and not D0);
      FHigh := (N1 and D1) or (M1 and not D1);
    end
    else if Kind = 6 then
    begin
      // BIT
      FLow := (N0 and M0) or (D0 and not M0);
      FHigh := (N1 and M1) or (D1 and not M1);
    end
    else
      Undefined(W);
    Finish(Rd, Quad);
    Exit;
  end;
  if (Size = 3) and (Quad = 0) then
    Undefined(W);
  if (Op = 20) and U and (Size < 3) then
  begin
    // UMAXP: the pairs of Vn, then those of Vm
    FLow := 0;
    FHigh := 0;
    var Half := ((8 shl Quad) shr Size) div 2;
    for var I := 0 to Half * 2 - 1 do
    begin
      var R := Rn;
      if I >= Half then
        R := Rm;
      var A := Lane(R, Size, (I mod Half) * 2);
      var B := Lane(R, Size, (I mod Half) * 2 + 1);
      if B > A then
        A := B;
      SetLane(Size, I, A);
    end;
    Finish(Rd, Quad);
    Exit;
  end;
  // CMGT, CMHI, CMHS, UMAX, ADD, SUB, CMTST, CMEQ
  if not ((Op = 6) or ((Op = 7) and U) or (Op = 16) or (Op = 17) or ((Op = 12) and U and (Size < 3))) then
    Undefined(W);
  FLow := 0;
  FHigh := 0;
  var Bits := 8 shl Size;
  for var I := 0 to ((8 shl Quad) shr Size) - 1 do
  begin
    var A := Lane(Rn, Size, I);
    var B := Lane(Rm, Size, I);
    var R: Int64;
    if Op = 16 then
    begin
      if U then
        R := A - B
      else
        R := A + B;
    end
    else if Op = 12 then
    begin
      R := A;
      if B > A then
        R := B;
    end
    else
    begin
      var Holds: Boolean;
      if Op = 17 then
      begin
        if U then
          Holds := A = B
        else
          Holds := (A and B) <> 0;
      end
      else if Op = 7 then
        Holds := UInt64(A) >= UInt64(B)
      else if U then
        Holds := UInt64(A) > UInt64(B)
      else
        Holds := SignExtend(A, Bits) > SignExtend(B, Bits);
      R := -Ord(Holds);
    end;
    SetLane(Size, I, R);
  end;
  Finish(Rd, Quad);
end;

// Two registers, across lanes, and three registers of different widths
procedure TCpu.TwoMisc(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Quad := Integer((W shr 30) and 1);
  var U := Integer((W shr 29) and 1);
  var Size := Integer((W shr 22) and 3);
  FLow := 0;
  FHigh := 0;
  if (W and $C00) = 0 then
  begin
    // UADDW, UADDW2
    if (((W shr 12) and 15) <> 1) or (U = 0) or (Size = 3) then
      Undefined(W);
    var Rm := Integer((W shr 16) and 31);
    var Count := 8 shr Size;
    for var I := 0 to Count - 1 do
      SetLane(Size + 1, I, Lane(Rn, Size + 1, I) + Lane(Rm, Size, I + Quad * Count));
    Finish(Rd, 1);
    Exit;
  end;
  if (W and $C00) <> $800 then
    Undefined(W);
  var Op := ((W shr 12) and 31) or Int64(U shl 5);
  var Lanes := (8 shl Quad) shr Size;
  if (W and $3E0000) = $300000 then
  begin
    // UMAXV
    if (Op <> $2A) or (Size = 3) or (Lanes < 4) then
      Undefined(W);
    var Best: Int64 := 0;
    for var I := 0 to Lanes - 1 do
    begin
      var V := Lane(Rn, Size, I);
      if V > Best then
        Best := V;
    end;
    FLow := Best;
    Finish(Rd, 0);
    Exit;
  end;
  if (W and $3E0000) <> $200000 then
    Undefined(W);
  if Op = $12 then
  begin
    // XTN, XTN2
    if Size = 3 then
      Undefined(W);
    var Count := 8 shr Size;
    if Quad <> 0 then
      FLow := VLow[Rd];
    for var I := 0 to Count - 1 do
      SetLane(Size, I + Quad * Count, Lane(Rn, Size + 1, I));
    Finish(Rd, Quad);
    Exit;
  end;
  if (Op = $20) and (Size < 2) then
  begin
    // REV32
    var Flip := (4 shr Size) - 1;
    for var I := 0 to Lanes - 1 do
      SetLane(Size, I xor Flip, Lane(Rn, Size, I));
  end
  else if (Op = $25) and (Size = 0) then
  begin
    // NOT
    FLow := not VLow[Rn];
    FHigh := not VHigh[Rn];
  end
  else if (Op = 5) and (Size = 0) then
  begin
    // CNT
    for var I := 0 to Lanes - 1 do
    begin
      var V := Lane(Rn, 0, I);
      var Count := 0;
      while V <> 0 do
      begin
        V := V and (V - 1);
        Inc(Count);
      end;
      SetLane(0, I, Count);
    end;
  end
  else if ((Op = 9) or (Op = 10)) and ((Size < 3) or (Quad = 1)) then
  begin
    // CMEQ, CMLT with zero
    for var I := 0 to Lanes - 1 do
    begin
      var V := Lane(Rn, Size, I);
      var Holds: Boolean;
      if Op = 9 then
        Holds := V = 0
      else
        Holds := SignExtend(V, 8 shl Size) < 0;
      SetLane(Size, I, -Ord(Holds));
    end;
  end
  else if ((Op = $22) or (Op = $26)) and (Size < 3) then
  begin
    // UADDLP, UADALP
    for var I := 0 to Lanes div 2 - 1 do
    begin
      var V := Lane(Rn, Size, I * 2) + Lane(Rn, Size, I * 2 + 1);
      if Op = $26 then
        V := V + Lane(Rd, Size + 1, I);
      SetLane(Size + 1, I, V);
    end;
  end
  else
    Undefined(W);
  Finish(Rd, Quad);
end;

// DUP, INS, UMOV
procedure TCpu.Copy(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Quad := Integer((W shr 30) and 1);
  var Imm5 := Integer((W shr 16) and 31);
  var Imm4 := Integer((W shr 11) and 15);
  var Size := 0;
  while (Size < 4) and (((Imm5 shr Size) and 1) = 0) do
    Inc(Size);
  if Size = 4 then
    Undefined(W);
  var Index := Imm5 shr (Size + 1);
  FLow := VLow[Rd];
  FHigh := VHigh[Rd];
  if (W and $20000000) <> 0 then
  begin
    // INS (element)
    if Quad = 0 then
      Undefined(W);
    SetLane(Size, Index, Lane(Rn, Size, Imm4 shr Size));
    Finish(Rd, 1);
  end
  else if Imm4 <= 1 then
  begin
    // DUP (general, element)
    if (Size = 3) and (Quad = 0) then
      Undefined(W);
    var V := X[Rn];
    if Imm4 = 0 then
      V := Lane(Rn, Size, Index);
    for var I := 0 to ((8 shl Quad) shr Size) - 1 do
      SetLane(Size, I, V);
    Finish(Rd, Quad);
  end
  else if (Imm4 = 3) and (Quad = 1) then
  begin
    // INS (general)
    SetLane(Size, Index, X[Rn]);
    Finish(Rd, 1);
  end
  else if (Imm4 = 7) and ((Size = 3) = (Quad = 1)) then
  begin
    // UMOV
    if Rd <> 31 then
      X[Rd] := Lane(Rn, Size, Index);
  end
  else
    Undefined(W);
end;

// UZP1, ZIP1, ZIP2, EXT, TBL
procedure TCpu.Permute(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Rm := Integer((W shr 16) and 31);
  var Quad := Integer((W shr 30) and 1);
  var Size := Integer((W shr 22) and 3);
  var Bytes := 8 shl Quad;
  FLow := 0;
  FHigh := 0;
  if (W and $20000000) <> 0 then
  begin
    // EXT
    var First := Integer((W shr 11) and 15);
    if (Size <> 0) or (First >= Bytes) then
      Undefined(W);
    for var I := 0 to Bytes - 1 do
    begin
      var At := First + I;
      if At < Bytes then
        SetLane(0, I, Lane(Rn, 0, At))
      else
        SetLane(0, I, Lane(Rm, 0, At - Bytes));
    end;
  end
  else if (W and $800) = 0 then
  begin
    // TBL
    if (Size <> 0) or ((W and $1000) <> 0) then
      Undefined(W);
    var Limit := (Integer((W shr 13) and 3) + 1) * 16;
    for var I := 0 to Bytes - 1 do
    begin
      var At := Integer(Lane(Rm, 0, I));
      if At < Limit then
        SetLane(0, I, Lane((Rn + At div 16) and 31, 0, At and 15));
    end;
  end
  else
  begin
    if (Size = 3) and (Quad = 0) then
      Undefined(W);
    var Half := (Bytes shr Size) div 2;
    var Op := (W shr 12) and 7;
    if Op = 1 then
      for var I := 0 to Half - 1 do
      begin
        SetLane(Size, I, Lane(Rn, Size, I * 2));
        SetLane(Size, Half + I, Lane(Rm, Size, I * 2));
      end
    else if (Op = 3) or (Op = 7) then
    begin
      var From := 0;
      if Op = 7 then
        From := Half;
      for var I := 0 to Half - 1 do
      begin
        SetLane(Size, I * 2, Lane(Rn, Size, From + I));
        SetLane(Size, I * 2 + 1, Lane(Rm, Size, From + I));
      end;
    end
    else
      Undefined(W);
  end;
  Finish(Rd, Quad);
end;

// MOVI, MVNI, BIC (vector, immediate), ORR (vector, immediate)
procedure TCpu.ModifiedImmediate(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Quad := Integer((W shr 30) and 1);
  var Inverted := (W and $20000000) <> 0;
  var Imm := ((W shr 5) and 31) or ((W shr 11) and $E0);
  var Mode := Integer((W shr 12) and 15);
  if (W and $800) <> 0 then
    Undefined(W);
  var V: Int64;
  if Mode < 8 then
  begin
    V := Imm shl ((Mode shr 1) * 8);
    V := V or (V shl 32);
  end
  else if Mode < 12 then
  begin
    V := Imm shl (((Mode shr 1) and 1) * 8);
    V := V or (V shl 16);
    V := V or (V shl 32);
  end
  else if Mode < 14 then
  begin
    // The shift that brings in ones
    if Mode = 12 then
      V := (Imm shl 8) or $FF
    else
      V := (Imm shl 16) or $FFFF;
    V := V or (V shl 32);
  end
  else if Mode = 14 then
  begin
    if Inverted then
    begin
      // Each bit gives a byte
      V := 0;
      for var I := 0 to 7 do
        if ((Imm shr I) and 1) <> 0 then
          V := V or (Int64(255) shl (I * 8));
      Inverted := False;
    end
    else
    begin
      V := Imm or (Imm shl 8);
      V := V or (V shl 16);
      V := V or (V shl 32);
    end;
  end
  else
  begin
    V := 0;
    Undefined(W); // FMOV (vector, immediate)
  end;
  if (Mode < 12) and ((Mode and 1) <> 0) then
  begin
    if Inverted then
    begin
      FLow := VLow[Rd] and not V;
      FHigh := VHigh[Rd] and not V;
    end
    else
    begin
      FLow := VLow[Rd] or V;
      FHigh := VHigh[Rd] or V;
    end;
  end
  else
  begin
    if Inverted then
      V := not V;
    FLow := V;
    FHigh := V;
  end;
  Finish(Rd, Quad);
end;

// USHR, SHL, SHRN, USHLL
procedure TCpu.ShiftImmediate(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Quad := Integer((W shr 30) and 1);
  var U := (W and $20000000) <> 0;
  var Imm := Integer((W shr 16) and 127);
  var Op := (W shr 11) and 31;
  var Size := 3;
  while (Imm shr (Size + 3)) = 0 do
    Dec(Size);
  var Bits := 8 shl Size;
  FLow := 0;
  FHigh := 0;
  if (Op = 0) and U and ((Size < 3) or (Quad = 1)) then
  begin
    var Shift := Bits * 2 - Imm;
    for var I := 0 to ((8 shl Quad) shr Size) - 1 do
      if Shift < 64 then
        SetLane(Size, I, Lane(Rn, Size, I) shr Shift);
  end
  else if (Op = 10) and not U and ((Size < 3) or (Quad = 1)) then
  begin
    for var I := 0 to ((8 shl Quad) shr Size) - 1 do
      SetLane(Size, I, Lane(Rn, Size, I) shl (Imm - Bits));
  end
  else if (Op = 16) and not U and (Size < 3) then
  begin
    var Count := 8 shr Size;
    if Quad <> 0 then
      FLow := VLow[Rd];
    for var I := 0 to Count - 1 do
      SetLane(Size, I + Quad * Count, Lane(Rn, Size + 1, I) shr (Bits * 2 - Imm));
  end
  else if (Op = 20) and U and (Size < 3) then
  begin
    var Count := 8 shr Size;
    for var I := 0 to Count - 1 do
      SetLane(Size + 1, I, Lane(Rn, Size, I + Quad * Count) shl (Imm - Bits));
    Quad := 1;
  end
  else
    Undefined(W);
  Finish(Rd, Quad);
end;

function TCpu.ToDouble(Bits: Int64): Double;
begin
  FBits.Position := 0;
  FBits.WriteData(Bits);
  FBits.Position := 0;
  Result := 0;
  FBits.ReadData(Result);
end;

function TCpu.FromDouble(const Value: Double): Int64;
begin
  FBits.Position := 0;
  FBits.WriteData(Value);
  FBits.Position := 0;
  Result := 0;
  FBits.ReadData(Result);
end;

const
  QuietBit = $8000000000000;
  Infinity_ = $7FF0000000000000;
  DefaultNan = $7FF8000000000000;

function IsNanBits(Bits: Int64): Boolean;
begin
  Result := (Bits and $7FFFFFFFFFFFFFFF) > Infinity_;
end;

// Scalars: only the doubles and the operations that Puy uses
procedure TCpu.FloatingPoint(W: Int64);
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Rm := Integer((W shr 16) and 31);
  if (W and $FFFFFC00) = $5EF1B800 then
  begin
    // ADDP (scalar)
    VLow[Rd] := VLow[Rn] + VHigh[Rn];
    VHigh[Rd] := 0;
    Exit;
  end;
  if (W and $FFFFFC00) = $5E61D800 then
  begin
    // SCVTF (scalar)
    VLow[Rd] := FromDouble(VLow[Rn]);
    VHigh[Rd] := 0;
    Exit;
  end;
  if (W and $FFFFFC00) = $9E660000 then
  begin
    // FMOV Xd, Dn
    if Rd <> 31 then
      X[Rd] := VLow[Rn];
    Exit;
  end;
  if (W and $FFFFFC00) = $1E260000 then
  begin
    // FMOV Wd, Sn
    if Rd <> 31 then
      X[Rd] := VLow[Rn] and Low32;
    Exit;
  end;
  var R: Int64 := 0;
  var A := VLow[Rn];
  if (W and $FFFFFC00) = $9E670000 then
    R := X[Rn] // FMOV Dd, Xn
  else if (W and $FFFFFC00) = $9E630000 then
    R := FromDouble(UInt64(X[Rn])) // UCVTF
  else if (W and $FFFFFC00) = $1E604000 then
    R := A // FMOV Dd, Dn
  else if (W and $FFFFFC00) = $1E614000 then
    R := A xor TopBit // FNEG
  else if (W and $FFFFFC00) = $1E61C000 then
  begin
    // FSQRT
    if IsNanBits(A) then
      R := A or QuietBit
    else if (A < 0) and (A <> TopBit) then
      R := DefaultNan
    else if (A = TopBit) or (A = Infinity_) then
      R := A
    else
      R := FromDouble(Sqrt(ToDouble(A)));
  end
  else if (W and $FFE0FC00) = $1E601800 then
  begin
    // FDIV
    var B := VLow[Rm];
    var Sign := (A xor B) and TopBit;
    var A1 := A and $7FFFFFFFFFFFFFFF;
    var B1 := B and $7FFFFFFFFFFFFFFF;
    if IsNanBits(A) and ((A and QuietBit) = 0) then
      R := A or QuietBit
    else if IsNanBits(B) and ((B and QuietBit) = 0) then
      R := B or QuietBit
    else if IsNanBits(A) then
      R := A
    else if IsNanBits(B) then
      R := B
    else if ((A1 = 0) and (B1 = 0)) or ((A1 = Infinity_) and (B1 = Infinity_)) then
      R := DefaultNan
    else if (A1 = Infinity_) or (B1 = 0) then
      R := Sign or Infinity_
    else if (A1 = 0) or (B1 = Infinity_) then
      R := Sign
    else
      R := FromDouble(ToDouble(A) / ToDouble(B));
  end
  else if (W and $FFE00C00) = $1E600C00 then
  begin
    // FCSEL
    if Condition(Integer((W shr 12) and 15)) then
      R := A
    else
      R := VLow[Rm];
  end
  else
    Undefined(W);
  VLow[Rd] := R;
  VHigh[Rd] := 0;
end;

end.
