; BoostBar for Windows installer (Inno Setup 6).
; Per-user install into %LOCALAPPDATA%\Programs\BoostBar: no admin prompt, and updates install silently.
;   ISCC /DVersion=1.3.73 /DBuildDir=..\..\build\win windows\installer\BoostBar.iss

#ifndef Version
  #define Version "0.0.0"
#endif
#ifndef BuildDir
  #define BuildDir "..\..\build\win"
#endif

[Setup]
AppId={{9C1E5B2A-4B7D-4E0B-9F43-6B0B2C1E7A11}
AppName=BoostBar
AppVersion={#Version}
AppVerName=BoostBar {#Version}
AppPublisher=MacsBoost
AppPublisherURL=https://macsboost.com
AppSupportURL=https://github.com/macsboost/BoostBar
AppUpdatesURL=https://github.com/macsboost/BoostBar/releases
AppCopyright=© 2026 MacsBoost / X1 Racing. MIT License.
VersionInfoVersion={#Version}
DefaultDirName={localappdata}\Programs\BoostBar
DisableDirPage=auto
DisableProgramGroupPage=yes
DisableReadyPage=yes
PrivilegesRequired=lowest
OutputDir={#BuildDir}\out
OutputBaseFilename=BoostBar-Setup
SetupIconFile=..\Shared\BoostBar.ico
UninstallDisplayIcon={app}\BoostBar.exe
UninstallDisplayName=BoostBar
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=force
RestartApplications=no
MinVersion=10.0.17763
LicenseFile=..\..\LICENSE

[Tasks]
Name: "startup"; Description: "Start BoostBar when I sign in"
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked

[Files]
Source: "{#BuildDir}\app\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs; Excludes: "*.pdb"
; The screen savers aren't in here any more: they're the "Greatest Thing Since Flying Bread Screensaver Pack", downloaded
; on request (see [Code]) by BoostBar.exe --install-savers, which checks the download against its published SHA-256.

[Icons]
Name: "{userprograms}\BoostBar"; Filename: "{app}\BoostBar.exe"
Name: "{userdesktop}\BoostBar"; Filename: "{app}\BoostBar.exe"; Tasks: desktopicon

[Registry]
; first install only: a silent update keeps whatever the user chose in Settings ▸ General ▸ Startup
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "BoostBar"; \
  ValueData: """{app}\BoostBar.exe"" --login"; Tasks: startup; Flags: uninsdeletevalue; Check: not WizardSilent

[Run]
Filename: "{app}\BoostBar.exe"; Description: "Launch BoostBar"; Flags: nowait postinstall skipifsilent
Filename: "{app}\BoostBar.exe"; Flags: nowait; Check: WizardSilent

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/IM BoostBar.exe /F"; Flags: runhidden; RunOnceId: "KillBoostBar"

[InstallDelete]
; renamed in 1.3.105 (Jet Racers → Watercraft Racing)
Type: files; Name: "{app}\BoostBarJetRacers.scr"

[UninstallDelete]
Type: filesandordirs; Name: "{localappdata}\BoostBar\WebView2"
; the screensaver pack, unpacked next to BoostBar.exe
Type: files; Name: "{app}\*.scr"
Type: files; Name: "{app}\BoostBarSaver.exe*"
Type: files; Name: "{app}\Microsoft.Web.WebView2.*.dll"
Type: filesandordirs; Name: "{app}\runtimes"
Type: filesandordirs; Name: "{app}\savers"

[Code]
// Give a running BoostBar (that just launched this updater) a moment to quit, then make sure it's gone.
function InitializeSetup(): Boolean;
var
  i, rc: Integer;
begin
  for i := 0 to 20 do
  begin
    if not CheckForMutexes('Local\MacsBoost.BoostBar') then break;
    Sleep(250);
  end;
  if CheckForMutexes('Local\MacsBoost.BoostBar') then
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/IM BoostBar.exe /F', '', SW_HIDE, ewWaitUntilTerminated, rc);
  Result := True;
end;

// ---- the screensaver pack ----
// MessageBoxTimeoutW: a message box that closes itself (returns 32000) after the timeout.
function MessageBoxTimeout(hWnd: HWND; lpText, lpCaption: String; uType: Cardinal; wLanguageId: Word; dwMilliseconds: Cardinal): Integer;
  external 'MessageBoxTimeoutW@user32.dll stdcall';

procedure CurStepChanged(CurStep: TSetupStep);
var
  r, rc: Integer;
begin
  if (CurStep <> ssPostInstall) or WizardSilent then exit;
  // already there (an earlier install, or downloaded from BoostBar): BoostBar keeps it at its own version
  if FileExists(ExpandConstant('{app}\BoostBarSaver.exe')) then exit;
  r := MessageBoxTimeout(WizardForm.Handle,
    'Install the Greatest Thing Since Flying Bread Screensaver Pack?' + #13#10#13#10 +
    'X1 SkyRacer Flying Cars, Starships, Starlink and Watercraft Racing as real Windows screen savers (a separate download, about 10 MB).' + #13#10#13#10 +
    'It installs on its own in 10 seconds unless you choose No. You can add or remove it later in BoostBar > Settings > Screen Saver.',
    'BoostBar', $4 or $20 or $10000, 0, 10000);   // MB_YESNO, MB_ICONQUESTION, MB_SETFOREGROUND
  RegWriteDWordValue(HKEY_CURRENT_USER, 'Software\MacsBoost\BoostBar', 'saverPackAsked', 1);
  if r = 7 then exit;   // IDNO (IDYES = 6; 32000 = timed out, which counts as yes)
  WizardForm.StatusLabel.Caption := 'Downloading the Greatest Thing Since Flying Bread Screensaver Pack...';
  WizardForm.ProgressGauge.Style := npbstMarquee;
  if not Exec(ExpandConstant('{app}\BoostBar.exe'), '--install-savers', '', SW_HIDE, ewWaitUntilTerminated, rc) or (rc <> 0) then
    MsgBox('The screensaver pack couldn''t be downloaded right now. You can install it later in BoostBar > Settings > Screen Saver.', mbInformation, MB_OK);
  WizardForm.ProgressGauge.Style := npbstNormal;
end;
