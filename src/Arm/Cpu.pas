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
  // Where a result for XZR goes in the instruction loop; nothing reads it
  RegNowhere = 33;

type
  EUnimplemented = class(Exception);
  // The instruction is undefined / uses the registers of floating point, which are turned off
  EUndefinedFault = class(EGuestFault);
  EVectorFault = class(EGuestFault);

  TFaultKind = (Data, Instruction, Alignment, Undefined, Vector);

  TCpu = class(TRefObject)
  protected
    FMemory: TGuestMemory;
    FNextFlush: Int64;
    // The result of a vector instruction before it goes to a register
    FLow: Int64;
    FHigh: Int64;
    FBits: TMemoryStream;
    // Instructions that use floating point fault (CPACR_EL1)
    FVectorTrap: Boolean;
    procedure Undefined(W: Int64); virtual;
    // MSR, MRS, SYS, WFI, ERET, HVC, BRK ... at PC. True: the loop ends and goes on at PC, which
    // this has set
    function SystemOp(W: Int64): Boolean; virtual;
    // The instruction at PC could not run. Raises, or sets PC to what handles it
    procedure Faulted(Kind: TFaultKind; const Message: string); virtual;
    function Condition(Code: Integer): Boolean;
    function AddFlags(A, B: Int64; Carry: Integer; Wide: Boolean): Int64;
    procedure SetLogicFlags(Value: Int64; Wide: Boolean);
    function Extend(Value: Int64; Option, Shift: Integer): Int64;

    procedure MakeFlags(Kind: Integer; Left, Right: Int64);
    function Holds(Code, Kind: Integer; Left, Right: Int64): Boolean;
    function Decode(W: Int64): Int64;
    procedure Slow(W: Int64);

    procedure Immediate(W: Int64);
    procedure Branch(W: Int64);
    procedure Register(W: Int64);
    procedure LoadStore(W: Int64);
    procedure LoadStorePair(W: Int64);
    procedure LoadLiteral(W: Int64);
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
    function LoadSized(Address: Int64; Size: Integer): Int64;
    procedure StoreSized(Address: Int64; Size: Integer; Value: Int64);
    procedure LoadVector(R, Size: Integer; Address: Int64);
    procedure StoreVector(R, Size: Integer; Address: Int64);
    function Widen(R: Integer; IsDouble: Boolean): Int64;
    procedure PutFloat(R: Integer; Bits: Int64; IsDouble: Boolean);
    function Arithmetic(Op: Integer; A, B: Int64): Int64;
    procedure Compare(A, B: Int64);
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

    // The word of the last SVC
    CallWord: Int64;

    constructor Create(AMemory: TGuestMemory);
    // A copy of the registers, for clone
    function Fork: TCpu;
    // For measurements: drops the whole TLB about every so many instructions; 0: never
    FlushEvery: Int64;
    // Runs up to Count instructions. True: it stopped behind an SVC
    function Run(Count: Integer): Boolean;
  end;

{$IFDEF COUNT_OPS}
// How often each operation ran, and their names (tools/genloop.pas --count)
var
  OpCounts: TArray<Int64>;

function OperationNames: string;
{$ENDIF}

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
  SetLength(X, 34);
  SetLength(VLow, 32);
  SetLength(VHigh, 32);
  Reservation := -1;
  FlushEvery := StrToIntDef(GetEnvironmentVariable('TLB_FLUSH'), 0);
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

// Runs any instruction but a branch and SVC; PC is the address of it
procedure TCpu.Slow(W: Int64);
begin
  var Group := (W shr 25) and 15;
  if FVectorTrap and (((Group and 7) = 7) or (((Group and 5) = 4) and ((W and $4000000) <> 0))) then
    raise EVectorFault.Create('floating point is off');
  if (Group and 5) = 4 then
    LoadStore(W)
  else if (Group and 14) = 8 then
    Immediate(W)
  else if (Group and 7) = 5 then
    Register(W)
  else if (Group and 7) = 7 then
    Vector(W)
  else
    Undefined(W);
end;

// ---- The instruction loop

const
  // What the flags are, as the loop keeps them: in Flags, or those of Left - Right on 64 or 32
  // bits (extended with the sign), or those of the logical result Left
  KindFlags = 0;
  KindWide = 1;
  KindNarrow = 2;
  KindLogic = 3;

  // Written by tools/genloop.pas from Loop.tmpl and Loop.weights: do not edit
  // <generated numbers>
  opUNDECODED = 0;
  opSTPX = 1;
  opMOVX = 2;
  opADDXI = 3;
  opNOP = 4;
  opORRW = 5;
  opANDSXI = 6;
  opANDSW = 7;
  opMADDX = 8;
  opCBNZW = 9;
  opSTRX = 10;
  opBCOND = 11;
  opSET = 12;
  opCSELW = 13;
  opCMPW = 14;
  opSTRW = 15;
  opSUBX = 16;
  opANDX = 17;
  opSUBSX = 18;
  opMRSTP = 19;
  opEORW = 20;
  opBLR = 21;
  opSYSTEM = 22;
  opANDSX = 23;
  opSVC = 24;
  opSLOWB = 25;
  opSUBSW = 26;
  opLSLWI = 27;
  opANDSWI = 28;
  opSUBSWI = 29;
  opADDWI = 30;
  opBR = 31;
  opUBFX = 32;
  opMOVW = 33;
  opLDRBR = 34;
  opB = 35;
  opLDRW = 36;
  opSLOWF = 37;
  opCMPX = 38;
  opCMPXI = 39;
  opBNE = 40;
  opBL = 41;
  opCBNZX = 42;
  opLDRH = 43;
  opSTRB = 44;
  opSTRH = 45;
  opSXTW = 46;
  opEORX = 47;
  opPAGEEND = 48;
  opORRX = 49;
  opANDW = 50;
  opTBNZ = 51;
  opLDRX = 52;
  opBEQ = 53;
  opADDXL = 54;
  opCMPWI = 55;
  opSLOW = 56;
  opADDX = 57;
  opANDWI = 58;
  opLSLXI = 59;
  opCSELX = 60;
  opCSINCW = 61;
  opSUBW = 62;
  opLDPXPOST = 63;
  opANDXI = 64;
  opLDRB = 65;
  opLDPX = 66;
  opCBZX = 67;
  opSTPXPRE = 68;
  opCBZW = 69;
  opADDW = 70;
  opSUBSXI = 71;
  opTBZ = 72;
  opLDRXR = 73;
  atUNDECODED = Int64(0) shl 56;
  atSTPX = Int64(1) shl 56;
  atMOVX = Int64(2) shl 56;
  atADDXI = Int64(3) shl 56;
  atNOP = Int64(4) shl 56;
  atORRW = Int64(5) shl 56;
  atANDSXI = Int64(6) shl 56;
  atANDSW = Int64(7) shl 56;
  atMADDX = Int64(8) shl 56;
  atCBNZW = Int64(9) shl 56;
  atSTRX = Int64(10) shl 56;
  atBCOND = Int64(11) shl 56;
  atSET = Int64(12) shl 56;
  atCSELW = Int64(13) shl 56;
  atCMPW = Int64(14) shl 56;
  atSTRW = Int64(15) shl 56;
  atSUBX = Int64(16) shl 56;
  atANDX = Int64(17) shl 56;
  atSUBSX = Int64(18) shl 56;
  atMRSTP = Int64(19) shl 56;
  atEORW = Int64(20) shl 56;
  atBLR = Int64(21) shl 56;
  atSYSTEM = Int64(22) shl 56;
  atANDSX = Int64(23) shl 56;
  atSVC = Int64(24) shl 56;
  atSLOWB = Int64(25) shl 56;
  atSUBSW = Int64(26) shl 56;
  atLSLWI = Int64(27) shl 56;
  atANDSWI = Int64(28) shl 56;
  atSUBSWI = Int64(29) shl 56;
  atADDWI = Int64(30) shl 56;
  atBR = Int64(31) shl 56;
  atUBFX = Int64(32) shl 56;
  atMOVW = Int64(33) shl 56;
  atLDRBR = Int64(34) shl 56;
  atB = Int64(35) shl 56;
  atLDRW = Int64(36) shl 56;
  atSLOWF = Int64(37) shl 56;
  atCMPX = Int64(38) shl 56;
  atCMPXI = Int64(39) shl 56;
  atBNE = Int64(40) shl 56;
  atBL = Int64(41) shl 56;
  atCBNZX = Int64(42) shl 56;
  atLDRH = Int64(43) shl 56;
  atSTRB = Int64(44) shl 56;
  atSTRH = Int64(45) shl 56;
  atSXTW = Int64(46) shl 56;
  atEORX = Int64(47) shl 56;
  atPAGEEND = Int64(48) shl 56;
  atORRX = Int64(49) shl 56;
  atANDW = Int64(50) shl 56;
  atTBNZ = Int64(51) shl 56;
  atLDRX = Int64(52) shl 56;
  atBEQ = Int64(53) shl 56;
  atADDXL = Int64(54) shl 56;
  atCMPWI = Int64(55) shl 56;
  atSLOW = Int64(56) shl 56;
  atADDX = Int64(57) shl 56;
  atANDWI = Int64(58) shl 56;
  atLSLXI = Int64(59) shl 56;
  atCSELX = Int64(60) shl 56;
  atCSINCW = Int64(61) shl 56;
  atSUBW = Int64(62) shl 56;
  atLDPXPOST = Int64(63) shl 56;
  atANDXI = Int64(64) shl 56;
  atLDRB = Int64(65) shl 56;
  atLDPX = Int64(66) shl 56;
  atCBZX = Int64(67) shl 56;
  atSTPXPRE = Int64(68) shl 56;
  atCBZW = Int64(69) shl 56;
  atADDW = Int64(70) shl 56;
  atSUBSXI = Int64(71) shl 56;
  atTBZ = Int64(72) shl 56;
  atLDRXR = Int64(73) shl 56;
