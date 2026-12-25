; The installer for Palimpsest, built with Inno Setup 6 (jrsoftware.org).
;
;   ISCC.exe /DAppVersion=<version> installer\palimpsest.iss
;
; or, with the folder and the version worked out, tool\installer.ps1.
;
; It copies the built app into the person's own Programs folder, adds a
; Start menu entry and an uninstaller, and nothing else by itself: no
; driver, no service, nothing that starts with Windows. One box, unticked,
; lists Palimpsest under "Open with" for PDF files; it never makes itself
; the default. It asks for no administrator rights, because Palimpsest
; itself needs none.
;
; Its main use is updating: run over an installed copy, it replaces every
; file. An open window is asked to close (the mutex below). The unseen
; `palimpsest.exe --mcp` copies that carry an assistant's requests have no
; window anyone could close, so setup and uninstall end those themselves:
; they hold nothing, and the assistant's host starts a new one when it
; reconnects (the [Code] section).
; The workflow in .github/workflows/windows.yml builds it, installs it,
; installs over it and uninstalls it again.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
; The folder with palimpsest.exe in it, as `flutter build windows` leaves it.
#ifndef SourceDir
  #define SourceDir "..\app\build\windows\x64\runner\Release"
#endif
#ifndef OutputDir
  #define OutputDir "..\dist\setup"
#endif
; /DTestInstall builds a setup that can be tried beside an installed
; Palimpsest without touching it or being held up by it: another identity,
; another name (so another folder and Start menu entry), and a mark of its
; own for "a window is open", which a test raises by hand.
; tool\installer.ps1 -Test builds this one.
#ifdef TestInstall
  #define AppGuid "9FA39566-959E-4124-A58D-2B79FD673D39"
  #define AppTitle "Palimpsest (test)"
  #define Mark "-test"
#else
  #define AppGuid "6E0B6C0B-5B0E-4B55-9B6C-2D1F6B0C7A41"
  #define AppTitle "Palimpsest"
  #define Mark ""
#endif
; app/windows/runner/main.cpp holds a mutex of this name while a window of
; Palimpsest is open, so setup and uninstall can ask for it to be closed.
#define RunningMutex "PalimpsestRunning-6E0B6C0B-5B0E-4B55-9B6C-2D1F6B0C7A41" + Mark
; What "Open with" lists, when that box is ticked.
#define ProgId "Palimpsest.Document" + Mark

