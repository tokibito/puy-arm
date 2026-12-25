unit Arm.Process;

// A process of the guest: its threads, its descriptors, and the Linux system calls that Puy makes
// (from the man pages and the generic system call table of arm64). A system call or an option
// that is not here stops the run (DECISIONS.md D-02).

{$R-}
{$Q-}

interface

uses
  Arm.Cpu,
  Arm.Elf,
  Arm.Files,
  Arm.Memory,
  Puy.Console,
  Puy.Crypto,
  Puy.OS,
  System.Classes,
  System.Diagnostics,
  System.IOUtils,
  System.SysUtils;

type
  TThreadState = (Ready, WaitingFutex, WaitingPipe, Finished);

  TGuestThread = class(TRefObject)
    Id: Integer;
    Cpu: TCpu;
    State: TThreadState;
    // The futex; its timeout as the nanoseconds of the monotonic clock, or -1
    WaitAddress: Int64;
    Deadline: Int64;
    // What the thread waits to read; the system call runs again then
    WaitPipe: TPipe;
    // Zeroed and woken at the end of the thread
    ClearTid: Int64;
    // Only recorded: no signal is ever delivered
    SignalMask: Int64;
    AltStack: Int64;
    AltStackFlags: Int64;
    AltStackSize: Int64;
  end;

  TGuestProcess = class(TRefObject)
  private
    FMemory: TGuestMemory;
    FThreads: TArray<TGuestThread>;
    FThread: TGuestThread;
    FNextId: Integer;
    FId: Integer;
    FPath: string;
    FFiles: TArray<TOpenFile>;
    FHost: TGuestFiles;
    FHeapStart: Int64;
    FHeapEnd: Int64;
    FNextMapping: Int64;
    FActions: TArray<Int64>;
    FClock: TStopwatch;
    FExited: Boolean;
    FExitCode: Integer;
    FEndedInstructions: Int64;
    FUsedCalls: TArray<Integer>;

    procedure Unsupported(const What: string);
    function Monotonic: Int64;
    function SystemCall(Number: Int64): Int64;
    procedure EndThread(Code: Integer);
    function Schedule: Boolean;

    function AddFile(F: TOpenFile): Int64;
    function FileAt(Descriptor: Int64): TOpenFile;
    function PathAt(Directory, Address: Int64; out Path: string): Int64;
    function Open(const Path: string; Flags: Int64): Int64;
    function Close(Descriptor: Int64): Int64;
    function Read(Descriptor, Address, Count: Int64): Int64;
    function Write(Descriptor, Address, Count: Int64): Int64;
    function Seek(Descriptor, Offset, Origin: Int64): Int64;
    function MakePipe(Address, Flags: Int64): Int64;
    function ListEntries(Descriptor, Address, Count: Int64): Int64;
    procedure StoreStat(Address, Mode, Size, Nanos, Number: Int64);
    function StatPath(const Path: string; Address: Int64): Int64;
    function StatFile(Descriptor, Address: Int64): Int64;
    function MakeDirectory(const Path: string): Int64;
    function Rename(const Source, Target: string): Int64;
    function SetTimes(const Path: string; Times: Int64): Int64;
    function ReadLink(const Path: string; Address, Count: Int64): Int64;
    function WorkingDirectory(Address, Size: Int64): Int64;
    function Control(Descriptor, Command, Argument: Int64): Int64;
    function FileControl(Descriptor, Command, Argument: Int64): Int64;
    function Poll(Address, Count, Timeout: Int64): Int64;

    function Break_(Address: Int64): Int64;
    function MapMemory(Address, Size, Prot, Flags, Descriptor: Int64): Int64;
    function RemapMemory(Address, OldSize, NewSize, Flags: Int64): Int64;
    function UnmapMemory(Address, Size: Int64): Int64;
    function ProtectMemory(Address, Size, Prot: Int64): Int64;

    function Clone(Flags, Stack, ParentTid, Tls, ChildTid: Int64): Int64;
    function Futex(Address, Op, Value, Timeout: Int64): Int64;
    function Wake(Address, Count: Int64): Int64;
    function SignalAction(Number, Action, Old: Int64): Int64;
    function SignalMask(How, NewSet, Old: Int64): Int64;
    function AltStack(NewStack, Old: Int64): Int64;
    function GetClock(Id, Address: Int64): Int64;
    function Random(Address, Count, Flags: Int64): Int64;
  public
    // Path: the executable; Args begins with the name it was called by
    constructor Create(
      Files: TGuestFiles;
      const Path: string;
      const Args, Environment: TArray<string>
    );
    // Runs to the end and gives the exit code
    function Run: Integer;
    function Instructions: Int64;
    // Where the running thread is, for a message
    function Location: string;
    // The numbers of the system calls that ran
    property UsedCalls: TArray<Integer> read FUsedCalls;
    property Memory: TGuestMemory read FMemory;
  end;

implementation

