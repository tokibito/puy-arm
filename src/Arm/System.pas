unit Arm.System;

// The CPU as a kernel sees it: EL1 and EL0, the system registers and exceptions. The model is that
// of a Cortex-A53 (ARMv8.0) without EL2, EL3 and AArch32.

{$R-}
{$Q-}

interface

uses
  Arm.Cpu,
  Arm.Memory,
  Arm.Mmu;

type
  // What HVC calls: the firmware
  TFirmware = reference to procedure;

  TSystemCpu = class(TCpu)
  private
    FSystem: TSystemMemory;
    FLevel: Integer;
    // PSTATE.SP: whether SP is that of the level, not SP_EL0
    FOwnStack: Boolean;
    // The stack pointers that are not in X[RegSP]
    FStacks: TArray<Int64>;
    // The registers that only keep their value, by RegisterKey; FKinds says which exist
    FValues: TArray<Int64>;
    FKinds: TArray<Byte>;
    procedure Define(Op0, Op1, CRn, CRm, Op2: Integer; Kind: Byte; Value: Int64);
    procedure SelectStack(Level: Integer; Own: Boolean);
    // EL0 may not run this instruction for a system register
    procedure Trap(W: Int64; Rt: Integer);
    function Operate(W: Int64; Key, Rt: Integer): Boolean;
    function Return(W: Int64): Boolean;
    function ReadRegister(W: Int64; Key: Integer): Int64;
    function WriteRegister(W: Int64; Key: Integer; Value: Int64): Boolean;
    procedure UpdateVectorTrap;
    function State: Int64;
  protected
    procedure Undefined(W: Int64); override;
    function SystemOp(W: Int64): Boolean; override;
    procedure Faulted(Kind: TFaultKind; const Message: string); override;
  public
    // The masks of PSTATE: D, A, I, F in bits 3 to 0
    Masks: Integer;
    // Whether WFI stopped the CPU
    Waiting: Boolean;
    // An interrupt is waiting to be taken (the interrupt controller sets it)
    Interrupt: Boolean;
    Firmware: TFirmware;
    constructor Create(AMemory: TSystemMemory);
    // Takes an exception to EL1. Offset: 0 synchronous, $80 IRQ; ReturnTo goes to ELR_EL1
    procedure Enter(Offset, ReturnTo: Int64);
    procedure EnterWith(Syndrome, ReturnTo: Int64);
    procedure SystemCall;
    property Level: Integer read FLevel;
  end;

implementation

uses
  System.SysUtils;

const
  // The kinds of FKinds
  KindNone = 0;
  KindPlain = 1; // keeps what is written
  KindFixed = 2; // writing is undefined
  KindSpecial = 3; // ReadRegister and WriteRegister know it

  // RegisterKey of the registers with a meaning here
  KeySCTLR = $4080;
  KeyCPACR = $4082;
  KeyTTBR0 = $4100;
  KeyTTBR1 = $4101;
  KeyTCR = $4102;
  KeySPSR = $4200;
  KeyELR = $4201;
  KeySP0 = $4208;
  KeySPSel = $4210;
  KeyCurrentEL = $4212;
  KeyESR = $4290;
  KeyFAR = $4300;
  KeyPAR = $43A0;
  KeyVBAR = $4600;
  KeyNZCV = $5A10;
  KeyDAIF = $5A11;
  KeyTPIDR = $5E82;

function RegisterKey(Op0, Op1, CRn, CRm, Op2: Integer): Integer;
begin
  Result := ((Op0 and 1) shl 14) or (Op1 shl 11) or (CRn shl 7) or (CRm shl 3) or Op2;
end;

