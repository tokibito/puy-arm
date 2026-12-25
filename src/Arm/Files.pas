unit Arm.Files;

// The files, pipes and other things behind the descriptors of the guest. On this computer reads go
// to its files as they are; writes only below the working directory and a directory for temporary
// files (DECISIONS.md D-05). In the browser, which has no files, they are in memory.

interface

uses
  System.Classes,
  System.Generics.Collections,
  System.IOUtils,
  System.SysUtils;

type
  TGuestFileKind = (Input, Output, Error, Host, Directory, PipeRead, PipeWrite, Event, Epoll);

  // The bytes between the two ends of a pipe
  TPipe = class(TRefObject)
    Data: TBytes;
    // The bytes at the front that were read
    Head: Integer;
    Readers: Integer;
    Writers: Integer;
    function Available: Integer;
  end;

  // An open file; descriptors refer to it
  TOpenFile = class(TRefObject)
    Kind: TGuestFileKind;
    Path: string;
    Stream: TStream;
    Pipe: TPipe;
    NonBlocking: Boolean;
    // What is in a directory, and the next one to list
    Entries: TArray<string>;
    Position: Integer;
    constructor Create(AKind: TGuestFileKind);
  end;

  // What the guest sees as files. The paths are absolute and have no `.` or `..`
  TGuestFiles = class(TRefObject)
  public
    function CurrentDirectory: string; virtual; abstract;
    // The absolute path
    function Resolve(const Path: string): string;
    function IsFile(const Path: string): Boolean; virtual; abstract;
    function IsDirectory(const Path: string): Boolean; virtual; abstract;
    function Exists(const Path: string): Boolean;
    function IsLink(const Path: string): Boolean; virtual; abstract;
    function GetSize(const Path: string): Int64; virtual; abstract;
    // The time of the last write, as the nanoseconds since 1970
    function GetTime(const Path: string): Int64; virtual; abstract;
    procedure SetTime(const Path: string; Nanos: Int64); virtual; abstract;
    function ReadAll(const Path: string): TBytes; virtual; abstract;
    function Open(const Path: string; Mode: TFileMode; Access: TFileAccess): TStream; virtual;
        abstract;
    // The names in a directory
    function List(const Path: string): TArray<string>; virtual; abstract;
    procedure CreateDirectory(const Path: string); virtual; abstract;
    // Replaces the target
    procedure Rename(const Source, Target: string); virtual; abstract;
    // Whether the guest may write there
    function Allows(const Path: string): Boolean; virtual; abstract;
  end;

  // The files of this computer, to write only below some directories
  THostFiles = class(TGuestFiles)
  private
    FRoots: TArray<string>;
  public
    constructor Create(const WritableRoots: TArray<string>);
    function CurrentDirectory: string; override;
    function IsFile(const Path: string): Boolean; override;
    function IsDirectory(const Path: string): Boolean; override;
    function IsLink(const Path: string): Boolean; override;
    function GetSize(const Path: string): Int64; override;
    function GetTime(const Path: string): Int64; override;
    procedure SetTime(const Path: string; Nanos: Int64); override;
    function ReadAll(const Path: string): TBytes; override;
    function Open(const Path: string; Mode: TFileMode; Access: TFileAccess): TStream; override;
    function List(const Path: string): TArray<string>; override;
    procedure CreateDirectory(const Path: string); override;
    procedure Rename(const Source, Target: string); override;
    function Allows(const Path: string): Boolean; override;
  end;

  TMemoryFile = class(TRefObject)
    IsDirectory: Boolean;
    Data: TBytes;
    Size: Integer;
    Time: Int64;
  end;

  // Files that exist only while the program runs, for the browser
  TMemoryFiles = class(TGuestFiles)
  private
    FFiles: TDictionary<string, TMemoryFile>;
    FCurrent: string;
    function Find(const Path: string): TMemoryFile;
  public
    constructor Create(const ACurrentDirectory: string);
    // Makes the directories above it too
    procedure Add(const Path: string; const Data: TBytes);
    procedure AddDirectory(const Path: string);
    function CurrentDirectory: string; override;
    function IsFile(const Path: string): Boolean; override;
    function IsDirectory(const Path: string): Boolean; override;
    function IsLink(const Path: string): Boolean; override;
    function GetSize(const Path: string): Int64; override;
    function GetTime(const Path: string): Int64; override;
    procedure SetTime(const Path: string; Nanos: Int64); override;
    function ReadAll(const Path: string): TBytes; override;
    function Open(const Path: string; Mode: TFileMode; Access: TFileAccess): TStream; override;
    function List(const Path: string): TArray<string>; override;
    procedure CreateDirectory(const Path: string); override;
    procedure Rename(const Source, Target: string); override;
    function Allows(const Path: string): Boolean; override;
  end;

  TMemoryFileStream = class(TStream)
  private
    FFile: TMemoryFile;
    FAt: Int64;
    FAppend: Boolean;
  protected
    function GetSize: Int64; override;
  public
    constructor Create(AFile: TMemoryFile; Append: Boolean);
    function Read(var Buffer: TBytes; Offset, Count: Integer): Integer; overload; override;
    function Write(const Buffer: TBytes; Offset, Count: Integer): Integer; overload; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