// </generated numbers>
{$IFDEF COUNT_OPS}
  // <generated names>
  OpNames =
      'UNDECODED STPX MOVX ADDXI NOP ORRW ANDSXI ANDSW MADDX CBNZW STRX BCOND SET CSELW CMPW STRW SUBX ANDX SUBSX MRSTP EORW BLR SYSTEM ANDSX SVC SLOWB SUBSW LSLWI ANDSWI SUBSWI ADDWI BR UBFX MOVW LDRBR B LDRW SLOWF CMPX CMPXI BNE BL CBNZX LDRH STRB STRH SXTW EORX PAGEEND ORRX ANDW TBNZ LDRX BEQ ADDXL CMPWI SLOW ADDX ANDWI LSLXI CSELX CSINCW SUBW LDPXPOST ANDXI LDRB LDPX CBZX STPXPRE CBZW ADDW SUBSXI TBZ LDRXR';
// </generated names>
{$ENDIF}

{$IFDEF COUNT_OPS}
function OperationNames: string;
begin
  Result := OpNames;
end;
{$ENDIF}

procedure TCpu.MakeFlags(Kind: Integer; Left, Right: Int64);
begin
  if Kind = KindLogic then
    SetLogicFlags(Left, True)
  else if Kind <> KindFlags then
    AddFlags(Left, not Right, 1, Kind = KindWide);
end;

function TCpu.Holds(Code, Kind: Integer; Left, Right: Int64): Boolean;
begin
  var Test := Code shr 1;
  if (Kind = KindFlags) or (Kind = KindLogic) or (Test = 2) or (Test = 3) then
  begin
    MakeFlags(Kind, Left, Right);
    Exit(Condition(Code));
  end;
  if Test = 0 then
    Result := Left = Right
  else if Test = 1 then
    Result := UInt64(Left) >= UInt64(Right)
  else if Test = 4 then
    Result := UInt64(Left) > UInt64(Right)
  else if Test = 5 then
    Result := Left >= Right
  else if Test = 6 then
    Result := Left > Right
  else
    Exit(True);
  if (Code and 1) <> 0 then
    Result := not Result;
end;

function Pack(Operation: Int64; D, N, M: Integer; Imm: Int64): Int64;
begin
  Result := Operation or D or (Int64(N) shl 6) or (Int64(M) shl 12) or ((Imm and Low32) shl 24);
end;

function FitsImmediate(Value: Int64): Boolean;
begin
  Result := Value = Int64(Integer(Value));
end;

// The number of a register that is written: not XZR
function Written(R: Integer): Integer;
begin
  Result := R;
  if R = RegZero then
    Result := RegNowhere;
end;

function WrittenOrSP(R: Integer): Integer;
begin
  Result := R;
  if R = 31 then
    Result := RegSP;
end;