[Setup]
AppId={{{#AppGuid}}
AppName={#AppTitle}
AppVersion={#AppVersion}
AppVerName={#AppTitle} {#AppVersion}
AppPublisher=Palimpsest contributors
VersionInfoVersion={#AppVersion}
VersionInfoDescription={#AppTitle} setup
DefaultDirName={localappdata}\Programs\{#AppTitle}
DefaultGroupName={#AppTitle}
DisableProgramGroupPage=yes
; Palimpsest runs as the person who uses it and keeps its settings in
; that person's profile: nothing here needs an administrator.
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
AppMutex={#RunningMutex}
CloseApplications=yes
RestartApplications=no
; The "Open with" box changes what Explorer offers for a PDF.
ChangesAssociations=yes
OutputDir={#OutputDir}
#ifdef TestInstall
OutputBaseFilename=Palimpsest-{#AppVersion}-test-setup
#else
OutputBaseFilename=Palimpsest-{#AppVersion}-setup
#endif
SetupIconFile=..\app\windows\runner\resources\app_icon.ico
WizardStyle=modern
WizardSmallImageFile=mark.png
InfoBeforeFile=before.txt
UninstallDisplayName={#AppTitle}
UninstallDisplayIcon={app}\palimpsest.exe
Compression=lzma2/max
SolidCompression=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Put a shortcut to Palimpsest on the &desktop"; Flags: unchecked
Name: "openwith"; Description: "List Palimpsest under &Open with for PDF files"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Excludes: "\README.md,\LICENSE.txt"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\README.md"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\LICENSE"; DestDir: "{app}"; DestName: "LICENSE.txt"; Flags: ignoreversion

[Icons]
Name: "{group}\{#AppTitle}"; Filename: "{app}\palimpsest.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\{#AppTitle}"; Filename: "{app}\palimpsest.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Registry]
; Only with the box ticked. A name for the file type and what opens it, and
; one value under .pdf that makes Explorer offer it. The person's default
; PDF app stays what it was.
Root: HKCU; Subkey: "Software\Classes\{#ProgId}"; ValueType: string; ValueName: ""; ValueData: "PDF document"; Flags: uninsdeletekey; Tasks: openwith
Root: HKCU; Subkey: "Software\Classes\{#ProgId}\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\palimpsest.exe,0"; Tasks: openwith
Root: HKCU; Subkey: "Software\Classes\{#ProgId}\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\palimpsest.exe"" ""%1"""; Tasks: openwith
Root: HKCU; Subkey: "Software\Classes\.pdf\OpenWithProgids"; ValueType: string; ValueName: "{#ProgId}"; ValueData: ""; Flags: uninsdeletevalue; Tasks: openwith

[Run]
Filename: "{app}\palimpsest.exe"; Description: "Open Palimpsest"; Flags: nowait postinstall skipifsilent

[Code]
// What setup has to do itself, because nobody can be asked to:
//
//   - end the `palimpsest.exe --mcp` copies started from the folder it is
//     about to replace. They are relays between an assistant and the
//     window and hold no state.
//   - notice a window open in another Windows session, and say so instead
//     of failing on a file in use.

function OpenProcess(Access: Cardinal; InheritHandle: Integer; ProcessId: Cardinal): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function TerminateProcess(Process: THandle; ExitCode: Cardinal): Integer;
  external 'TerminateProcess@kernel32.dll stdcall';
function WaitForSingleObject(Handle: THandle; Milliseconds: Cardinal): Cardinal;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(Handle: THandle): Integer;
  external 'CloseHandle@kernel32.dll stdcall';

function StartsWith(Text, Prefix: String): Boolean;
begin
  Result := CompareText(Copy(Text, 1, Length(Prefix)), Prefix) = 0;
end;

// Ends every unseen `--mcp` copy that runs from Folder, and counts the
// windows that run from it (a window is left alone: it is the person's to
// close). True once no helper is left, also when the copies
// could not be listed at all: then the files in use are found, and
// reported, when they are replaced.
function CloseHelpers(Folder: String; var Windows: Integer): Boolean;
var
  Locator, Service, List, Item: Variant;
  Index, Count: Integer;
  Path, Line: String;
  Process: THandle;
begin
  Result := True;
  Windows := 0;
  Folder := AddBackslash(Folder);
  try
    Locator := CreateOleObject('WbemScripting.SWbemLocator');
    Service := Locator.ConnectServer('.', 'root\cimv2');
    List := Service.ExecQuery(
      'SELECT ProcessId, ExecutablePath, CommandLine FROM Win32_Process ' +
      'WHERE Name = ''palimpsest.exe''');
    Count := List.Count;
    for Index := 0 to Count - 1 do
    begin
      Item := List.ItemIndex(Index);
      if VarIsNull(Item.ExecutablePath) or VarIsNull(Item.CommandLine) then
        Continue;
      Path := Item.ExecutablePath;
      Line := Item.CommandLine;
      if not StartsWith(Path, Folder) then Continue;
      if Pos(' --mcp', Line) = 0 then
      begin
        Log('A Palimpsest window is open, process ' + IntToStr(Item.ProcessId));
        Windows := Windows + 1;
        Continue;
      end;
      Log('Closing the assistant connection, process ' + IntToStr(Item.ProcessId));
      // PROCESS_TERMINATE or SYNCHRONIZE.
      Process := OpenProcess($00100001, 0, Item.ProcessId);
      if Process = 0 then
      begin
        Result := False;
        Continue;
      end;
      TerminateProcess(Process, 0);
      if WaitForSingleObject(Process, 5000) <> 0 then Result := False;
      CloseHandle(Process);
    end;
  except
    Log('The running copies could not be listed: ' + GetExceptionMessage);
  end;
  // A process is gone a moment before it lets go of its files.
  Sleep(300);
end;

function OpenMessage(Doing: String): String;
begin
  Result := 'Palimpsest is open. Close its window, then ' + Doing +
    '. Nothing was changed.';
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Windows: Integer;
begin
  Result := '';
  if not CloseHelpers(ExpandConstant('{app}'), Windows) then
    Result := 'An assistant is still connected to Palimpsest and its connection ' +
      'could not be closed. Close the assistant, then run this setup again.'
  else if Windows > 0 then
    Result := OpenMessage('run this setup again');
end;

function InitializeUninstall: Boolean;
var
  Windows: Integer;
begin
  CloseHelpers(ExpandConstant('{app}'), Windows);
  Result := Windows = 0;
  if not Result then
    SuppressibleMsgBox(OpenMessage('uninstall it'), mbError, MB_OK, IDOK);
end;