constructor TSystemCpu.Create(AMemory: TSystemMemory);
begin
  inherited Create(AMemory);
  FSystem := AMemory;
  FStacks := [0, 0];
  SetLength(FValues, $8000);
  SetLength(FKinds, $8000);
  FLevel := 1;
  FOwnStack := True;
  Masks := 15;
  FVectorTrap := True;

  // The identification registers: what is not here reads as zero
  for var CRm := 1 to 7 do
    for var Op2 := 0 to 7 do
      Define(3, 0, 0, CRm, Op2, KindFixed, 0);
  Define(3, 0, 0, 0, 0, KindFixed, $410FD034); // MIDR
  Define(3, 0, 0, 0, 5, KindFixed, $80000000); // MPIDR
  Define(3, 0, 0, 0, 6, KindFixed, 0); // REVIDR
  Define(3, 0, 0, 4, 0, KindFixed, $11); // ID_AA64PFR0: EL0 and EL1 in AArch64, FP, SIMD
  Define(3, 0, 0, 5, 0, KindFixed, $10305106); // ID_AA64DFR0
  Define(3, 0, 0, 7, 0, KindFixed, $0F000022); // ID_AA64MMFR0: 40 bits, ASID of 16, 4 KiB only
  Define(3, 3, 0, 0, 1, KindFixed, $84448004); // CTR_EL0
  Define(3, 3, 0, 0, 7, KindFixed, 4); // DCZID_EL0: 64 bytes

  Define(3, 0, 1, 0, 0, KindSpecial, $00C50838); // SCTLR
  Define(3, 0, 1, 0, 1, KindPlain, 0); // ACTLR
  Define(3, 0, 1, 0, 2, KindSpecial, 0); // CPACR
  Define(3, 0, 2, 0, 0, KindSpecial, 0); // TTBR0
  Define(3, 0, 2, 0, 1, KindSpecial, 0); // TTBR1
  Define(3, 0, 2, 0, 2, KindSpecial, 0); // TCR
  Define(3, 0, 4, 0, 0, KindPlain, 0); // SPSR
  Define(3, 0, 4, 0, 1, KindPlain, 0); // ELR
  Define(3, 0, 4, 1, 0, KindSpecial, 0); // SP_EL0
  Define(3, 0, 4, 2, 0, KindSpecial, 0); // SPSel
  Define(3, 0, 4, 2, 2, KindSpecial, 0); // CurrentEL
  Define(3, 0, 5, 1, 0, KindPlain, 0); // AFSR0
  Define(3, 0, 5, 1, 1, KindPlain, 0); // AFSR1
  Define(3, 0, 5, 2, 0, KindPlain, 0); // ESR
  Define(3, 0, 6, 0, 0, KindPlain, 0); // FAR
  Define(3, 0, 7, 4, 0, KindPlain, 0); // PAR
  Define(3, 0, 10, 2, 0, KindPlain, 0); // MAIR
  Define(3, 0, 10, 3, 0, KindPlain, 0); // AMAIR
  Define(3, 0, 12, 0, 0, KindPlain, 0); // VBAR
  Define(3, 0, 13, 0, 1, KindPlain, 0); // CONTEXTIDR
  Define(3, 0, 13, 0, 4, KindPlain, 0); // TPIDR_EL1
  Define(3, 0, 14, 1, 0, KindPlain, 0); // CNTKCTL
  Define(3, 3, 4, 2, 0, KindSpecial, 0); // NZCV
  Define(3, 3, 4, 2, 1, KindSpecial, 0); // DAIF
  Define(3, 3, 4, 4, 0, KindPlain, 0); // FPCR
  Define(3, 3, 4, 4, 1, KindPlain, 0); // FPSR
  Define(3, 3, 13, 0, 2, KindSpecial, 0); // TPIDR_EL0
  Define(3, 3, 13, 0, 3, KindPlain, 0); // TPIDRRO_EL0
  Define(2, 0, 0, 2, 2, KindPlain, 0); // MDSCR
  Define(2, 0, 1, 0, 4, KindPlain, 0); // OSLAR
  Define(2, 0, 1, 3, 4, KindPlain, 0); // OSDLR
end;

procedure TSystemCpu.Define(Op0, Op1, CRn, CRm, Op2: Integer; Kind: Byte; Value: Int64);
begin
  var Key := RegisterKey(Op0, Op1, CRn, CRm, Op2);
  FKinds[Key] := Kind;
  FValues[Key] := Value;
end;

procedure TSystemCpu.SelectStack(Level: Integer; Own: Boolean);
begin
  FStacks[Ord(FOwnStack and (FLevel = 1))] := X[RegSP];
  FLevel := Level;
  FOwnStack := Own;
  X[RegSP] := FStacks[Ord(Own and (Level = 1))];
end;