// What the loop runs for an instruction. The frequent forms have an operation of their own; the
// others keep the word, for the general code
function TCpu.Decode(W: Int64): Int64;
begin
  var Rd := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  var Rm := Integer((W shr 16) and 31);
  var Wide := (W and $80000000) <> 0;
  var Group := (W shr 25) and 15;
  Result := atSLOW or W;

  if (Group and 14) = 10 then
  begin
    Result := atSLOWB or W;
    if (W and $FFE0001F) = $D4000001 then
      Exit(atSVC or W);
    if (W and $7C000000) = $14000000 then
    begin
      Result := atB;
      if Wide then
        Result := atBL;
      Exit(Pack(Result, 0, 0, 0, SignExtend(W, 26)));
    end;
    if (W and $FF000010) = $54000000 then
    begin
      var Code := Integer(W and 15);
      Result := atBCOND;
      if Code = 0 then
        Result := atBEQ
      else if Code = 1 then
        Result := atBNE;
      Exit(Pack(Result, 0, 0, Code, SignExtend(W shr 5, 19)));
    end;
    if (W and $7E000000) = $34000000 then
    begin
      var IsNot := (W and $1000000) <> 0;
      if Wide and IsNot then
        Result := atCBNZX
      else if Wide then
        Result := atCBZX
      else if IsNot then
        Result := atCBNZW
      else
        Result := atCBZW;
      Exit(Pack(Result, 0, Rd, 0, SignExtend(W shr 5, 19)));
    end;
    if (W and $7E000000) = $36000000 then
    begin
      Result := atTBZ;
      if (W and $1000000) <> 0 then
        Result := atTBNZ;
      var Bit := Integer(((W shr 19) and 31) or ((W shr 26) and 32));
      Exit(Pack(Result, 0, Rd, Bit, SignExtend(W shr 5, 14)));
    end;
    if ((W and $FFFFFC1F) = $D61F0000) or ((W and $FFFFFC1F) = $D65F0000) then
      Exit(Pack(atBR, 0, Rn, 0, 0));
    if (W and $FFFFFC1F) = $D63F0000 then
      Exit(Pack(atBLR, 0, Rn, 0, 0));
    // HINT but WFI; DSB, DMB, ISB but CLREX
    if (((W and $FFFFF01F) = $D503201F) and (W <> $D503207F)) or
        (((W and $FFFFF01F) = $D503301F) and ((W and $E0) >= $80)) then
      Exit(atNOP);
    if (W and $FFFFFFE0) = $D53BD040 then
      Exit(Pack(atMRSTP, Written(Rd), 0, 0, 0));
    if ((W and $FFC00000) = $D5000000) or ((W and $FF000000) = $D4000000) or (W = $D69F03E0) then
      Exit(atSYSTEM or W);
    Exit;
  end;

  if (Group and 14) = 8 then
  begin
    var Kind := (W shr 23) and 7;
    var Op := (W shr 29) and 3;
    if Kind = 2 then
    begin
      // ADD, ADDS, SUB, SUBS (immediate)
      var Imm := (W shr 10) and $FFF;
      if (W and $400000) <> 0 then
        Imm := Imm shl 12;
      Rn := WrittenOrSP(Rn);
      if (Op and 1) = 0 then
      begin
        if Op = 2 then
          Imm := -Imm;
        Result := atADDWI;
        if Wide then
          Result := atADDXI;
        Exit(Pack(Result, WrittenOrSP(Rd), Rn, 0, Imm));
      end;
      if Op = 1 then
      begin
        // The same flags as the subtraction of the negative number, but not for 0
        if Imm = 0 then
          Exit(atSLOWF or W);
        Imm := -Imm;
      end;
      if Rd = 31 then
      begin
        Result := atCMPWI;
        if Wide then
          Result := atCMPXI;
      end
      else
      begin
        Result := atSUBSWI;
        if Wide then
          Result := atSUBSXI;
      end;
      Exit(Pack(Result, Rd, Rn, 0, Imm));
    end;
    if (Kind = 5) and ((Op = 0) or (Op = 2)) then
    begin
      // MOVN, MOVZ
      var Shift := Integer((W shr 21) and 3) * 16;
      var Imm := ((W shr 5) and $FFFF) shl Shift;
      if Op = 0 then
        Imm := not Imm;
      if not Wide then
        Imm := Imm and Low32;
      if FitsImmediate(Imm) and (Wide or (Shift <= 16)) then
        Exit(Pack(atSET, Written(Rd), 0, 0, Imm));
      Exit;
    end;
    if Kind <= 1 then
    begin
      // ADR, ADRP
      var Imm := SignExtend((((W shr 5) and $7FFFF) shl 2) or ((W shr 29) and 3), 21);
      if Wide then
        Imm := (PC and -4096) + (Imm shl 12)
      else
        Imm := PC + Imm;
      if FitsImmediate(Imm) then
        Exit(Pack(atSET, Written(Rd), 0, 0, Imm));
      Exit;
    end;
    var ImmR := Integer((W shr 16) and 63);
    var ImmS := Integer((W shr 10) and 63);
    var N := (W and $400000) <> 0;
    if Kind = 4 then
    begin
      // AND, ANDS (immediate)
      if Op = 3 then
        Result := atSLOWF or W;
      var Mask: Int64;
      if not BitMask(Ord(N), ImmR, ImmS, Mask) or (N and not Wide) then
        Exit;
      if not Wide then
        Mask := Int64(Integer(Mask));
      if not FitsImmediate(Mask) then
        Exit;
      if Op = 0 then
      begin
        Result := atANDWI;
        if Wide then
          Result := atANDXI;
        Exit(Pack(Result, WrittenOrSP(Rd), Rn, 0, Mask));
      end;
      if Op = 3 then
      begin
        Result := atANDSWI;
        if Wide then
          Result := atANDSXI;
        Exit(Pack(Result, Written(Rd), Rn, 0, Mask));
      end;
      Exit;
    end;
    if (Kind = 6) and (N = Wide) then
    begin
      if (Op = 0) and Wide and (ImmR = 0) and (ImmS = 31) then
        Exit(Pack(atSXTW, Written(Rd), Rn, 0, 0));
      if (Op <> 2) or (not Wide and ((ImmR > 31) or (ImmS > 31))) then
        Exit;
      if (ImmS >= ImmR) and (ImmS - ImmR < 63) then
        Exit(Pack(atUBFX, Written(Rd), Rn, ImmR, ImmS - ImmR + 1));
      if Wide and (ImmS + 1 = ImmR) then
        Exit(Pack(atLSLXI, Written(Rd), Rn, 0, 64 - ImmR));
      if not Wide and (ImmS + 1 = ImmR) then
        Exit(Pack(atLSLWI, Written(Rd), Rn, 0, 32 - ImmR));
    end;
    Exit;
  end;

  if (Group and 7) = 5 then
  begin
    var Op := (W shr 29) and 3;
    var Kind := (W shr 24) and 31;
    var Amount := Integer((W shr 10) and 63);
    if Kind = 10 then
    begin
      // The logical instructions
      if Op = 3 then
        Result := atSLOWF or W;
      if (W and $E0FC00) <> 0 then
        Exit;
      if (Op = 1) and (Rn = 31) then
        Result := atMOVW
      else if Op = 1 then
        Result := atORRW
      else if Op = 0 then
        Result := atANDW
      else if Op = 2 then
        Result := atEORW
      else
        Result := atANDSW;
      if Wide then
      begin
        if (Op = 1) and (Rn = 31) then
          Result := atMOVX
        else if Op = 1 then
          Result := atORRX
        else if Op = 0 then
          Result := atANDX
        else if Op = 2 then
          Result := atEORX
        else
          Result := atANDSX;
      end;
      Exit(Pack(Result, Written(Rd), Rn, Rm, 0));
    end;
    if Kind = 11 then
    begin
      // ADD, ADDS, SUB, SUBS (register)
      if (Op and 1) <> 0 then
        Result := atSLOWF or W;
      if Wide and ((W and $E00000) = 0) and (Op = 0) and (Amount <> 0) then
        Exit(Pack(atADDXL, Written(Rd), Rn, Rm, Amount));
      if ((W and $E0FC00) <> 0) or (Op = 1) then
        Exit;
      if Op = 0 then
        Result := atADDW
      else if Op = 2 then
        Result := atSUBW
      else if Rd = 31 then
        Result := atCMPW
      else
        Result := atSUBSW;
      if Wide then
      begin
        if Op = 0 then
          Result := atADDX
        else if Op = 2 then
          Result := atSUBX
        else if Rd = 31 then
          Result := atCMPX
        else
          Result := atSUBSX;
      end;
      Exit(Pack(Result, Written(Rd), Rn, Rm, 0));
    end;
    if Kind = 26 then
    begin
      // The carry, the conditional comparisons and selections
      Result := atSLOWF or W;
      var Code := Integer((W shr 12) and 15);
      if (W and $7FE00C00) = $1A800000 then
      begin
        Result := atCSELW;
        if Wide then
          Result := atCSELX;
      end
      else if (W and $FFE00C00) = $1A800400 then
        Result := atCSINCW
      else
        Exit;
      Exit(Pack(Result, Written(Rd), Rn, Rm, Code));
    end;
    if (W and $FFE08000) = $9B000000 then
      Exit(Pack(atMADDX, Written(Rd), Rn, Rm, (W shr 10) and 31));
    Exit;
  end;

  if (Group and 7) = 7 then
  begin
    // FCMP and FCSEL are among the scalar floating point instructions
    if (W and $7F000000) = $1E000000 then
      Result := atSLOWF or W;
    Exit;
  end;

  if (Group and 5) <> 4 then
    Exit;
  Rn := WrittenOrSP(Rn);
  var Size := Integer((W shr 30) and 3);
  if (W and $7E000000) = $28000000 then
  begin
    // LDP, STP of X registers
    if not Wide then
      Exit;
    var IsLoad := (W and $400000) <> 0;
    var Mode := (W shr 23) and 3;
    if (Mode = 2) and IsLoad then
      Result := atLDPX
    else if Mode = 2 then
      Result := atSTPX
    else if (Mode = 1) and IsLoad then
      Result := atLDPXPOST
    else if (Mode = 3) and not IsLoad then
      Result := atSTPXPRE
    else
      Exit;
    var Rt2 := Integer((W shr 10) and 31);
    if IsLoad then
    begin
      Rd := Written(Rd);
      Rt2 := Written(Rt2);
    end;
    Exit(Pack(Result, Rd, Rn, Rt2, SignExtend(W shr 15, 7) * 8));
  end;
  if (W and $3E000000) <> $38000000 then
    Exit;
  var Op := (W shr 22) and 3;
  if Op >= 2 then
    Exit;
  if ((W and $1200C00) = $200800) and (Op = 1) then
  begin
    // A register as the offset
    var Option := (W shr 13) and 7;
    if (Size = 0) and (Option = 3) then
      Exit(Pack(atLDRBR, Written(Rd), Rn, Rm, 0));
    if (Size = 3) and (Option = 3) then
      Exit(Pack(atLDRXR, Written(Rd), Rn, Rm, Integer((W shr 12) and 1) * 3));
    Exit;
  end;
  var Offset := ((W shr 10) and $FFF) shl Size;
  if (W and $1000000) = 0 then
  begin
    if (W and $200C00) <> 0 then
      Exit;
    Offset := SignExtend(W shr 12, 9);
  end;
  if Op = 1 then
  begin
    if Size = 3 then
      Result := atLDRX
    else if Size = 2 then
      Result := atLDRW
    else if Size = 1 then
      Result := atLDRH
    else
      Result := atLDRB;
    Exit(Pack(Result, Written(Rd), Rn, 0, Offset));
  end;
  if Size = 3 then
    Result := atSTRX
  else if Size = 2 then
    Result := atSTRW
  else if Size = 1 then
    Result := atSTRH
  else
    Result := atSTRB;
  Result := Pack(Result, Rd, Rn, 0, Offset);
end;

const
  // Not the address of an instruction (that of one may be negative)
  NoTarget: Int64 = 1;

// The instruction of this index in the words of a page
function Fetch(const Words: TArray<Int64>; Index: Int64): Int64;
begin
  Result := (Words[Index shr 1] shr ((Index and 1) shl 5)) and Low32;
end;