const
  // The instructions before another thread has its turn
  Quantum = 20000;
  // Where mmap looks for room
  MappingStart = $40000000;
  MappingEnd = $FF000000;

  AtFdCwd = -100;

  ENOENT = 2;
  EBADF = 9;
  EAGAIN = 11;
  ENOMEM = 12;
  EACCES = 13;
  EFAULT = 14;
  EEXIST = 17;
  ENOTDIR = 20;
  EISDIR = 21;
  EINVAL = 22;
  ENOTTY = 25;
  ESPIPE = 29;
  EIO = 5;
  ERANGE = 34;
  ENOSYS = 38;
  ETIMEDOUT = 110;

constructor TGuestProcess.Create(
  Files: TGuestFiles;
  const Path: string;
  const Args, Environment: TArray<string>
);
begin
  inherited Create;
  FHost := Files;
  FPath := FHost.Resolve(Path);
  FMemory := TGuestMemory.Create;
  FClock := TStopwatch.StartNew;
  SetLength(FActions, 65 * 4);
  FFiles := [
    TOpenFile.Create(TGuestFileKind.Input),
    TOpenFile.Create(TGuestFileKind.Output),
    TOpenFile.Create(TGuestFileKind.Error)
  ];
  FNextMapping := MappingStart;
  FId := Integer(GetProcessId);
  if FId <= 0 then
    FId := 1000; // the browser has none
  FNextId := FId + 1;

  var Loaded := LoadElf(FMemory, FHost.ReadAll(FPath));
  FHeapStart := Loaded.HeapStart;
  FHeapEnd := FHeapStart;
  var User := GetCurrentUser;
  var Info := Default(TStartInfo);
  Info.Path := FPath;
  Info.Args := Args;
  Info.Environment := Environment;
  Info.UserId := User.UserId;
  Info.GroupId := User.GroupId;
  Info.Random := TCryptoRandom.Bytes(16);
  FThread := TGuestThread.Create;
  FThread.Id := FId;
  FThread.Cpu := TCpu.Create(FMemory);
  FThread.Cpu.X[RegSP] := BuildStack(FMemory, Loaded, Info);
  FThread.Cpu.PC := Loaded.Entry;
  FThread.AltStackFlags := 2;
  FThreads := [FThread];
end;

procedure TGuestProcess.Unsupported(const What: string);
begin
  FThread.Cpu.PC := FThread.Cpu.PC - 4; // the SVC
  raise EUnimplemented.Create('unimplemented: ' + What);
end;

function TGuestProcess.Location: string;
begin
  Result := Format('thread %d, pc 0x%x', [FThread.Id - FId, FThread.Cpu.PC]);
end;

function TGuestProcess.Instructions: Int64;
begin
  Result := FEndedInstructions;
  for var T in FThreads do
    Result := Result + T.Cpu.Instructions;
end;

function TGuestProcess.Monotonic: Int64;
begin
  // It starts at 1000 s: a guest may subtract from it
  Result := 1000000000000 + Int64(FClock.ElapsedTicks) * (1000000000 div TStopwatch.Frequency);
end;

// ---- Threads

function TGuestProcess.Run: Integer;
begin
  while not FExited do
  begin
    var Cpu := FThread.Cpu;
    var Left := Quantum;
    while (Left > 0) and (FThread.State = TThreadState.Ready) and not FExited do
    begin
      var Before := Cpu.Instructions;
      if Cpu.Run(Left) then
      begin
        var Number := Cpu.X[8];
        var Value := SystemCall(Number);
        // A waiting thread gets its result when it wakes
        if FThread.State = TThreadState.Ready then
          Cpu.X[0] := Value;
      end;
      Left := Left - Integer(Cpu.Instructions - Before);
    end;
    if not FExited and not Schedule then
      raise Exception.Create('deadlock: every thread waits for another one');
  end;
  Result := FExitCode;
end;

// Chooses the next thread, and waits until one can run. False: none ever will
function TGuestProcess.Schedule: Boolean;
begin
  Result := False;
  FThread.Cpu.Reservation := -1;
  var Current := 0;
  for var I := 0 to High(FThreads) do
    if FThreads[I] = FThread then
      Current := I;
  while True do
  begin
    var Nearest: Int64 := -1;
    var Now_ := Monotonic;
    for var I := 1 to Length(FThreads) do
    begin
      var T := FThreads[(Current + I) mod Length(FThreads)];
      if (T.State = TThreadState.WaitingPipe) and
          ((T.WaitPipe.Available > 0) or (T.WaitPipe.Writers = 0)) then
        T.State := TThreadState.Ready
      else if (T.State = TThreadState.WaitingFutex) and (T.Deadline >= 0) then
      begin
        if T.Deadline <= Now_ then
        begin
          T.State := TThreadState.Ready;
          T.Cpu.X[0] := -ETIMEDOUT;
        end
        else if (Nearest < 0) or (T.Deadline < Nearest) then
          Nearest := T.Deadline;
      end;
      if T.State = TThreadState.Ready then
      begin
        FThread := T;
        Exit(True);
      end;
    end;
    if Nearest < 0 then
      Exit(False);
    Sleep(Cardinal((Nearest - Now_) div 1000000 + 1));
  end;
end;