procedure TSystemCpu.UpdateVectorTrap;
begin
  var Rights := (FValues[KeyCPACR] shr 20) and 3;
  FVectorTrap := (Rights <> 3) and ((FLevel = 0) or (Rights <> 1));
end;

// PSTATE as SPSR_EL1 holds it
function TSystemCpu.State: Int64;
begin
  Result := (Int64(Flags) shl 28) or (Masks shl 6) or (FLevel shl 2);
  if FOwnStack and (FLevel = 1) then
    Result := Result or 1;
end;

procedure TSystemCpu.Enter(Offset, ReturnTo: Int64);
begin
  FValues[KeySPSR] := State;
  FValues[KeyELR] := ReturnTo;
  if FLevel = 0 then
    Offset := Offset + $400
  else if FOwnStack then
    Offset := Offset + $200;
  PC := (FValues[KeyVBAR] and -2048) + Offset;
  SelectStack(1, True);
  FSystem.SetLevel(1);
  Masks := 15;
  Reservation := -1;
  Waiting := False;
  UpdateVectorTrap;
end;

procedure TSystemCpu.EnterWith(Syndrome, ReturnTo: Int64);
begin
  FValues[KeyESR] := Syndrome or $2000000; // IL
  Enter(0, ReturnTo);
end;

procedure TSystemCpu.SystemCall;
begin
  EnterWith((Int64($15) shl 26) or ((CallWord shr 5) and $FFFF), PC);
end;

procedure TSystemCpu.Undefined(W: Int64);
begin
  if W shr 16 = 0 then
    raise EUndefinedFault.Create('UDF');
  inherited Undefined(W);
end;

procedure TSystemCpu.Faulted(Kind: TFaultKind; const Message: string);
begin
  // The classes of exceptions from EL0; those from EL1 are one more
  var Same := Ord(FLevel = 1);
  if Kind = TFaultKind.Undefined then
    EnterWith(0, PC)
  else if Kind = TFaultKind.Vector then
    EnterWith((Int64(7) shl 26) or $1E00000, PC)
  else if Kind = TFaultKind.Alignment then
  begin
    FValues[KeyFAR] := PC;
    EnterWith(Int64($22) shl 26, PC);
  end
  else
  begin
    FValues[KeyFAR] := FSystem.FaultAddress;
    var Syndrome := Int64($24 + Same) shl 26;
    if Kind = TFaultKind.Instruction then
      Syndrome := Int64($20 + Same) shl 26
    else if FSystem.FaultStore then
      Syndrome := Syndrome or $40;
    EnterWith(Syndrome or FSystem.FaultStatus, PC);
  end;
end;

function TSystemCpu.Return(W: Int64): Boolean;
begin
  if FLevel = 0 then
    raise EUndefinedFault.Create('ERET');
  var Saved := FValues[KeySPSR];
  var Mode := Saved and 31;
  if (Mode <> 0) and (Mode <> 4) and (Mode <> 5) then
    raise EUnimplemented.Create(Format('ERET to the mode %d', [Mode]));
  Flags := Integer((Saved shr 28) and 15);
  Masks := Integer((Saved shr 6) and 15);
  PC := FValues[KeyELR];
  SelectStack(Integer(Mode shr 2), Mode = 5);
  FSystem.SetLevel(FLevel);
  Reservation := -1;
  UpdateVectorTrap;
  Result := True;
end;

function TSystemCpu.ReadRegister(W: Int64; Key: Integer): Int64;
begin
  if Key = KeySP0 then
  begin
    if not FOwnStack then
      raise EUndefinedFault.Create('SP_EL0');
    Result := FStacks[0];
  end
  else if Key = KeySPSel then
    Result := Ord(FOwnStack)
  else if Key = KeyCurrentEL then
    Result := FLevel shl 2
  else if Key = KeyNZCV then
    Result := Int64(Flags) shl 28
  else if Key = KeyDAIF then
    Result := Masks shl 6
  else if Key = KeyTPIDR then
    Result := ThreadPointer
  else
    Result := FValues[Key];
end;