function TCpu.Run(Count: Integer): Boolean;
begin
  // Locals only in the loop: a register of the VM for each
  if (FlushEvery > 0) and (Instructions >= FNextFlush) then
  begin
    FMemory.FlushTlb;
    FNextFlush := Instructions + FlushEvery;
  end;
  var X := Self.X;
  var ReadTags := FMemory.ReadTags;
  var WriteTags := FMemory.WriteTags;
  var TlbPages := FMemory.TlbPages;
  var ExecTags := FMemory.ExecTags;
  var ExecPages := FMemory.ExecPages;
  var Limit := Int64(Count);
  var Done: Int64 := 0;
  var Kind := KindFlags;
  var Left: Int64 := 0;
  var Right: Int64 := 0;
  var IsCall := False;
  var Stopped := False;
  while (Done < Limit) and not Stopped do
  begin
    var Base := PC and -4096;
    if (PC and 3) <> 0 then
    begin
      MakeFlags(Kind, Left, Right);
      Kind := KindFlags;
      Faulted(TFaultKind.Alignment, 'no instruction at this address');
      Break;
    end;
    var CodePage := PC shr 12;
    var Physical: Integer;
    if ExecTags[CodePage and TlbMask] = CodePage then
      Physical := ExecPages[CodePage and TlbMask]
    else
    begin
      Physical := FMemory.MissExec(PC);
      if Physical < 0 then
      begin
        MakeFlags(Kind, Left, Right);
        Kind := KindFlags;
        Faulted(TFaultKind.Instruction, 'no instruction at this address');
        Break;
      end;
    end;
    var Memory := FMemory.Physical;
    var Words := Memory[Physical];
    var Pool := FMemory.Code;
    var Code := Pool[Physical];
    if Code = nil then
    begin
      SetLength(Code, 1025);
      Code[1024] := atPAGEEND;
      Pool[Physical] := Code;
    end;
    // The index of the next instruction in the page; K + I instructions have run
    var I := (PC and 4095) shr 2;
    var K := Done - I;
    var Target := NoTarget;
    var Missed := False;
    var Failed := False;
    var FaultKind := TFaultKind.Data;
    var Problem: string := '';
    try
      var Op := Code[I];
      while True do
      begin
        // <generated loop>
        I := I + 1;
        if Op >= atUBFX then
        begin
          if Op >= atBEQ then
          begin
            if Op < atADDX then
            begin
              if Op >= atSLOW then
              begin
                // SLOW
                PC := Base + (I shl 2) - 4;
                Slow(Op and Low32);
                Op := Code[I];
                Continue;
              end;
              if Op >= atCMPWI then
              begin
                // CMPWI
                Left := Int64(Integer(X[(Op shr 6) and 63]));
                Right := Integer(Op shr 24);
                Kind := KindNarrow;
                Op := Code[I];
                Continue;
              end;
              if Op >= atADDXL then
              begin
                // ADDXL
                X[Op and 63] := X[(Op shr 6) and 63] +
                    (X[(Op shr 12) and 63] shl Integer(Op shr 24));
                Op := Code[I];
                Continue;
              end;
              // BEQ
              if Kind <> KindFlags then
              begin
                if Left <> Right then
                begin
                  Op := Code[I];
                  Continue;
                end;
              end
              else if Flags and 4 = 0 then
              begin
                Op := Code[I];
                Continue;
              end;
              var Step := Integer(Op shr 24) - 1;
              I := I + Step;
              K := K - Step;
              if (I and -1024 <> 0) or (K + I >= Limit) then
                Break;
              Op := Code[I];
              Continue;
            end;
            if Op >= atLDPX then
            begin
              if Op < atCBZX then
              begin
                // LDPX
                var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
                if (A and 7 = 0) and (A and 4095 <> 4088) then
                begin
                  var Page := A shr 12;
                  var Way := Page and TlbMask;
                  if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
                  begin
                    Missed := True;
                    Break;
                  end;
                  var P := TlbPages[Way];
                  var At := (A and 4095) shr 3;
                  X[Op and 63] := P[At];
                  X[(Op shr 12) and 63] := P[At + 1];
                  Op := Code[I];
                  Continue;
                end;
                PC := Base + (I shl 2) - 4;
                Slow(Fetch(Words, I - 1));
                Op := Code[I];
                Continue;
              end;
              if Op >= atADDW then
              begin
                if Op >= atLDRXR then
                begin
                  // LDRXR
                  var A := X[(Op shr 6) and 63] + (X[(Op shr 12) and 63] shl Integer(Op shr 24));
                  if A and 7 = 0 then
                  begin
                    var Page := A shr 12;
                    var Way := Page and TlbMask;
                    if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
                    begin
                      Missed := True;
                      Break;
                    end;
                    X[Op and 63] := TlbPages[Way][(A and 4095) shr 3];
                    Op := Code[I];
                    Continue;
                  end;
                  X[Op and 63] := FMemory.Load64(A);
                  Op := Code[I];
                  Continue;
                end;
                if Op >= atTBZ then
                begin
                  // TBZ
                  if (X[(Op shr 6) and 63] shr ((Op shr 12) and 63)) and 1 = 0 then
                  begin
                    var Step := Integer(Op shr 24) - 1;
                    I := I + Step;
                    K := K - Step;
                    if (I and -1024 <> 0) or (K + I >= Limit) then
                      Break;
                    Op := Code[I];
                    Continue;
                  end;
                  Op := Code[I];
                  Continue;
                end;
                if Op >= atSUBSXI then
                begin
                  // SUBSXI
                  Left := X[(Op shr 6) and 63];
                  Right := Integer(Op shr 24);
                  Kind := KindWide;
                  X[Op and 63] := Left - Right;
                  Op := Code[I];
                  Continue;
                end;
                // ADDW
                X[Op and 63] := (X[(Op shr 6) and 63] + X[(Op shr 12) and 63]) and Low32;
                Op := Code[I];
                Continue;
              end;
              if Op >= atSTPXPRE then
              begin
                if Op >= atCBZW then
                begin
                  // CBZW
                  if X[(Op shr 6) and 63] and Low32 = 0 then
                  begin
                    var Step := Integer(Op shr 24) - 1;
                    I := I + Step;
                    K := K - Step;
                    if (I and -1024 <> 0) or (K + I >= Limit) then
                      Break;
                    Op := Code[I];
                    Continue;
                  end;
                  Op := Code[I];
                  Continue;
                end;
                // STPXPRE
                var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
                if (A and 7 = 0) and (A and 4095 <> 4088) then
                begin
                  var Page := A shr 12;
                  var Way := Page and TlbMask;
                  if (WriteTags[Way] <> Page) and not FMemory.MissWrite(A) then
                  begin
                    Missed := True;
                    Break;
                  end;
                  var P := TlbPages[Way];
                  var At := (A and 4095) shr 3;
                  P[At] := X[Op and 63];
                  P[At + 1] := X[(Op shr 12) and 63];
                  X[(Op shr 6) and 63] := A;
                  Op := Code[I];
                  Continue;
                end;
                PC := Base + (I shl 2) - 4;
                Slow(Fetch(Words, I - 1));
                Op := Code[I];
                Continue;
              end;
              // CBZX
              if X[(Op shr 6) and 63] = 0 then
              begin
                var Step := Integer(Op shr 24) - 1;
                I := I + Step;
                K := K - Step;
                if (I and -1024 <> 0) or (K + I >= Limit) then
                  Break;
                Op := Code[I];
                Continue;
              end;
              Op := Code[I];
              Continue;
            end;
            if Op < atLSLXI then
            begin
              if Op >= atANDWI then
              begin
                // ANDWI
                X[Op and 63] := X[(Op shr 6) and 63] and Integer(Op shr 24) and Low32;
                Op := Code[I];
                Continue;
              end;
              // ADDX
              X[Op and 63] := X[(Op shr 6) and 63] + X[(Op shr 12) and 63];
              Op := Code[I];
              Continue;
            end;
            if Op >= atANDXI then
            begin
              if Op >= atLDRB then
              begin
                // LDRB
                var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
                var Page := A shr 12;
                var Way := Page and TlbMask;
                if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
                begin
                  Missed := True;
                  Break;
                end;
                X[Op and 63] := (TlbPages[Way][(A and 4095) shr 3] shr ((A and 7) shl 3)) and 255;
                Op := Code[I];
                Continue;
              end;
              // ANDXI
              X[Op and 63] := X[(Op shr 6) and 63] and Integer(Op shr 24);
              Op := Code[I];
              Continue;
            end;
            if Op >= atCSINCW then
            begin
              if Op >= atLDPXPOST then
              begin
                // LDPXPOST
                var A := X[(Op shr 6) and 63];
                if (A and 7 = 0) and (A and 4095 <> 4088) then
                begin
                  var Page := A shr 12;
                  var Way := Page and TlbMask;
                  if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
                  begin
                    Missed := True;
                    Break;
                  end;
                  var P := TlbPages[Way];
                  var At := (A and 4095) shr 3;
                  X[Op and 63] := P[At];
                  X[(Op shr 12) and 63] := P[At + 1];
                  X[(Op shr 6) and 63] := A + Integer(Op shr 24);
                  Op := Code[I];
                  Continue;
                end;
                PC := Base + (I shl 2) - 4;
                Slow(Fetch(Words, I - 1));
                Op := Code[I];
                Continue;
              end;
              if Op >= atSUBW then
              begin
                // SUBW
                X[Op and 63] := (X[(Op shr 6) and 63] - X[(Op shr 12) and 63]) and Low32;
                Op := Code[I];
                Continue;
              end;
              // CSINCW
              if Holds(Integer(Op shr 24), Kind, Left, Right) then
                X[Op and 63] := X[(Op shr 6) and 63] and Low32
              else
                X[Op and 63] := (X[(Op shr 12) and 63] + 1) and Low32;
              Op := Code[I];
              Continue;
            end;
            if Op >= atCSELX then
            begin
              // CSELX
              if Holds(Integer(Op shr 24), Kind, Left, Right) then
                X[Op and 63] := X[(Op shr 6) and 63]
              else
                X[Op and 63] := X[(Op shr 12) and 63];
              Op := Code[I];
              Continue;
            end;
            // LSLXI
            X[Op and 63] := X[(Op shr 6) and 63] shl Integer(Op shr 24);
            Op := Code[I];
            Continue;
          end;
          if Op >= atCMPXI then
          begin
            if Op >= atLDRX then
            begin
              // LDRX
              var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
              if A and 7 = 0 then
              begin
                var Page := A shr 12;
                var Way := Page and TlbMask;
                if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
                begin
                  Missed := True;
                  Break;
                end;
                X[Op and 63] := TlbPages[Way][(A and 4095) shr 3];
                Op := Code[I];
                Continue;
              end;
              X[Op and 63] := FMemory.Load64(A);
              Op := Code[I];
              Continue;
            end;
            if Op < atBL then
            begin
              if Op >= atBNE then
              begin
                // BNE
                if Kind <> KindFlags then
                begin
                  if Left = Right then
                  begin
                    Op := Code[I];
                    Continue;
                  end;
                end
                else if Flags and 4 <> 0 then
                begin
                  Op := Code[I];
                  Continue;
                end;
                var Step := Integer(Op shr 24) - 1;
                I := I + Step;
                K := K - Step;
                if (I and -1024 <> 0) or (K + I >= Limit) then
                  Break;
                Op := Code[I];
                Continue;
              end;
              // CMPXI
              Left := X[(Op shr 6) and 63];
              Right := Integer(Op shr 24);
              Kind := KindWide;
              Op := Code[I];
              Continue;
            end;
            if Op < atCBNZX then
            begin
              // BL
              X[30] := Base + (I shl 2);
              var Step := Integer(Op shr 24) - 1;
              I := I + Step;
              K := K - Step;
              if (I and -1024 <> 0) or (K + I >= Limit) then
                Break;
              Op := Code[I];
              Continue;
            end;
            if Op >= atSTRH then
            begin
              if Op >= atTBNZ then
              begin
                // TBNZ
                if (X[(Op shr 6) and 63] shr ((Op shr 12) and 63)) and 1 <> 0 then
                begin
                  var Step := Integer(Op shr 24) - 1;
                  I := I + Step;
                  K := K - Step;
                  if (I and -1024 <> 0) or (K + I >= Limit) then
                    Break;
                  Op := Code[I];
                  Continue;
                end;
                Op := Code[I];
                Continue;
              end;
              if Op >= atSXTW then
              begin
                if Op >= atEORX then
                begin
                  if Op >= atANDW then
                  begin
                    // ANDW
                    X[Op and 63] := X[(Op shr 6) and 63] and X[(Op shr 12) and 63] and Low32;
                    Op := Code[I];
                    Continue;
                  end;
                  if Op >= atORRX then
                  begin
                    // ORRX
                    X[Op and 63] := X[(Op shr 6) and 63] or X[(Op shr 12) and 63];
                    Op := Code[I];
                    Continue;
                  end;
                  if Op >= atPAGEEND then
                  begin
                    // PAGEEND
                    // Not an instruction: what is behind the last one of the page
                    I := 1024;
                    Break;
                  end;
                  // EORX
                  X[Op and 63] := X[(Op shr 6) and 63] xor X[(Op shr 12) and 63];
                  Op := Code[I];
                  Continue;
                end;
                // SXTW
                X[Op and 63] := Int64(Integer(X[(Op shr 6) and 63]));
                Op := Code[I];
                Continue;
              end;
              // STRH
              var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
              FMemory.Store16(A, X[Op and 63]);
              Op := Code[I];
              Continue;
            end;
            if Op >= atLDRH then
            begin
              if Op >= atSTRB then
              begin
                // STRB
                var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
                FMemory.Store8(A, X[Op and 63]);
                Op := Code[I];
                Continue;
              end;
              // LDRH
              var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
              if A and 1 = 0 then
              begin
                var Page := A shr 12;
                var Way := Page and TlbMask;
                if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
                begin
                  Missed := True;
                  Break;
                end;
                X[Op and 63] := (TlbPages[Way][(A and 4095) shr 3] shr ((A and 6) shl 3)) and $FFFF;
                Op := Code[I];
                Continue;
              end;
              X[Op and 63] := FMemory.Load16(A);
              Op := Code[I];
              Continue;
            end;
            // CBNZX
            if X[(Op shr 6) and 63] <> 0 then
            begin
              var Step := Integer(Op shr 24) - 1;
              I := I + Step;
              K := K - Step;
              if (I and -1024 <> 0) or (K + I >= Limit) then
                Break;
              Op := Code[I];
              Continue;
            end;
            Op := Code[I];
            Continue;
          end;
          if Op >= atLDRW then
          begin
            if Op >= atCMPX then
            begin
              // CMPX
              Left := X[(Op shr 6) and 63];
              Right := X[(Op shr 12) and 63];
              Kind := KindWide;
              Op := Code[I];
              Continue;
            end;
            if Op >= atSLOWF then
            begin
              // SLOWF
              // It reads or sets the flags
              if Kind <> KindFlags then
              begin
                MakeFlags(Kind, Left, Right);
                Kind := KindFlags;
              end;
              PC := Base + (I shl 2) - 4;
              Slow(Op and Low32);
              Op := Code[I];
              Continue;
            end;
            // LDRW
            var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
            if A and 3 = 0 then
            begin
              var Page := A shr 12;
              var Way := Page and TlbMask;
              if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
              begin
                Missed := True;
                Break;
              end;
              X[Op and 63] := (TlbPages[Way][(A and 4095) shr 3] shr ((A and 4) shl 3)) and Low32;
              Op := Code[I];
              Continue;
            end;
            X[Op and 63] := FMemory.Load32(A);
            Op := Code[I];
            Continue;
          end;
          if Op >= atMOVW then
          begin
            if Op >= atB then
            begin
              // B
              var Step := Integer(Op shr 24) - 1;
              I := I + Step;
              K := K - Step;
              if (I and -1024 <> 0) or (K + I >= Limit) then
                Break;
              Op := Code[I];
              Continue;
            end;
            if Op >= atLDRBR then
            begin
              // LDRBR
              var A := X[(Op shr 6) and 63] + X[(Op shr 12) and 63];
              var Page := A shr 12;
              var Way := Page and TlbMask;
              if (ReadTags[Way] <> Page) and not FMemory.MissRead(A) then
              begin
                Missed := True;
                Break;
              end;
              X[Op and 63] := (TlbPages[Way][(A and 4095) shr 3] shr ((A and 7) shl 3)) and 255;
              Op := Code[I];
              Continue;
            end;
            // MOVW
            X[Op and 63] := X[(Op shr 12) and 63] and Low32;
            Op := Code[I];
            Continue;
          end;
          // UBFX
          // LSR, UBFX, UXTB, UXTH: (Op shr 12) and 63 is the shift, the immediate the width
          X[Op and 63] := (X[(Op shr 6) and 63] shr ((Op shr 12) and 63)) and
              ((Int64(1) shl Integer(Op shr 24)) - 1);
          Op := Code[I];
          Continue;
        end;
        if Op < atNOP then
        begin
          if Op >= atADDXI then
          begin
            // ADDXI
            X[Op and 63] := X[(Op shr 6) and 63] + Integer(Op shr 24);
            Op := Code[I];
            Continue;
          end;
          if Op < atMOVX then
          begin
            if Op >= atSTPX then
            begin
              // STPX
              var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
              if (A and 7 = 0) and (A and 4095 <> 4088) then
              begin
                var Page := A shr 12;
                var Way := Page and TlbMask;
                if (WriteTags[Way] <> Page) and not FMemory.MissWrite(A) then
                begin
                  Missed := True;
                  Break;
                end;
                var P := TlbPages[Way];
                var At := (A and 4095) shr 3;
                P[At] := X[Op and 63];
                P[At + 1] := X[(Op shr 12) and 63];
                Op := Code[I];
                Continue;
              end;
              PC := Base + (I shl 2) - 4;
              Slow(Fetch(Words, I - 1));
              Op := Code[I];
              Continue;
            end;
            // UNDECODED
            PC := Base + (I shl 2) - 4;
            Code[I - 1] := Decode(Fetch(Words, I - 1));
            I := I - 1;
            Op := Code[I];
            Continue;
          end;
          // MOVX
          X[Op and 63] := X[(Op shr 12) and 63];
          Op := Code[I];
          Continue;
        end;
        if Op >= atSET then
        begin
          if Op < atCSELW then
          begin
            // SET
            X[Op and 63] := Integer(Op shr 24);
            Op := Code[I];
            Continue;
          end;
          if Op >= atBR then
          begin
            // BR
            // BR, RET
            var T := X[(Op shr 6) and 63];
            if (T and -4096 <> Base) or (K + I >= Limit) then
            begin
              Target := T;
              Break;
            end;
            var J := (T and 4095) shr 2;
            K := K + I - J;
            I := J;
            Op := Code[I];
            Continue;
          end;
          if Op < atSUBX then
          begin
            if Op >= atSTRW then
            begin
              // STRW
              var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
              FMemory.Store32(A, X[Op and 63]);
              Op := Code[I];
              Continue;
            end;
            if Op >= atCMPW then
            begin
              // CMPW
              Left := Int64(Integer(X[(Op shr 6) and 63]));
              Right := Int64(Integer(X[(Op shr 12) and 63]));
              Kind := KindNarrow;
              Op := Code[I];
              Continue;
            end;
            // CSELW
            if Holds(Integer(Op shr 24), Kind, Left, Right) then
              X[Op and 63] := X[(Op shr 6) and 63] and Low32
            else
              X[Op and 63] := X[(Op shr 12) and 63] and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op >= atADDWI then
          begin
            // ADDWI
            X[Op and 63] := (X[(Op shr 6) and 63] + Integer(Op shr 24)) and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op < atANDX then
          begin
            // SUBX
            X[Op and 63] := X[(Op shr 6) and 63] - X[(Op shr 12) and 63];
            Op := Code[I];
            Continue;
          end;
          if Op < atEORW then
          begin
            if Op >= atMRSTP then
            begin
              // MRSTP
              X[Op and 63] := ThreadPointer;
              Op := Code[I];
              Continue;
            end;
            if Op >= atSUBSX then
            begin
              // SUBSX
              Left := X[(Op shr 6) and 63];
              Right := X[(Op shr 12) and 63];
              Kind := KindWide;
              X[Op and 63] := Left - Right;
              Op := Code[I];
              Continue;
            end;
            // ANDX
            X[Op and 63] := X[(Op shr 6) and 63] and X[(Op shr 12) and 63];
            Op := Code[I];
            Continue;
          end;
          if Op >= atSUBSWI then
          begin
            // SUBSWI
            Left := Int64(Integer(X[(Op shr 6) and 63]));
            Right := Integer(Op shr 24);
            Kind := KindNarrow;
            X[Op and 63] := (Left - Right) and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op >= atLSLWI then
          begin
            if Op >= atANDSWI then
            begin
              // ANDSWI
              Left := Int64(Integer(X[(Op shr 6) and 63] and Integer(Op shr 24)));
              Right := 0;
              Kind := KindLogic;
              X[Op and 63] := Left and Low32;
              Op := Code[I];
              Continue;
            end;
            // LSLWI
            X[Op and 63] := (X[(Op shr 6) and 63] shl Integer(Op shr 24)) and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op < atBLR then
          begin
            // EORW
            X[Op and 63] := (X[(Op shr 6) and 63] xor X[(Op shr 12) and 63]) and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op >= atSUBSW then
          begin
            // SUBSW
            Left := Int64(Integer(X[(Op shr 6) and 63]));
            Right := Int64(Integer(X[(Op shr 12) and 63]));
            Kind := KindNarrow;
            X[Op and 63] := (Left - Right) and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op >= atSYSTEM then
          begin
            if Op >= atSLOWB then
            begin
              // SLOWB
              // It sets PC
              PC := Base + (I shl 2) - 4;
              Branch(Op and Low32);
              Target := PC;
              Break;
            end;
            if Op >= atSVC then
            begin
              // SVC
              CallWord := Op and Low32;
              IsCall := True;
              Stopped := True;
              Break;
            end;
            if Op >= atANDSX then
            begin
              // ANDSX
              Left := X[(Op shr 6) and 63] and X[(Op shr 12) and 63];
              Right := 0;
              Kind := KindLogic;
              X[Op and 63] := Left;
              Op := Code[I];
              Continue;
            end;
            // SYSTEM
            // It may change what the loop holds in locals (the TLB, the exception level): then it leaves
            if Kind <> KindFlags then
            begin
              MakeFlags(Kind, Left, Right);
              Kind := KindFlags;
            end;
            PC := Base + (I shl 2) - 4;
            if SystemOp(Op and Low32) then
            begin
              Target := PC;
              Stopped := True;
              Break;
            end;
            Op := Code[I];
            Continue;
          end;
          // BLR
          Target := X[(Op shr 6) and 63];
          X[30] := Base + (I shl 2);
          Break;
        end;
        if Op >= atBCOND then
        begin
          // BCOND
          if Holds((Op shr 12) and 63, Kind, Left, Right) then
          begin
            var Step := Integer(Op shr 24) - 1;
            I := I + Step;
            K := K - Step;
            if (I and -1024 <> 0) or (K + I >= Limit) then
              Break;
            Op := Code[I];
            Continue;
          end;
          Op := Code[I];
          Continue;
        end;
        if Op >= atSTRX then
        begin
          // STRX
          var A := X[(Op shr 6) and 63] + Integer(Op shr 24);
          if A and 7 = 0 then
          begin
            var Page := A shr 12;
            var Way := Page and TlbMask;
            if (WriteTags[Way] <> Page) and not FMemory.MissWrite(A) then
            begin
              Missed := True;
              Break;
            end;
            TlbPages[Way][(A and 4095) shr 3] := X[Op and 63];
            Op := Code[I];
            Continue;
          end;
          FMemory.Store64(A, X[Op and 63]);
          Op := Code[I];
          Continue;
        end;
        if Op >= atORRW then
        begin
          if Op >= atCBNZW then
          begin
            // CBNZW
            if X[(Op shr 6) and 63] and Low32 <> 0 then
            begin
              var Step := Integer(Op shr 24) - 1;
              I := I + Step;
              K := K - Step;
              if (I and -1024 <> 0) or (K + I >= Limit) then
                Break;
              Op := Code[I];
              Continue;
            end;
            Op := Code[I];
            Continue;
          end;
          if Op >= atMADDX then
          begin
            // MADDX
            // The immediate is the number of the addend
            X[Op and 63] := X[Integer(Op shr 24)] + X[(Op shr 6) and 63] * X[(Op shr 12) and 63];
            Op := Code[I];
            Continue;
          end;
          if Op >= atANDSW then
          begin
            // ANDSW
            Left := Int64(Integer(X[(Op shr 6) and 63] and X[(Op shr 12) and 63]));
            Right := 0;
            Kind := KindLogic;
            X[Op and 63] := Left and Low32;
            Op := Code[I];
            Continue;
          end;
          if Op >= atANDSXI then
          begin
            // ANDSXI
            Left := X[(Op shr 6) and 63] and Integer(Op shr 24);
            Right := 0;
            Kind := KindLogic;
            X[Op and 63] := Left;
            Op := Code[I];
            Continue;
          end;
          // ORRW
          X[Op and 63] := (X[(Op shr 6) and 63] or X[(Op shr 12) and 63]) and Low32;
          Op := Code[I];
          Continue;
        end;
        // NOP
        Op := Code[I];
        Continue;
        // </generated loop>
      end;
    except
      on E: EGuestFault do
      begin
        Failed := True;
        Problem := E.Message;
        if E is EUndefinedFault then
          FaultKind := TFaultKind.Undefined
        else if E is EVectorFault then
          FaultKind := TFaultKind.Vector;
      end;
    end;
    Done := K + I;
    if Missed then
    begin
      // A fault or a device: the general code finds out
      PC := Base + (I shl 2) - 4;
      try
        LoadStore(Fetch(Words, I - 1));
        PC := PC + 4;
      except
        on E: EGuestFault do
        begin
          Failed := True;
          Problem := E.Message;
        end;
      end;
    end
    else if Target <> NoTarget then
      PC := Target
    else
      PC := Base + (I shl 2);
    if Failed then
    begin
      PC := Base + (I shl 2) - 4;
      MakeFlags(Kind, Left, Right);
      Kind := KindFlags;
      Faulted(FaultKind, Problem);
      Stopped := True;
    end;
  end;
  MakeFlags(Kind, Left, Right);
  Inc(Instructions, Done);
  Result := IsCall;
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
  Undefined(W);