procedure TGuestProcess.EndThread(Code: Integer);
begin
  var Rest: TArray<TGuestThread> := nil;
  for var T in FThreads do
    if T <> FThread then
      Rest := Rest + [T];
  FThread.State := TThreadState.Finished;
  if Rest = nil then
  begin
    FExited := True;
    FExitCode := Code;
    Exit;
  end;
  if FThread.ClearTid <> 0 then
  begin
    FMemory.Store32(FThread.ClearTid, 0);
    Wake(FThread.ClearTid, 1);
  end;
  FEndedInstructions := FEndedInstructions + FThread.Cpu.Instructions;
  FThreads := Rest;
end;

function TGuestProcess.Clone(Flags, Stack, ParentTid, Tls, ChildTid: Int64): Int64;
begin
  // VM, FS, FILES, SIGHAND, THREAD, SYSVSEM, SETTLS, PARENT_SETTID, CHILD_CLEARTID, DETACHED
  if (Flags and not Int64($400000)) <> $3D0F00 then
    Unsupported(Format('clone with the flags 0x%x', [Flags]));
  var T := TGuestThread.Create;
  T.Id := FNextId;
  Inc(FNextId);
  T.Cpu := FThread.Cpu.Fork;
  T.Cpu.X[0] := 0;
  T.Cpu.X[RegSP] := Stack;
  T.Cpu.ThreadPointer := Tls;
  T.ClearTid := ChildTid;
  T.SignalMask := FThread.SignalMask;
  T.AltStackFlags := 2;
  FMemory.Store32(ParentTid, T.Id);
  FThreads := FThreads + [T];
  Result := T.Id;
end;

function TGuestProcess.Wake(Address, Count: Int64): Int64;
begin
  Result := 0;
  for var T in FThreads do
    if (Result < Count) and (T.State = TThreadState.WaitingFutex) and (T.WaitAddress = Address) then
    begin
      T.State := TThreadState.Ready;
      T.Cpu.X[0] := 0;
      Inc(Result);
    end;
end;

function TGuestProcess.Futex(Address, Op, Value, Timeout: Int64): Int64;
begin
  // Without FUTEX_PRIVATE_FLAG
  var Kind := Op and not Int64(128);
  if Kind = 1 then
    Exit(Wake(Address, Int64(Integer(Value))));
  if Kind <> 0 then
    Unsupported(Format('futex operation %d', [Op]));
  if FMemory.Load32(Address) <> (Value and $FFFFFFFF) then
    Exit(-EAGAIN);
  FThread.Deadline := -1;
  if Timeout <> 0 then
    FThread.Deadline := Monotonic + FMemory.Load64(Timeout) * 1000000000 +
        FMemory.Load64(Timeout + 8);
  FThread.WaitAddress := Address;
  FThread.State := TThreadState.WaitingFutex;
  Result := 0;
end;

// ---- Signals: only the registrations

function TGuestProcess.SignalAction(Number, Action, Old: Int64): Int64;
begin
  if (Number < 1) or (Number > 64) then
    Exit(-EINVAL);
  var At := Integer(Number) * 4;
  for var I := 0 to 3 do
  begin
    var Before := FActions[At + I];
    if Action <> 0 then
      FActions[At + I] := FMemory.Load64(Action + I * 8);
    if Old <> 0 then
      FMemory.Store64(Old + I * 8, Before);
  end;
  Result := 0;
end;

function TGuestProcess.SignalMask(How, NewSet, Old: Int64): Int64;
begin
  var Before := FThread.SignalMask;
  if NewSet <> 0 then
  begin
    var Bits := FMemory.Load64(NewSet);
    if How = 0 then
      FThread.SignalMask := Before or Bits
    else if How = 1 then
      FThread.SignalMask := Before and not Bits
    else if How = 2 then
      FThread.SignalMask := Bits
    else
      Exit(-EINVAL);
  end;
  if Old <> 0 then
    FMemory.Store64(Old, Before);
  Result := 0;
end;

function TGuestProcess.AltStack(NewStack, Old: Int64): Int64;
begin
  var T := FThread;
  var Address: Int64 := 0;
  var Flags: Int64 := 0;
  var Size: Int64 := 0;
  if NewStack <> 0 then
  begin
    Address := FMemory.Load64(NewStack);
    Flags := FMemory.Load32(NewStack + 8);
    Size := FMemory.Load64(NewStack + 16);
  end;
  if Old <> 0 then
  begin
    FMemory.Store64(Old, T.AltStack);
    FMemory.Store64(Old + 8, T.AltStackFlags);
    FMemory.Store64(Old + 16, T.AltStackSize);
  end;
  if NewStack <> 0 then
  begin
    T.AltStack := Address;
    T.AltStackFlags := Flags;
    T.AltStackSize := Size;
  end;
  Result := 0;
end;

// ---- Memory

function RoundUp(Size: Int64): Int64;
begin
  Result := (Size + PageSize - 1) and -PageSize;
end;