// A number for a path in the place of the inode, which Puy does not tell
function PathNumber(const Path: string): Int64;

implementation

function TPipe.Available: Integer;
begin
  Result := Length(Data) - Head;
end;

constructor TOpenFile.Create(AKind: TGuestFileKind);
begin
  inherited Create;
  Kind := AKind;
end;

function PathNumber(const Path: string): Int64;
begin
  // FNV-1a, 32 bits
  Result := 2166136261;
  for var B in TEncoding.UTF8.GetBytes(Path) do
    Result := ((Result xor B) * 16777619) and $FFFFFFFF;
end;

function TGuestFiles.Resolve(const Path: string): string;
begin
  if Path.StartsWith('/') then
    Result := TPath.GetFullPath(Path)
  else
    Result := TPath.GetFullPath(TPath.Combine(CurrentDirectory, Path));
end;

function TGuestFiles.Exists(const Path: string): Boolean;
begin
  Result := IsFile(Path) or IsDirectory(Path);
end;

// ---- The files of this computer

constructor THostFiles.Create(const WritableRoots: TArray<string>);
begin
  inherited Create;
  FRoots := WritableRoots;
end;

function THostFiles.CurrentDirectory: string;
begin
  Result := TDirectory.GetCurrentDirectory;
end;

function THostFiles.IsFile(const Path: string): Boolean;
begin
  Result := TFile.Exists(Path);
end;

function THostFiles.IsDirectory(const Path: string): Boolean;
begin
  Result := TDirectory.Exists(Path);
end;

function THostFiles.IsLink(const Path: string): Boolean;
begin
  try
    Result := TFileAttribute.faSymLink in TFile.GetAttributes(Path, False);
  except
    on Exception do
      Result := False; // it does not exist
  end;
end;

function THostFiles.GetSize(const Path: string): Int64;
begin
  Result := TFile.GetSize(Path);
end;

function THostFiles.GetTime(const Path: string): Int64;
begin
  Result := TFile.GetLastWriteInstant(Path).ToUnixNanos;
end;

procedure THostFiles.SetTime(const Path: string; Nanos: Int64);
begin
  TFile.SetLastWriteInstant(Path, TInstant.FromUnixNanos(Nanos));
end;

function THostFiles.ReadAll(const Path: string): TBytes;
begin
  Result := TFile.ReadAllBytes(Path);
end;

function THostFiles.Open(const Path: string; Mode: TFileMode; Access: TFileAccess): TStream;
begin
  Result := TFile.Open(Path, Mode, Access);
end;

function THostFiles.List(const Path: string): TArray<string>;
begin
  Result := nil;
  for var Name in TDirectory.GetFileSystemEntries(Path) do
    Result := Result + [TPath.GetFileName(Name)];
end;

procedure THostFiles.CreateDirectory(const Path: string);
begin
  TDirectory.CreateDirectory(Path);
end;

procedure THostFiles.Rename(const Source, Target: string);
begin
  if TFile.Exists(Target) then
    TFile.Delete(Target);
  TFile.Move(Source, Target);
end;

function THostFiles.Allows(const Path: string): Boolean;
begin
  for var Root in FRoots do
  begin
    if (Path <> Root) and not Path.StartsWith(IncludeTrailingPathDelimiter(Root)) then
      Continue;
    // A link below the root could lead out of it
    var Part := Path;
    while (Length(Part) > Length(Root)) and not IsLink(Part) do
      Part := TPath.GetDirectoryName(Part);
    if Length(Part) <= Length(Root) then
      Exit(True);
  end;
  Result := False;
end;

// ---- Files in memory

constructor TMemoryFiles.Create(const ACurrentDirectory: string);
begin
  inherited Create;
  FFiles := TDictionary<string, TMemoryFile>.Create;
  FCurrent := ACurrentDirectory;
  AddDirectory('/');
  AddDirectory(FCurrent);
end;

function TMemoryFiles.Find(const Path: string): TMemoryFile;
begin
  if not FFiles.TryGetValue(Path, Result) then
    Result := nil;
end;