end;

function TCpu.SystemOp(W: Int64): Boolean;
begin
  Result := False;
  var Rt := Integer(W and 31);
  if W = $D503207F then
    // WFI: a hint here
  else if (W and $FFFFF0FF) = $D503305F then
    Reservation := -1 // CLREX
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
end;

procedure TCpu.Faulted(Kind: TFaultKind; const Message: string);
begin
  raise EGuestFault.Create(Message);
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
    else if ((Group = 14) or (Group = 10)) and Wide then
    begin
      // UMULH, SMULH
      R := MultiplyHigh(A, B);
      if Group = 10 then
      begin
        if A < 0 then
          R := R - B;
        if B < 0 then
          R := R - A;
      end;
      if Rd <> 31 then
        X[Rd] := R;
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
    if Kind = 3 then
    begin
      // SDIV; the lowest number by -1 stays what it is
      var A := SignExtend(X[Rn], Bits);
      var B := SignExtend(X[Rm], Bits);
      if B = 0 then
        R := 0
      else if B = -1 then
        R := -A
      else
        R := A div B;
    end
    else if Kind = 2 then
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

function TCpu.LoadSized(Address: Int64; Size: Integer): Int64;
begin
  if Size = 3 then
    Result := FMemory.Load64(Address)
  else if Size = 2 then
    Result := FMemory.Load32(Address)
  else if Size = 1 then
    Result := FMemory.Load16(Address)
  else
    Result := FMemory.Load8(Address);
