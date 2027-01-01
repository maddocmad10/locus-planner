#define AppName "Locus Planner"
#define AppVersion GetEnv("LOCUS_VERSION")
#if AppVersion == ""
  #error "LOCUS_VERSION is not set. The release workflow derives it from pubspec.yaml; local installer builds must set it too."
#endif
#define AppPublisher GetEnv("LOCUS_WINDOWS_PUBLISHER")
#if AppPublisher == ""
  #error "Set LOCUS_WINDOWS_PUBLISHER to the verified publisher name."
#endif

[Setup]
AppId={{A67F4A21-2F9B-4F29-9B14-2D0A1B7E5D21}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher={#AppPublisher}
MinVersion=10.0.17763
DefaultDirName={autopf}\Locus Planner
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog commandline
DefaultGroupName=Locus Planner
OutputDir=..\dist
OutputBaseFilename=LocusPlanner-Setup-{#AppVersion}
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
Compression=lzma2
SolidCompression=yes
CloseApplications=yes
WizardStyle=modern
UninstallDisplayIcon={app}\locus_planner.exe

[Files]
Source: "..\dist\LocusPlanner\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\Locus Planner"; Filename: "{app}\locus_planner.exe"; AppUserModelID: "LocusPlanner.Desktop"
Name: "{autodesktop}\Locus Planner"; Filename: "{app}\locus_planner.exe"; Tasks: desktopicon; AppUserModelID: "LocusPlanner.Desktop"

[Registry]
Root: HKA; Subkey: "Software\Classes\locus"; ValueType: string; ValueName: ""; ValueData: "URL:Locus"; Flags: uninsdeletekey
Root: HKA; Subkey: "Software\Classes\locus"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKA; Subkey: "Software\Classes\locus\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: "{app}\locus_planner.exe,0"
Root: HKA; Subkey: "Software\Classes\locus\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\locus_planner.exe"" ""%1"""

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional icons:"; Flags: unchecked
Name: "privatefirewall"; Description: "Allow device sync on private local networks"; Check: IsAdminInstallMode

[Run]
Filename: "{app}\locus_planner.exe"; Description: "Launch Locus Planner"; Flags: postinstall nowait skipifsilent

[Code]
function UpdateFirewall(Protocol, Port: String; Add: Boolean): Boolean;
var
  Rule, ProgramFilter, Args: String;
  Status: Integer;
begin
  Rule := 'name="Locus Planner LAN sync ' + Protocol + '"';
  ProgramFilter := ' program="' + ExpandConstant('{app}\locus_planner.exe') + '"';
  Exec(ExpandConstant('{sys}\netsh.exe'),
    'advfirewall firewall delete rule ' + Rule + ProgramFilter,
    '', SW_HIDE, ewWaitUntilTerminated, Status);
  Result := True;
  if Add then begin
    Args := 'advfirewall firewall add rule ' + Rule + ProgramFilter +
      ' dir=in action=allow profile=private remoteip=localsubnet protocol=' +
      Protocol + ' localport=' + Port;
    Result := Exec(ExpandConstant('{sys}\netsh.exe'), Args,
      '', SW_HIDE, ewWaitUntilTerminated, Status) and (Status = 0);
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  TcpAdded, UdpAdded: Boolean;
begin
  if (CurStep = ssPostInstall) and IsAdminInstallMode then begin
    if not WizardIsTaskSelected('privatefirewall') then begin
      UpdateFirewall('TCP', '43821', False);
      UpdateFirewall('UDP', '43822', False);
      exit;
    end;
    TcpAdded := UpdateFirewall('TCP', '43821', True);
    UdpAdded := UpdateFirewall('UDP', '43822', True);
    if not (TcpAdded and UdpAdded) then begin
      UpdateFirewall('TCP', '43821', False);
      UpdateFirewall('UDP', '43822', False);
      Log('Warning: the optional private-network firewall rules could not be configured.');
      if not WizardSilent then
        MsgBox('The private-network firewall rules could not be configured. See Device Sync in Locus Settings for help.', mbInformation, MB_OK);
    end;
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  RunKey, Command: String;
begin
  if CurUninstallStep <> usUninstall then exit;
  if IsAdminInstallMode then begin
    UpdateFirewall('TCP', '43821', False);
    UpdateFirewall('UDP', '43822', False);
  end;
  RunKey := 'Software\Microsoft\Windows\CurrentVersion\Run';
  if RegQueryStringValue(HKCU, RunKey, 'Locus Planner', Command) then
    if CompareText(Command, '"' + ExpandConstant('{app}\locus_planner.exe') + '"') = 0 then
      RegDeleteValue(HKCU, RunKey, 'Locus Planner');
end;