function TGuestProcess.Break_(Address: Int64): Int64;
begin
  if (Address < FHeapStart) or (Address > MappingStart) then
    Exit(FHeapEnd);
  var Before := RoundUp(FHeapEnd);
  var After := RoundUp(Address);
  if After > Before then
  begin
    if not FMemory.IsFree(Before, After - Before) then
      Exit(FHeapEnd);
    FMemory.Map(Before, After - Before, ProtRead or ProtWrite);
  end
  else if After < Before then
    FMemory.Unmap(After, Before - After);
  FHeapEnd := Address;
  Result := Address;
end;

function TGuestProcess.MapMemory(Address, Size, Prot, Flags, Descriptor: Int64): Int64;
begin
  // MAP_PRIVATE and MAP_ANONYMOUS; MAP_FIXED, MAP_NORESERVE and MAP_STACK
  if (Flags and not Int64($24010)) <> $22 then
    Unsupported(Format('mmap with the flags 0x%x, descriptor %d', [Flags, Descriptor]));
  if (Size <= 0) or ((Address and (PageSize - 1)) <> 0) then
    Exit(-EINVAL);
  Size := RoundUp(Size);
  if (Flags and $10) <> 0 then
  begin
    if (Address < 0) or (Address + Size > StackTop) then
      Exit(-ENOMEM);
    FMemory.Unmap(Address, Size);
    FMemory.Map(Address, Size, Integer(Prot));
    Exit(Address);
  end;
  if Size > MappingEnd - MappingStart then
    Exit(-ENOMEM);
  // The next room behind the last mapping, then from the start
  for var Pass := 1 to 2 do
  begin
    var At := FNextMapping;
    if Pass = 2 then
      At := MappingStart;
    while At + Size <= MappingEnd do
    begin
      if FMemory.IsFree(At, Size) then
      begin
        FMemory.Map(At, Size, Integer(Prot));
        FNextMapping := At + Size;
        Exit(At);
      end;
      // Skip the mapping in the way
      while FMemory.IsFree(At, PageSize) do
        At := At + PageSize;
      while (At < MappingEnd) and not FMemory.IsFree(At, PageSize) do
        At := At + PageSize;
    end;
  end;
  Result := -ENOMEM;
end;

function TGuestProcess.RemapMemory(Address, OldSize, NewSize, Flags: Int64): Int64;
begin
  // MREMAP_MAYMOVE
  if (Flags <> 1) or (OldSize = 0) then
    Unsupported(Format('mremap with the flags 0x%x', [Flags]));
  if ((Address and (PageSize - 1)) <> 0) or (OldSize < 0) or (NewSize <= 0) then
    Exit(-EINVAL);
  if NewSize > MappingEnd - MappingStart then
    Exit(-ENOMEM);
  OldSize := RoundUp(OldSize);
  NewSize := RoundUp(NewSize);
  if (Address < 0) or (Address + OldSize > StackTop) or not FMemory.IsMapped(Address, OldSize) then
    Exit(-EFAULT);
  if NewSize <= OldSize then
  begin
    if NewSize < OldSize then
      FMemory.Unmap(Address + NewSize, OldSize - NewSize);
    Exit(Address);
  end;
  // Only a mapping that can be read and written grows here, so the new pages are that too
  Result := MapMemory(0, NewSize, ProtRead or ProtWrite, $22, -1);
  if Result < 0 then
    Exit;
  FMemory.Move(Address, Result, OldSize);
end;

function TGuestProcess.UnmapMemory(Address, Size: Int64): Int64;
begin
  if (Size <= 0) or ((Address and (PageSize - 1)) <> 0) or (Address < 0) or
      (Address + Size > StackTop) then
    Exit(-EINVAL);
  FMemory.Unmap(Address, RoundUp(Size));
  Result := 0;
end;

function TGuestProcess.ProtectMemory(Address, Size, Prot: Int64): Int64;
begin
  if (Address and (PageSize - 1)) <> 0 then
    Exit(-EINVAL);
  if Size = 0 then
    Exit(0);
  if (Size < 0) or (Address < 0) or (Address + Size > StackTop) or
      not FMemory.IsMapped(Address, Size) then
    Exit(-ENOMEM);
  FMemory.Protect(Address, RoundUp(Size), Integer(Prot));
  Result := 0;
end;

// ---- Files

function TGuestProcess.AddFile(F: TOpenFile): Int64;
begin
  for var I := 0 to High(FFiles) do
    if FFiles[I] = nil then
    begin
      FFiles[I] := F;
      Exit(I);
    end;
  FFiles := FFiles + [F];
  Result := High(FFiles);
end;

function TGuestProcess.FileAt(Descriptor: Int64): TOpenFile;
begin
  Result := nil;
  Descriptor := Int64(Integer(Descriptor));
  if (Descriptor >= 0) and (Descriptor < Length(FFiles)) then
    Result := FFiles[Descriptor];
end;

// The path of a call with a directory descriptor; 0 or an error
function TGuestProcess.PathAt(Directory, Address: Int64; out Path: string): Int64;
begin
  Path := FMemory.LoadText(Address);
  if Path = '' then
    Exit(-ENOENT);
  if not Path.StartsWith('/') and (Integer(Directory) <> AtFdCwd) then
  begin
    var F := FileAt(Directory);
    if F = nil then
      Exit(-EBADF);
    if F.Kind <> TGuestFileKind.Directory then
      Exit(-ENOTDIR);
    Path := TPath.Combine(F.Path, Path);
  end;
  if Path = '/proc/self/exe' then
    Path := FPath
  else
    Path := FHost.Resolve(Path);
  Result := 0;