end;

procedure TCpu.StoreSized(Address: Int64; Size: Integer; Value: Int64);
begin
  if Size = 3 then
    FMemory.Store64(Address, Value)
  else if Size = 2 then
    FMemory.Store32(Address, Value)
  else if Size = 1 then
    FMemory.Store16(Address, Value)
  else
    FMemory.Store8(Address, Value);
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
    else if (W and $3B000000) = $18000000 then
      LoadLiteral(W)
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
    begin
      // LDTR, STTR: as LDUR and STUR
      if IsVector then
        Undefined(W);
      FMemory.BeginUnprivileged;
      try
        LoadStore(W and not $800);
      finally
        FMemory.EndUnprivileged;
      end;
      Exit;
    end;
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

// LDR and LDRSW from an address near PC
procedure TCpu.LoadLiteral(W: Int64);
begin
  var Rt := Integer(W and 31);
  var Op := Integer((W shr 30) and 3);
  var Address := PC + SignExtend((W shr 5) and $7FFFF, 19) * 4;
  if (W and $4000000) <> 0 then
  begin
    if Op = 3 then
      Undefined(W);
    LoadVector(Rt, 2 + Op, Address);
    Exit;
  end;
  if (Op = 3) or (Rt = 31) then
    Exit; // PRFM
  if Op = 1 then
    X[Rt] := FMemory.Load64(Address)
  else if Op = 2 then
    X[Rt] := SignExtend(FMemory.Load32(Address), 32)
  else
    X[Rt] := FMemory.Load32(Address);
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

