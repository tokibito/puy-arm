unit Arm.Files;

// The files, pipes and other things behind the descriptors of the guest. Reads go to the host as
// they are; writes only below the working directory and a directory of its own for temporary
// files (DECISIONS.md D-05).

interface

uses
  System.Classes,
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
    Stream: TFileStream;
    Pipe: TPipe;
    NonBlocking: Boolean;
    // What is in a directory, and the next one to list
    Entries: TArray<string>;
    Position: Integer;
    constructor Create(AKind: TGuestFileKind);
  end;

  TWritableRoots = class(TRefObject)
  private
    FRoots: TArray<string>;
  public
    constructor Create(const Roots: TArray<string>);
    function Allows(const Path: string): Boolean;
  end;

function IsDirectory(const Path: string): Boolean;
function PathExists(const Path: string): Boolean;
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

constructor TWritableRoots.Create(const Roots: TArray<string>);
begin
  inherited Create;
  FRoots := Roots;
end;

function IsLink(const Path: string): Boolean;
begin
  try
    Result := TFileAttribute.faSymLink in TFile.GetAttributes(Path, False);
  except
    on Exception do
      Result := False; // it does not exist
  end;
end;

function TWritableRoots.Allows(const Path: string): Boolean;
begin
  var Full := TPath.GetFullPath(Path);
  for var Root in FRoots do
  begin
    if (Full <> Root) and not Full.StartsWith(IncludeTrailingPathDelimiter(Root)) then
      Continue;
    // A link below the root could lead out of it
    var Part := Full;
    while (Length(Part) > Length(Root)) and not IsLink(Part) do
      Part := TPath.GetDirectoryName(Part);
    if Length(Part) <= Length(Root) then
      Exit(True);
  end;
  Result := False;
end;

function IsDirectory(const Path: string): Boolean;
begin
  Result := TDirectory.Exists(Path);
end;

function PathExists(const Path: string): Boolean;
begin
  Result := TFile.Exists(Path) or TDirectory.Exists(Path);
end;

function PathNumber(const Path: string): Int64;
begin
  // FNV-1a, 32 bits
  Result := 2166136261;
  for var B in TEncoding.UTF8.GetBytes(TPath.GetFullPath(Path)) do
    Result := ((Result xor B) * 16777619) and $FFFFFFFF;
end;

end.