end;

function TGuestProcess.Open(const Path: string; Flags: Int64): Int64;
begin
  var Access := Flags and 3;
  // CREAT, EXCL, TRUNC, APPEND, DIRECTORY, LARGEFILE, CLOEXEC
  if ((Flags and not Int64($A46C3)) <> 0) or (Access = 3) then
    Unsupported(Format('open with the flags 0x%x', [Flags]));
  var Exists := FHost.Exists(Path);
  if not Exists and ((Flags and $40) = 0) then
    Exit(-ENOENT);
  if Exists and ((Flags and $C0) = $C0) then
    Exit(-EEXIST);
  if (Access <> 0) or ((Flags and $240) <> 0) then
    if not FHost.Allows(Path) then
      Exit(-EACCES);
  if FHost.IsDirectory(Path) then
  begin
    if Access <> 0 then
      Exit(-EISDIR);
    var D := TOpenFile.Create(TGuestFileKind.Directory);
    D.Path := Path;
    D.Entries := ['.', '..'];
    try
      D.Entries := D.Entries + FHost.List(D.Path);
    except
      on Exception do
        Exit(-EACCES);
    end;
    Exit(AddFile(D));
  end;
  if (Flags and $4000) <> 0 then
    Exit(-ENOTDIR);
  if not Exists and not FHost.IsDirectory(TPath.GetDirectoryName(Path)) then
    Exit(-ENOENT);
  var Mode := TFileMode.fmOpen;
  if (Flags and $400) <> 0 then
    Mode := TFileMode.fmAppend
  else if not Exists then
    Mode := TFileMode.fmCreateNew
  else if (Flags and $200) <> 0 then
    Mode := TFileMode.fmTruncate;
  var Rights := TFileAccess.faRead;
  if Access = 1 then
    Rights := TFileAccess.faWrite
  else if Access = 2 then
    Rights := TFileAccess.faReadWrite;
  var F := TOpenFile.Create(TGuestFileKind.Host);
  F.Path := Path;
  try
    F.Stream := FHost.Open(Path, Mode, Rights);
  except
    on Exception do
      Exit(-EACCES);
  end;
  Result := AddFile(F);
end;