// LD1 to LD4 and ST1 to ST4 of whole registers, LD1 and ST1 of one lane
procedure TCpu.Structures(W: Int64);
begin
  var Rt := Integer(W and 31);
  var Rn := Integer((W shr 5) and 31);
  if Rn = 31 then
    Rn := RegSP;
  var Quad := Integer((W shr 30) and 1);
  var IsLoad := (W and $400000) <> 0;
  var Address := X[Rn];
  var Bytes: Integer;
  if (W and $200000) <> 0 then
    Undefined(W);
  if (W and $1000000) <> 0 then
  begin
    // One lane. Its number is in Q, S and size, less the bits that the size of the lane takes
    var Op := (W shr 13) and 7;
    var Index := Quad * 8 + Integer((W shr 10) and 7);
    var Size := Integer(Op shr 1);
    if ((Op and 1) <> 0) or (Size = 3) then
      Undefined(W);
    if (Size = 2) and ((Index and 3) = 1) then
      Size := 3;
    if ((Size = 3) and ((Index and 7) <> 1)) or
        ((Size < 3) and ((Index and Integer(Ones(Size))) <> 0)) then
      Undefined(W);
    Index := Index shr Size;
    Bytes := 1 shl Size;
    if IsLoad then
    begin
      FLow := VLow[Rt];
      FHigh := VHigh[Rt];
      SetLane(Size, Index, LoadSized(Address, Size));
      Finish(Rt, 1);
    end
    else
      StoreSized(Address, Size, Lane(Rt, Size, Index));
  end
  else
  begin
    var Op := (W shr 12) and 15;
    var Count := 0;
    if Op = 7 then
      Count := 1
    else if Op = 10 then
      Count := 2
    else if Op = 6 then
      Count := 3
    else if Op = 2 then
      Count := 4;
    var RegisterSize := 3 + Quad;
    if Count > 0 then
      for var I := 0 to Count - 1 do
      begin
        var R := (Rt + I) and 31;
        if IsLoad then
          LoadVector(R, RegisterSize, Address + (Int64(I) shl RegisterSize))
        else
          StoreVector(R, RegisterSize, Address + (Int64(I) shl RegisterSize));
      end
    else
    begin
      // The lanes of 2, 3 or 4 registers by turns
      if Op = 8 then
        Count := 2
      else if Op = 4 then
        Count := 3
      else if Op = 0 then
        Count := 4
      else
        Undefined(W);
      var Size := Integer((W shr 10) and 3);
      if (Size = 3) and (Quad = 0) then
        Undefined(W);
      for var I := 0 to Count - 1 do
      begin
        var R := (Rt + I) and 31;
        FLow := 0;
        FHigh := 0;
        for var N := 0 to ((8 shl Quad) shr Size) - 1 do
        begin
          var At := Address + ((N * Count + I) shl Size);
          if IsLoad then
            SetLane(Size, N, LoadSized(At, Size))
          else
            StoreSized(At, Size, Lane(R, Size, N));
        end;
        if IsLoad then
          Finish(R, Quad);
      end;
    end;
    Bytes := Count shl RegisterSize;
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
  if (Op = 8) and U then
  begin
    // USHL: the low byte of each lane of Vm is a signed shift
    FLow := 0;
    FHigh := 0;
    for var I := 0 to ((8 shl Quad) shr Size) - 1 do
    begin
      var Shift := Integer(SignExtend(Lane(Rm, Size, I), 8));
      var A := Lane(Rn, Size, I);
      if (Shift >= 8 shl Size) or (Shift <= -(8 shl Size)) then
        A := 0
      else if Shift >= 0 then
        A := A shl Shift
      else
        A := A shr -Shift;
      SetLane(Size, I, A);
    end;
    Finish(Rd, Quad);
    Exit;
  end;
  // CMGT, CMHI, CMHS, UMAX, ADD, SUB, CMTST, CMEQ
  if not ((Op = 6) or ((Op = 7) and U) or (Op = 16) or (Op = 17) or
      ((Op = 12) and U and (Size < 3))) then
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
  else if ((Op = 9) or (Op = 10) or (Op = $28)) and ((Size < 3) or (Quad = 1)) then
  begin
    // CMEQ, CMLT, CMGE with zero
    for var I := 0 to Lanes - 1 do
    begin
      var V := Lane(Rn, Size, I);
      var Holds: Boolean;
      if Op = 9 then
        Holds := V = 0
      else if Op = $28 then
        Holds := SignExtend(V, 8 shl Size) >= 0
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
  Magnitude = $7FFFFFFFFFFFFFFF;

function IsNanBits(Bits: Int64): Boolean;
begin
  Result := (Bits and Magnitude) > Infinity_;
end;

// A register as the bits of a double (exact; a NaN keeps its payload and does not get quiet)
function TCpu.Widen(R: Integer; IsDouble: Boolean): Int64;
begin
  if IsDouble then
    Exit(VLow[R]);
  var Bits := VLow[R] and Low32;
  var Sign := (Bits shr 31) shl 63;
  var Exponent := (Bits shr 23) and 255;
  var Fraction := Bits and $7FFFFF;
  if Exponent = 255 then
    Exit(Sign or Infinity_ or (Fraction shl 29));
  if Exponent = 0 then
  begin
    if Fraction = 0 then
      Exit(Sign);
    // Subnormal: 2^-149 times the fraction
    var Shift := CountLeadingZeros(Fraction, 24);
    Exponent := 1 - Shift;
    Fraction := (Fraction shl Shift) and $7FFFFF;
  end;
  Result := Sign or ((Exponent + 896) shl 52) or (Fraction shl 29);
end;

// Puts a double into a register, rounded to a single (to nearest, even) unless IsDouble
procedure TCpu.PutFloat(R: Integer; Bits: Int64; IsDouble: Boolean);
begin
  VHigh[R] := 0;
  if IsDouble then
  begin
    VLow[R] := Bits;
    Exit;
  end;
  var Sign := (Bits shr 63) shl 31;
  var Exponent := Integer((Bits shr 52) and 2047) - 896;
  var Fraction := Bits and $FFFFFFFFFFFFF;
  if Exponent = 1151 then
  begin
    // Infinity or NaN
    VLow[R] := Sign or $7F800000 or (Fraction shr 29);
    Exit;
  end;
  var Shift := 29;
  if Exponent <= 0 then
  begin
    // The result is subnormal; the leading one counts as a part of the fraction
    Shift := 30 - Exponent;
    Fraction := Fraction or $10000000000000;
    Exponent := 0;
  end;
  if Shift > 54 then
  begin
    VLow[R] := Sign;
    Exit;
  end;
  var Value := (Int64(Exponent) shl 23) + (Fraction shr Shift);
  var Rest := Fraction and Ones(Shift);
  var Half := Int64(1) shl (Shift - 1);
  if (Rest > Half) or ((Rest = Half) and ((Value and 1) <> 0)) then
    Inc(Value); // it may carry into the exponent, up to infinity
  if Value > $7F800000 then
    Value := $7F800000;
  VLow[R] := Sign or Value;
end;

