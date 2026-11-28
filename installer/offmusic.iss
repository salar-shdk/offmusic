; Inno Setup script for the offmusic Windows (x64) installer.
; Build:  iscc /DAppVersion=1.4.9 installer\offmusic.iss
; Expects `flutter build windows --release` to have been run, with
; windows\tools\yt-dlp.exe present so it gets bundled.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#define AppName "offmusic"
#define BuildDir "..\build\windows\x64\runner\Release"

[Setup]
AppId={{6C1D8B5E-4F2A-4C57-9E43-0FF7A1C0B3D2}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=offmusic
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
; Per-user install by default (no admin prompt). The folder stays writable,
; so the bundled yt-dlp can update itself.
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\installer-out
OutputBaseFilename=offmusic-{#AppVersion}-windows-x64-setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\offmusic.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Shortcuts:"; Flags: unchecked

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\offmusic.exe"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\offmusic.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\offmusic.exe"; Description: "Launch {#AppName}"; Flags: nowait postinstall skipifsilent
