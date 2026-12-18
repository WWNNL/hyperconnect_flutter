; Inno Setup installer for HyperConnect (Windows x64)
#ifndef MyRoot
  #define MyRoot "."
#endif
#ifndef MyVersion
  #define MyVersion "0.1.0"
#endif
#define MyAppName "HyperConnect"
#define MyAppVersion MyVersion
#define MyAppPublisher "WWNNL"
#define MyAppExeName "hyperconnect_flutter.exe"

[Setup]
AppId={{8E4B0D2B-7D9B-4A3E-A1C0-5C8D9F6A2F10}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\HyperConnect
DefaultGroupName=HyperConnect
DisableProgramGroupPage=yes
OutputDir={#MyRoot}\dist\windows\installer
OutputBaseFilename=hyperconnect_flutter-{#MyAppVersion}-windows-x64-setup
SetupIconFile={#MyRoot}\packaging\common\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=dialog

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#MyRoot}\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,HyperConnect}"; Flags: nowait postinstall skipifsilent