// True: the loop has to begin again
function TSystemCpu.WriteRegister(W: Int64; Key: Integer; Value: Int64): Boolean;
begin
  Result := False;
  if Key = KeySP0 then
  begin
    if not FOwnStack then
      raise EUndefinedFault.Create('SP_EL0');
    FStacks[0] := Value;
    Exit;
  end;
  if Key = KeyTPIDR then
    ThreadPointer := Value
  else if Key = KeyNZCV then
    Flags := Integer((Value shr 28) and 15)
  else if Key = KeyDAIF then
  begin
    Masks := Integer((Value shr 6) and 15);
    Exit(Interrupt);
  end
  else if Key = KeySPSel then
    SelectStack(FLevel, Value and 1 <> 0)
  else if Key = KeyCPACR then
  begin
    FValues[Key] := Value;
    UpdateVectorTrap;
  end
  else if (Key = KeyTTBR0) or (Key = KeyTTBR1) then
  begin
    // The ASID is in the upper bits of one of them. The TLB does not know it: a change drops what
    // is not global
    if Value = FValues[Key] then
      Exit;
    var SameTable := (Value xor FValues[Key]) and $FFFFFFFFFFFE = 0;
    FValues[Key] := Value;
    if Key = KeyTTBR0 then
      FSystem.Ttbr0 := Value and $FFFFFFFFFFFE
    else
      FSystem.Ttbr1 := Value and $FFFFFFFFFFFE;
    if (Key = KeyTTBR0) or SameTable then
      FSystem.FlushLow
    else
      FSystem.FlushTlb;
    Exit(True);
  end
  else if (Key = KeySCTLR) or (Key = KeyTCR) then
  begin
    FValues[Key] := Value;
    if Key = KeyTCR then
      FSystem.Tcr := Value
    else
      FSystem.Enabled := Value and 1 <> 0;
    FSystem.FlushTlb;
    Exit(True);
  end
  else
    Undefined(W);
end;

procedure TSystemCpu.Trap(W: Int64; Rt: Integer);
begin
  var Op0 := (W shr 19) and 3;
  var Op1 := (W shr 16) and 7;
  var CRn := (W shr 12) and 15;
  var CRm := (W shr 8) and 15;
  var Op2 := (W shr 5) and 7;
  EnterWith(
    (Int64($18) shl 26) or (Op0 shl 20) or (Op2 shl 17) or (Op1 shl 14) or (CRn shl 10) or
        (Rt shl 5) or (CRm shl 1) or ((W shr 21) and 1),
    PC
  );
end;

// SYS: caches, the TLB and address translation. True: the loop has to begin again
function TSystemCpu.Operate(W: Int64; Key, Rt: Integer): Boolean;
begin
  Result := False;
  var Op1 := (Key shr 11) and 7;
  var CRn := (Key shr 7) and 15;
  var CRm := (Key shr 3) and 15;
  var Op2 := Key and 7;
  var Value := X[Rt];
  if (FLevel = 0) and (Op1 <> 3) then
    raise EUndefinedFault.Create('SYS');
  if (CRn = 7) and (Op1 = 3) and (CRm = 4) and (Op2 = 1) then
    ZeroBlock(Value) // DC ZVA
  else if (CRn = 7) and (Op1 = 3) and (CRm = 5) and (Op2 = 1) then
  begin
    FSystem.FlushCodeAt(Value); // IC IVAU
    Result := True;
  end
  else if (CRn = 7) and (Op1 = 0) and ((CRm = 1) or (CRm = 5)) and (Op2 = 0) then
  begin
    FSystem.FlushCode; // IC IALLU, IC IALLUIS
    Result := True;
  end
  else if (CRn = 7) and (Op1 = 0) and (CRm = 8) and (Op2 <= 3) then
  begin
    // AT S1E1R, S1E1W, S1E0R, S1E0W
    var Access := TAccess.Load;
    if Op2 and 1 <> 0 then
      Access := TAccess.Store;
    var Found := FSystem.Translate(Value, Access, 1 - (Op2 shr 1));
    if Found >= 0 then
      FValues[KeyPAR] := (Found and $FFFFFFFFF000) or $800
    else
      FValues[KeyPAR] := (FSystem.FaultStatus shl 1) or $801;
  end
  else if (CRn = 7) and ((Op1 = 0) or (Op1 = 3)) and (CRm in [6, 10, 11, 14]) then
    // DC by address or by set: the caches are not modelled
  else if (CRn = 8) and (Op1 = 0) and ((CRm = 3) or (CRm = 7)) then
  begin
    if (Op2 = 0) then
      FSystem.FlushTlb // VMALLE1
    else if Op2 = 2 then
      FSystem.FlushLow // ASIDE1
    else if (Op2 = 1) or (Op2 = 3) or (Op2 = 5) or (Op2 = 7) then
    begin
      // VAE1, VAAE1, VALE1, VAALE1: bits 55 to 12 of the address
      var Page := Value and $FFFFFFFFFFF;
      if (Page shr 43) <> 0 then
        Page := Page or $FF00000000000;
      FSystem.FlushPage(Page);
    end
    else
      Undefined(W);
    Result := True;
  end
  else
    Undefined(W);
