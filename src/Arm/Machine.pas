unit Arm.Machine;

// A computer like the "virt" machine of qemu, as far as it is here: RAM from 1 GiB on, a serial
// port (PL011) that prints, and the firmware that turns the computer off (PSCI by HVC).

{$R-}
{$Q-}

interface

uses
  Arm.Mmu,
  Arm.System,
  System.SysUtils;

const
  RamStart = $40000000;
  // Where qemu puts a kernel
  KernelStart = $40080000;

type
  TSerial = class(TDevice)
    function Read(Address: Int64; Size: Integer): Int64; override;
    procedure Write(Address: Int64; Size: Integer; Value: Int64); override;
  end;

  TMachine = class(TRefObject)
  private
    FMemory: TSystemMemory;
    FCpu: TSystemCpu;
    FIsOff: Boolean;
    procedure CallFirmware;
  public
    constructor Create(RamSize: Int64);
    procedure LoadKernel(const Image: TBytes);
    procedure Run;
    // For a message
    function Location: string;
    property Cpu: TSystemCpu read FCpu;
    property Memory: TSystemMemory read FMemory;
  end;

implementation

const
  // Instructions between two looks at what is outside the CPU
  Slice = 20000;

function TSerial.Read(Address: Int64; Size: Integer): Int64;
begin
  Result := 0;
  if Address = $18 then
    Result := $90; // UARTFR: nothing to send, nothing received
end;

procedure TSerial.Write(Address: Int64; Size: Integer; Value: Int64);
begin
  if Address = 0 then
    System.Write(Chr(Integer(Value and 127)));
end;

constructor TMachine.Create(RamSize: Int64);
begin
  inherited Create;
  FMemory := TSystemMemory.Create(RamStart, RamSize);
  FMemory.AddDevice(TSerial.Create, $9000000, $1000);
  FCpu := TSystemCpu.Create(FMemory);
  var [weak] Me := Self;
  FCpu.Firmware := procedure
  begin
    Me.CallFirmware;
  end;
end;

procedure TMachine.LoadKernel(const Image: TBytes);
begin
  FMemory.WritePhysical(KernelStart, Image);
  FCpu.PC := KernelStart;
end;

procedure TMachine.CallFirmware;
begin
  var Call := FCpu.X[0] and $FFFFFFFF;
  if Call = $84000008 then
    FIsOff := True // SYSTEM_OFF
  else if Call = $84000000 then
    FCpu.X[0] := $10001 // PSCI_VERSION
  else
    FCpu.X[0] := -1;
end;

procedure TMachine.Run;
begin
  while not FIsOff do
  begin
    if FCpu.Run(Slice) then
      FCpu.SystemCall;
    if FCpu.Interrupt and (FCpu.Masks and 2 = 0) then
      FCpu.Enter($80, FCpu.PC);
    if FCpu.Waiting then
      raise Exception.Create('WFI without a device that could wake the CPU');
  end;
end;

function TMachine.Location: string;
begin
  Result := Format('EL%d, pc 0x%x', [FCpu.Level, FCpu.PC]);
end;

end.