// The NaN that an operation on A and B gives, if one of them is a NaN
function PickNan(A, B: Int64; out Nan: Int64): Boolean;
begin
  Nan := 0;
  if IsNanBits(A) and ((A and QuietBit) = 0) then
    Nan := A or QuietBit
  else if IsNanBits(B) and ((B and QuietBit) = 0) then
    Nan := B or QuietBit
  else if IsNanBits(A) then
    Nan := A
  else if IsNanBits(B) then
    Nan := B
  else
    Exit(False);
  Result := True;
end;

// FMUL, FDIV, FADD, FSUB
function TCpu.Arithmetic(Op: Integer; A, B: Int64): Int64;
begin
  if PickNan(A, B, Result) then
    Exit;
  var A1 := A and Magnitude;
  var B1 := B and Magnitude;
  var Sign := (A xor B) and TopBit;
  if Op = 1 then
  begin
    if ((A1 = 0) and (B1 = 0)) or ((A1 = Infinity_) and (B1 = Infinity_)) then
      Exit(DefaultNan);
    if (A1 = Infinity_) or (B1 = 0) then
      Exit(Sign or Infinity_);
    Exit(FromDouble(ToDouble(A) / ToDouble(B)));
  end;
  if Op = 0 then
  begin
    if ((A1 = 0) and (B1 = Infinity_)) or ((A1 = Infinity_) and (B1 = 0)) then
      Exit(DefaultNan);
    Exit(FromDouble(ToDouble(A) * ToDouble(B)));
  end;
  if Op = 3 then
    B := B xor TopBit;
  if (A1 = Infinity_) and (B1 = Infinity_) and (A <> B) then
    Exit(DefaultNan);
  Result := FromDouble(ToDouble(A) + ToDouble(B));
end;

// FCMP
procedure TCpu.Compare(A, B: Int64);
begin
  if IsNanBits(A) or IsNanBits(B) then
    Flags := 3
  else if (A = B) or (((A or B) and Magnitude) = 0) then
    Flags := 6
  else if ToDouble(A) < ToDouble(B) then
    Flags := 8
  else
    Flags := 2;
end;

// The FRINT instructions. Mode: 0 to nearest, even; 1 up; 2 down; 3 to zero; 4 to nearest, away
function RoundBits(Bits: Int64; Mode: Integer): Int64;
begin
  if IsNanBits(Bits) then
    Exit(Bits or QuietBit);
  var Exponent := Integer((Bits shr 52) and 2047) - 1023;
  if Exponent >= 52 then
    Exit(Bits);
  var Sign := Bits and TopBit;
  var Value := Bits and Magnitude;
  if Value = 0 then
    Exit(Bits);
  var Up := ((Mode = 1) and (Sign = 0)) or ((Mode = 2) and (Sign <> 0));
  if Exponent < 0 then
  begin
    // Below 1: the result is 0 or 1
    var Half := $3FE0000000000000;
    if Up or ((Mode = 0) and (Value > Half)) or ((Mode = 4) and (Value >= Half)) then
      Exit(Sign or $3FF0000000000000);
    Exit(Sign);
  end;
  var Unit_ := Int64(1) shl (52 - Exponent);
  var Rest := Value and (Unit_ - 1);
  Value := Value - Rest;
  if Rest <> 0 then
  begin
    var Double_ := Rest * 2;
    var IsOdd := (Value and Unit_) <> 0;
    if Exponent = 0 then
      IsOdd := True; // the one is not in the fraction
    if Up or ((Mode = 4) and (Double_ >= Unit_)) or
        ((Mode = 0) and ((Double_ > Unit_) or ((Double_ = Unit_) and IsOdd))) then
      Value := Value + Unit_;
  end;
  Result := Sign or Value;
end;

// FCVTZS, FCVTZU: to zero, and to the nearest number that there is
function ToInteger(Bits: Int64; IsSigned: Boolean; Size: Integer): Int64;
begin
  if IsNanBits(Bits) then
    Exit(0);
  var Exponent := Integer((Bits shr 52) and 2047) - 1023;
  if Exponent < 0 then
    Exit(0);
  var IsNegative := Bits < 0;
  if IsNegative and not IsSigned then
    Exit(0);
  var Limit := Size;
  if IsSigned then
    Dec(Limit);
  if Exponent >= Limit then
  begin
    if IsNegative then
      Exit(Int64(-1) shl Limit);
    Exit(Ones(Limit));
  end;
  Result := (Bits and $FFFFFFFFFFFFF) or $10000000000000;
  if Exponent >= 52 then
    Result := Result shl (Exponent - 52)
  else
    Result := Result shr (52 - Exponent);
  if IsNegative then
    Result := -Result;
end;

// Scalars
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
    PutFloat(Rd, FromDouble(VLow[Rn]), True);
    Exit;
  end;
  if ((W and $7F000000) <> $1E000000) or ((W and $A00000) <> $200000) then
    Undefined(W);
  var IsDouble := (W and $400000) <> 0;
  var Wide := (W and $80000000) <> 0;
  if (W and $FC00) = 0 then
  begin
    // To and from the general registers
    var Bits := 32;
    if Wide then
      Bits := 64;
    var Op := Rm;
    if (Op = 6) and (IsDouble = Wide) then
    begin
      // FMOV to a general register
      if Rd <> 31 then
        X[Rd] := VLow[Rn] and Ones(Bits);
    end
    else if (Op = 7) and (IsDouble = Wide) then
    begin
      VLow[Rd] := X[Rn] and Ones(Bits);
      VHigh[Rd] := 0;
    end
    else if (Op = 24) or (Op = 25) then
    begin
      var R := ToInteger(Widen(Rn, IsDouble), Op = 24, Bits) and Ones(Bits);
      if Rd <> 31 then
        X[Rd] := R;
    end
    else if ((Op = 2) or (Op = 3)) and IsDouble then
    begin
      // SCVTF, UCVTF
      if Op = 2 then
        PutFloat(Rd, FromDouble(SignExtend(X[Rn], Bits)), True)
      else
        PutFloat(Rd, FromDouble(UInt64(X[Rn] and Ones(Bits))), True);
    end
    else
      Undefined(W);
    Exit;
  end;
  if Wide then
    Undefined(W);
  if (W and $1FE0) = $1000 then
  begin
    // FMOV (immediate): a sign, 3 bits of exponent and 4 of fraction
    var Imm := (W shr 13) and 255;
    var Bits := ((Imm shr 7) shl 63) or ((Imm and $3F) shl 48);
    if (Imm and $40) <> 0 then
      Bits := Bits or $3FC0000000000000
    else
      Bits := Bits or $4000000000000000;
    PutFloat(Rd, Bits, IsDouble);
    Exit;
  end;
  var A := Widen(Rn, IsDouble);
  if (W and $7C00) = $4000 then
  begin
    // One source
    var Op := Integer((W shr 15) and 63);
    if Op <= 2 then
    begin
      // FMOV, FABS, FNEG: not arithmetic, a NaN stays as it is
      var Top := TopBit;
      var Bits := VLow[Rn];
      if not IsDouble then
      begin
        Top := $80000000;
        Bits := Bits and Low32;
      end;
      if Op = 1 then
        Bits := Bits and not Top
      else if Op = 2 then
        Bits := Bits xor Top;
      VLow[Rd] := Bits;
      VHigh[Rd] := 0;
    end
    else if Op = 3 then
    begin
      // FSQRT
      if IsNanBits(A) then
        A := A or QuietBit
      else if (A < 0) and (A <> TopBit) then
        A := DefaultNan
      else if (A <> TopBit) and (A <> Infinity_) then
        A := FromDouble(Sqrt(ToDouble(A)));
      PutFloat(Rd, A, IsDouble);
    end
    else if ((Op = 4) and IsDouble) or ((Op = 5) and not IsDouble) then
    begin
      // FCVT between the two
      if IsNanBits(A) then
        A := A or QuietBit;
      PutFloat(Rd, A, not IsDouble);
    end
    else if (Op >= 8) and (Op <= 12) then
      PutFloat(Rd, RoundBits(A, Op - 8), IsDouble)
    else if Op = 14 then
      PutFloat(Rd, RoundBits(A, 0), IsDouble) // FRINTX
    else
      Undefined(W);
    Exit;
  end;
  var B := Widen(Rm, IsDouble);
  if (W and $FC07) = $2000 then
  begin
    // FCMP, FCMPE
    if (W and $8) <> 0 then
      B := 0;
    Compare(A, B);
  end
  else if ((W and $C00) = $800) and ((W and $F000) <= $3000) then
    PutFloat(Rd, Arithmetic(Integer((W shr 12) and 15), A, B), IsDouble)
  else if (W and $C00) = $C00 then
  begin
    // FCSEL
    var R := VLow[Rm];
    if Condition(Integer((W shr 12) and 15)) then
      R := VLow[Rn];
    if not IsDouble then
      R := R and Low32;
    VLow[Rd] := R;
    VHigh[Rd] := 0;
  end
  else
    Undefined(W);
end;

end.