function TGuestProcess.Close(Descriptor: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  FFiles[Integer(Descriptor)] := nil;
  if F.Stream <> nil then
    F.Stream.Close;
  if F.Kind = TGuestFileKind.PipeRead then
    Dec(F.Pipe.Readers)
  else if F.Kind = TGuestFileKind.PipeWrite then
    Dec(F.Pipe.Writers);
  Result := 0;
end;

function TGuestProcess.Read(Descriptor, Address, Count: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  if Count > $100000 then
    Count := $100000; // a short read is allowed
  if Count <= 0 then
    Exit(0);
  if F.Kind = TGuestFileKind.Directory then
    Exit(-EISDIR);
  if F.Kind = TGuestFileKind.PipeRead then
  begin
    var P := F.Pipe;
    if P.Available = 0 then
    begin
      if P.Writers = 0 then
        Exit(0);
      if F.NonBlocking then
        Exit(-EAGAIN);
      // The SVC runs again when there is something to read
      FThread.State := TThreadState.WaitingPipe;
      FThread.WaitPipe := P;
      FThread.Cpu.PC := FThread.Cpu.PC - 4;
      Exit(0);
    end;
    if Count > P.Available then
      Count := P.Available;
    for var I := 0 to Integer(Count) - 1 do
      FMemory.Store8(Address + I, P.Data[P.Head + I]);
    P.Head := P.Head + Integer(Count);
    Exit(Count);
  end;
  var Buffer: TBytes := nil;
  SetLength(Buffer, Integer(Count));
  try
    if F.Kind = TGuestFileKind.Input then
      Result := TConsole.Input.Read(Buffer, 0, Integer(Count))
    else if F.Kind = TGuestFileKind.Host then
      Result := F.Stream.Read(Buffer, 0, Integer(Count))
    else
    begin
      Result := 0;
      Unsupported(Format('read from descriptor %d', [Descriptor]));
    end;
  except
    on E: EStreamError do
      Exit(-EIO);
  end;
  FMemory.StoreBytes(Address, Buffer, Integer(Result));
end;

function TGuestProcess.Write(Descriptor, Address, Count: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  if Count > $100000 then
    Count := $100000;
  if Count <= 0 then
    Exit(0);
  var Buffer := FMemory.LoadBytes(Address, Integer(Count));
  if F.Kind = TGuestFileKind.PipeWrite then
  begin
    var P := F.Pipe;
    if P.Head > 0 then
    begin
      P.Data := Copy(P.Data, P.Head, Length(P.Data) - P.Head);
      P.Head := 0;
    end;
    P.Data := P.Data + Buffer;
    Exit(Count);
  end;
  try
    if F.Kind = TGuestFileKind.Output then
      TConsole.Output.WriteBuffer(Buffer, 0, Integer(Count))
    else if F.Kind = TGuestFileKind.Error then
      TConsole.Error.WriteBuffer(Buffer, 0, Integer(Count))
    else if F.Kind = TGuestFileKind.Host then
      F.Stream.WriteBuffer(Buffer, 0, Integer(Count))
    else
      Unsupported(Format('write to descriptor %d', [Descriptor]));
  except
    on E: EStreamError do
      Exit(-EIO);
  end;
  Result := Count;
end;

function TGuestProcess.Seek(Descriptor, Offset, Origin: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  if F.Kind <> TGuestFileKind.Host then
    Exit(-ESPIPE);
  if Origin = 0 then
    Result := F.Stream.Seek(Offset, TSeekOrigin.soBeginning)
  else if Origin = 1 then
    Result := F.Stream.Seek(Offset, TSeekOrigin.soCurrent)
  else if Origin = 2 then
    Result := F.Stream.Seek(Offset, TSeekOrigin.soEnd)
  else
    Result := -EINVAL;
end;

function TGuestProcess.MakePipe(Address, Flags: Int64): Int64;
begin
  // NONBLOCK and CLOEXEC
  if (Flags and not Int64($80800)) <> 0 then
    Unsupported(Format('pipe2 with the flags 0x%x', [Flags]));
  var P := TPipe.Create;
  P.Readers := 1;
  P.Writers := 1;
  for var I := 0 to 1 do
  begin
    var Kind := TGuestFileKind.PipeRead;
    if I = 1 then
      Kind := TGuestFileKind.PipeWrite;
    var F := TOpenFile.Create(Kind);
    F.Pipe := P;
    F.NonBlocking := (Flags and $800) <> 0;
    FMemory.Store32(Address + I * 4, AddFile(F));
  end;
  Result := 0;
end;

function TGuestProcess.ListEntries(Descriptor, Address, Count: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  if F.Kind <> TGuestFileKind.Directory then
    Exit(-ENOTDIR);
  Result := 0;
  while F.Position < Length(F.Entries) do
  begin
    var Name := F.Entries[F.Position];
    var Bytes := TEncoding.UTF8.GetBytes(Name);
    var Size := (19 + Length(Bytes) + 1 + 7) and -8;
    if Result + Size > Count then
    begin
      if Result = 0 then
        Exit(-EINVAL);
      Exit;
    end;
    var Path := TPath.Combine(F.Path, Name);
    var Kind := 8; // DT_REG
    if FHost.IsDirectory(Path) then
      Kind := 4; // DT_DIR
    Inc(F.Position);
    var At := Address + Result;
    FMemory.Store64(At, PathNumber(Path));
    FMemory.Store64(At + 8, F.Position);
    FMemory.Store16(At + 16, Size);
    FMemory.Store8(At + 18, Kind);
    FMemory.StoreBytes(At + 19, Bytes, Length(Bytes));
    FMemory.Store8(At + 19 + Length(Bytes), 0);
    Result := Result + Size;
  end;
end;

procedure TGuestProcess.StoreStat(Address, Mode, Size, Nanos, Number: Int64);
begin
  for var I := 0 to 15 do
    FMemory.Store64(Address + I * 8, 0);
  var User := GetCurrentUser;
  FMemory.Store64(Address, 1); // st_dev
  FMemory.Store64(Address + 8, Number); // st_ino
  FMemory.Store32(Address + 16, Mode);
  FMemory.Store32(Address + 20, 1); // st_nlink
  FMemory.Store32(Address + 24, User.UserId);
  FMemory.Store32(Address + 28, User.GroupId);
  FMemory.Store64(Address + 48, Size);
  FMemory.Store32(Address + 56, PageSize); // st_blksize
  FMemory.Store64(Address + 64, (Size + 511) shr 9); // st_blocks
  for var I := 0 to 2 do
  begin
    // st_atim, st_mtim, st_ctim
    FMemory.Store64(Address + 72 + I * 16, Nanos div 1000000000);
    FMemory.Store64(Address + 80 + I * 16, Nanos mod 1000000000);
  end;
end;

function TGuestProcess.StatPath(const Path: string; Address: Int64): Int64;
begin
  if not FHost.Exists(Path) then
    Exit(-ENOENT);
  try
    var Nanos := FHost.GetTime(Path);
    if FHost.IsDirectory(Path) then
      StoreStat(Address, $41ED, PageSize, Nanos, PathNumber(Path)) // S_IFDIR, 0755
    else
      StoreStat(Address, $81A4, FHost.GetSize(Path), Nanos, PathNumber(Path)); // S_IFREG, 0644
  except
    on E: EGuestFault do
      raise;
    on Exception do
      Exit(-EACCES);
  end;
  Result := 0;
end;

function TGuestProcess.StatFile(Descriptor, Address: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  if (F.Kind = TGuestFileKind.Host) or (F.Kind = TGuestFileKind.Directory) then
    Exit(StatPath(F.Path, Address));
  StoreStat(Address, $1180, 0, 0, Descriptor + 1); // S_IFIFO, 0600
  Result := 0;
end;

function TGuestProcess.MakeDirectory(const Path: string): Int64;
begin
  if FHost.Exists(Path) then
    Exit(-EEXIST);
  // CreateDirectory would make the parents too
  if not FHost.IsDirectory(TPath.GetDirectoryName(Path)) then
    Exit(-ENOENT);
  if not FHost.Allows(Path) then
    Exit(-EACCES);
  try
    FHost.CreateDirectory(Path);
  except
    on Exception do
      Exit(-EACCES);
  end;
  Result := 0;
end;

function TGuestProcess.Rename(const Source, Target: string): Int64;
begin
  if not FHost.Exists(Source) then
    Exit(-ENOENT);
  if not FHost.Allows(Source) or not FHost.Allows(Target) then
    Exit(-EACCES);
  if FHost.IsDirectory(Source) or FHost.IsDirectory(Target) then
    Unsupported('renaming a directory');
  try
    FHost.Rename(Source, Target);
  except
    on Exception do
      Exit(-EACCES);
  end;
  Result := 0;
end;

function TGuestProcess.SetTimes(const Path: string; Times: Int64): Int64;
begin
  if not FHost.Exists(Path) then
    Exit(-ENOENT);
  if not FHost.Allows(Path) then
    Exit(-EACCES);
  var Written := TInstant.Now.ToUnixNanos;
  if Times <> 0 then
  begin
    // The second pair is the time of the last write
    var Nanos := FMemory.Load64(Times + 24);
    if Nanos = $3FFFFFFE then
      Exit(0); // UTIME_OMIT
    if Nanos <> $3FFFFFFF then // UTIME_NOW
      Written := FMemory.Load64(Times + 16) * 1000000000 + Nanos;
  end;
  try
    FHost.SetTime(Path, Written);
  except
    on Exception do
      Exit(-EACCES);
  end;
  Result := 0;
end;

function TGuestProcess.ReadLink(const Path: string; Address, Count: Int64): Int64;
begin
  if Path <> FPath then
  begin
    // PathAt has already put the program in the place of /proc/self/exe
    if not FHost.Exists(Path) then
      Exit(-ENOENT);
    if FHost.IsLink(Path) then
      Unsupported('readlink of ' + Path);
    Exit(-EINVAL);
  end;
  var Bytes := TEncoding.UTF8.GetBytes(FPath);
  if Count > Length(Bytes) then
    Count := Length(Bytes);
  FMemory.StoreBytes(Address, Bytes, Integer(Count));
  Result := Count;
end;

function TGuestProcess.WorkingDirectory(Address, Size: Int64): Int64;
begin
  var Bytes := TEncoding.UTF8.GetBytes(FHost.CurrentDirectory);
  if Size < Length(Bytes) + 1 then
    Exit(-ERANGE);
  FMemory.StoreBytes(Address, Bytes, Length(Bytes));
  FMemory.Store8(Address + Length(Bytes), 0);
  Result := Length(Bytes) + 1;
end;

function TGuestProcess.Control(Descriptor, Command, Argument: Int64): Int64;
begin
  var F := FileAt(Descriptor);
  if F = nil then
    Exit(-EBADF);
  if (Command = $5413) or (Command = $5401) then
    Exit(-ENOTTY); // TIOCGWINSZ, TCGETS: never a terminal
  if Command <> $5421 then
    Unsupported(Format('ioctl 0x%x', [Command]));
  // FIONBIO
  F.NonBlocking := FMemory.Load32(Argument) <> 0;
  Result := 0;
end;

function TGuestProcess.FileControl(Descriptor, Command, Argument: Int64): Int64;
begin
  if FileAt(Descriptor) = nil then
    Exit(-EBADF);
  if Command <> 2 then
    Unsupported(Format('fcntl command %d', [Command]));
  Result := 0; // F_SETFD: there is no exec
end;

// Only the check for closed descriptors that the C library makes at the start
function TGuestProcess.Poll(Address, Count, Timeout: Int64): Int64;
begin
  Result := 0;
  for var I := 0 to Integer(Count) - 1 do
  begin
    var At := Address + I * 8;
    if FMemory.Load16(At + 4) <> 0 then
      Unsupported('ppoll for events');
    var Events := 0;
    if FileAt(FMemory.Load32(At)) = nil then
    begin
      Events := $20; // POLLNVAL
      Inc(Result);
    end;
    FMemory.Store16(At + 6, Events);
  end;
  if (Result = 0) and
      ((Timeout = 0) or (FMemory.Load64(Timeout) <> 0) or (FMemory.Load64(Timeout + 8) <> 0)) then
    Unsupported('ppoll that waits');
end;

// ---- The rest

function TGuestProcess.GetClock(Id, Address: Int64): Int64;
begin
  var Nanos: Int64;
  if Id = 0 then
    Nanos := TInstant.Now.ToUnixNanos
  else if Id = 1 then
    Nanos := Monotonic
  else
  begin
    Nanos := 0;
    Unsupported(Format('clock %d', [Id]));
  end;
  FMemory.Store64(Address, Nanos div 1000000000);
  FMemory.Store64(Address + 8, Nanos mod 1000000000);
  Result := 0;
end;

function TGuestProcess.Random(Address, Count, Flags: Int64): Int64;
begin
  if (Flags and not Int64(7)) <> 0 then
    Exit(-EINVAL);
  if Count > 256 then
    Count := 256;
  if Count <= 0 then
    Exit(0);
  FMemory.StoreBytes(Address, TCryptoRandom.Bytes(Integer(Count)), Integer(Count));
  Result := Count;
end;

function TGuestProcess.SystemCall(Number: Int64): Int64;
begin
  var Known := False;
  for var Used in FUsedCalls do
    if Used = Number then
      Known := True;
  if not Known then
    FUsedCalls := FUsedCalls + [Integer(Number)];

  var X := FThread.Cpu.X;
  var A := X[0];
  var B := X[1];
  var C := X[2];
  var D := X[3];
  var Path: string := '';
  Result := 0;
  case Number of
    222: Result := MapMemory(A, B, C, D, X[4]);
    216: Result := RemapMemory(A, B, C, D);
    215: Result := UnmapMemory(A, B);
    226: Result := ProtectMemory(A, B, C);
    214: Result := Break_(A);
    98: Result := Futex(A, B and $FFFFFFFF, C, D);
    63: Result := Read(A, B, C);
    64: Result := Write(A, B, C);
    113: Result := GetClock(A, B);
    56:
    begin
      Result := PathAt(A, B, Path);
      if Result = 0 then
        Result := Open(Path, C and $FFFFFFFF);
    end;
    57: Result := Close(A);
    62: Result := Seek(A, B, C);
    79:
    begin
      if (D and not Int64($1100)) <> 0 then
        Unsupported(Format('newfstatat with the flags 0x%x', [D]));
      if ((D and $1000) <> 0) and (FMemory.Load8(B) = 0) then
        Exit(StatFile(A, C));
      Result := PathAt(A, B, Path);
      if Result = 0 then
        Result := StatPath(Path, C);
    end;
    80: Result := StatFile(A, B);
    17: Result := WorkingDirectory(A, B);
    78:
    begin
      Result := PathAt(A, B, Path);
      if Result = 0 then
        Result := ReadLink(Path, C, D);
    end;
    61: Result := ListEntries(A, B, C);
    34:
    begin
      Result := PathAt(A, B, Path);
      if Result = 0 then
        Result := MakeDirectory(Path);
    end;
    38:
    begin
      Result := PathAt(A, B, Path);
      var Target: string := '';
      if Result = 0 then
        Result := PathAt(C, D, Target);
      if Result = 0 then
        Result := Rename(Path, Target);
    end;
    88:
    begin
      if B <> 0 then
        Result := PathAt(A, B, Path)
      else if (FileAt(A) = nil) or (FileAt(A).Path = '') then
        Result := -EBADF
      else
        Path := FileAt(A).Path; // futimens
      if Result = 0 then
        Result := SetTimes(Path, C);
    end;
    59: Result := MakePipe(A, B);
    29: Result := Control(A, B and $FFFFFFFF, C);
    25: Result := FileControl(A, B, C);
    73: Result := Poll(A, B, C);
    19: Result := AddFile(TOpenFile.Create(TGuestFileKind.Event));
    20: Result := AddFile(TOpenFile.Create(TGuestFileKind.Epoll));
    21:
      // epoll_ctl: nothing waits on it yet; epoll_pwait stops the run
      if (FileAt(A) = nil) or (FileAt(C) = nil) then
        Result := -EBADF;
    220: Result := Clone(A, B, C, D, X[4]);
    93: EndThread(Integer(A and 255));
    94:
    begin
      FExited := True;
      FExitCode := Integer(A and 255);
    end;
    96:
    begin
      FThread.ClearTid := A;
      Result := FThread.Id;
    end;
    172: Result := FId;
    178: Result := FThread.Id;
    134: Result := SignalAction(A, B, C);
    135: Result := SignalMask(A, B, C);
    132: Result := AltStack(A, B);
    167:
      if A <> 15 then // PR_SET_NAME
        Unsupported(Format('prctl %d', [A]));
    123:
    begin
      // One processor
      if B < 8 then
        Exit(-EINVAL);
      FMemory.Store64(C, 1);
      Result := 8;
    end;
    278: Result := Random(A, B, C);
    // The next three are not for Puy: a C program with glibc makes them before main
    99: Result := 0; // set_robust_list: no thread dies with a lock
    293: Result := -ENOSYS; // rseq
    261:
    begin
      // prlimit64: only the size of the stack, to read
      if (B <> 3) or (C <> 0) then
        Unsupported(Format('prlimit64 of resource %d', [B]));
      FMemory.Store64(D, StackSize);
      FMemory.Store64(D + 8, StackSize);
    end;
  else
    Unsupported(
      Format(
        'system call %d (0x%x, 0x%x, 0x%x, 0x%x, 0x%x, 0x%x)',
        [Number, A, B, C, D, X[4], X[5]]
      )
    );
  end;
end;

end.