procedure TMemoryFiles.AddDirectory(const Path: string);
begin
  if Find(Path) <> nil then
    Exit;
  if Path <> '/' then
    AddDirectory(TPath.GetDirectoryName(Path));
  var F := TMemoryFile.Create;
  F.IsDirectory := True;
  F.Time := TInstant.Now.ToUnixNanos;
  FFiles.Add(Path, F);
end;

procedure TMemoryFiles.Add(const Path: string; const Data: TBytes);
begin
  AddDirectory(TPath.GetDirectoryName(Path));
  var F := TMemoryFile.Create;
  F.Data := Data;
  F.Size := Length(Data);
  F.Time := TInstant.Now.ToUnixNanos;
  FFiles.Add(Path, F);
end;

function TMemoryFiles.CurrentDirectory: string;
begin
  Result := FCurrent;
end;

function TMemoryFiles.IsFile(const Path: string): Boolean;
begin
  var F := Find(Path);
  Result := (F <> nil) and not F.IsDirectory;
end;

function TMemoryFiles.IsDirectory(const Path: string): Boolean;
begin
  var F := Find(Path);
  Result := (F <> nil) and F.IsDirectory;
end;

function TMemoryFiles.IsLink(const Path: string): Boolean;
begin
  Result := False;
end;

function TMemoryFiles.GetSize(const Path: string): Int64;
begin
  Result := Find(Path).Size;
end;

function TMemoryFiles.GetTime(const Path: string): Int64;
begin
  Result := Find(Path).Time;
end;

procedure TMemoryFiles.SetTime(const Path: string; Nanos: Int64);
begin
  Find(Path).Time := Nanos;
end;

function TMemoryFiles.ReadAll(const Path: string): TBytes;
begin
  var F := Find(Path);
  if F.Size = Length(F.Data) then
    Exit(F.Data);
  Result := Copy(F.Data, 0, F.Size);
end;

function TMemoryFiles.Open(const Path: string; Mode: TFileMode; Access: TFileAccess): TStream;
begin
  if Find(Path) = nil then
    Add(Path, nil);
  var F := Find(Path);
  if (Mode = TFileMode.fmTruncate) or (Mode = TFileMode.fmCreateNew) then
  begin
    F.Data := nil;
    F.Size := 0;
    F.Time := TInstant.Now.ToUnixNanos;
  end;
  Result := TMemoryFileStream.Create(F, Mode = TFileMode.fmAppend);
end;

function TMemoryFiles.List(const Path: string): TArray<string>;
begin
  Result := nil;
  for var Name in FFiles.Keys do
    if (Name <> '/') and (TPath.GetDirectoryName(Name) = Path) then
      Result := Result + [TPath.GetFileName(Name)];
end;

procedure TMemoryFiles.CreateDirectory(const Path: string);
begin
  AddDirectory(Path);
end;

procedure TMemoryFiles.Rename(const Source, Target: string);
begin
  var F := Find(Source);
  FFiles.Remove(Source);
  FFiles.AddOrSetValue(Target, F);
end;

function TMemoryFiles.Allows(const Path: string): Boolean;
begin
  Result := True;
end;

constructor TMemoryFileStream.Create(AFile: TMemoryFile; Append: Boolean);
begin
  inherited Create;
  FFile := AFile;
  FAppend := Append;
end;

function TMemoryFileStream.GetSize: Int64;
begin
  Result := FFile.Size;
end;

function TMemoryFileStream.Read(var Buffer: TBytes; Offset, Count: Integer): Integer;
begin
  Result := 0;
  while (Result < Count) and (FAt < FFile.Size) do
  begin
    Buffer[Offset + Result] := FFile.Data[FAt];
    Inc(Result);
    Inc(FAt);
  end;
end;

function TMemoryFileStream.Write(const Buffer: TBytes; Offset, Count: Integer): Integer;
begin
  if FAppend then
    FAt := FFile.Size;
  var Finish := Integer(FAt) + Count;
  if Finish > Length(FFile.Data) then
  begin
    var Grown := FFile.Data;
    SetLength(Grown, Finish * 2);
    FFile.Data := Grown;
  end;
  for var I := 0 to Count - 1 do
    FFile.Data[FAt + I] := Buffer[Offset + I];
  FAt := Finish;
  if Finish > FFile.Size then
    FFile.Size := Finish;
  FFile.Time := TInstant.Now.ToUnixNanos;
  Result := Count;
end;

function TMemoryFileStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  if Origin = TSeekOrigin.soCurrent then
    FAt := FAt + Offset
  else if Origin = TSeekOrigin.soEnd then
    FAt := FFile.Size + Offset
  else
    FAt := Offset;
  Result := FAt;
end;

end.