end;

function TSystemCpu.SystemOp(W: Int64): Boolean;
begin
  Result := False;
  var Rt := Integer(W and 31);
  if W = $D69F03E0 then
    Exit(Return(W));
  if W = $D503207F then
  begin
    // WFI
    PC := PC + 4;
    Waiting := not Interrupt;
    Exit(True);
  end;
  if (W and $FFFFF0FF) = $D503305F then
  begin
    Reservation := -1; // CLREX
    Exit;
  end;
  if (W and $FFE0001F) = $D4000002 then
  begin
    // HVC
    if FLevel = 0 then
      raise EUndefinedFault.Create('HVC');
    PC := PC + 4;
    Firmware();
    Exit(True);
  end;
  if (W and $FFE0001F) = $D4200000 then
  begin
    // BRK
    EnterWith((Int64($3C) shl 26) or ((W shr 5) and $FFFF), PC);
    Exit(True);
  end;
  if (W and $FFC00000) <> $D5000000 then
    Undefined(W);

  if (W and $FFF8F01F) = $D500401F then
  begin
    // MSR (immediate)
    var Which := (((W shr 16) and 7) shl 3) or ((W shr 5) and 7);
    var Value := Integer((W shr 8) and 15);
    if (Which <> 5) and (Which <> $1E) and (Which <> $1F) then
      Undefined(W);
    if FLevel = 0 then
    begin
      if Which = 5 then
        raise EUndefinedFault.Create('SPSel');
      Trap(W, 31);
      Exit(True);
    end;
    if Which = 5 then
      SelectStack(1, Value and 1 <> 0)
    else if Which = $1E then
      Masks := Masks or Value
    else
    begin
      Masks := Masks and not Value;
      if Interrupt then
      begin
        PC := PC + 4;
        Exit(True);
      end;
    end;
    Exit;
  end;

  var Key := Integer((W shr 5) and $7FFF);
  if (W and $180000) = $80000 then
  begin
    if (W and $200000) <> 0 then
      Undefined(W);
    Result := Operate(W, Key, Rt);
    if Result then
      PC := PC + 4;
    Exit;
  end;
  if (W and $100000) = 0 then
    Undefined(W);
  var IsRead := (W and $200000) <> 0;
  var Kind := FKinds[Key];
  if (FLevel = 0) and ((Key shr 11) and 7 <> 3) then
    raise EUndefinedFault.Create('a register of EL1');
  if (FLevel = 0) and (Key = KeyDAIF) then
  begin
    Trap(W, Rt);
    Exit(True);
  end;
  if Kind = KindNone then
    raise EUnimplemented.Create(
      Format(
        'unimplemented system register S%d_%d_C%d_C%d_%d',
        [
          2 + ((Key shr 14) and 1),
          (Key shr 11) and 7,
          (Key shr 7) and 15,
          (Key shr 3) and 15,
          Key and 7
        ]
      )
    );
  if IsRead then
  begin
    var Value := ReadRegister(W, Key);
    if Rt <> 31 then
      X[Rt] := Value;
    Exit;
  end;
  if Kind = KindFixed then
    raise EUndefinedFault.Create('a register that cannot be written');
  if Kind = KindPlain then
  begin
    FValues[Key] := X[Rt];
    Exit;
  end;
  Result := WriteRegister(W, Key, X[Rt]);
  if Result then
    PC := PC + 4;
end;

end.
