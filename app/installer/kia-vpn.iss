; Kia VPN installer. Needs administrator once: it registers a task that starts the app with full rights,
; so selected-apps mode and the kill switch work without asking for permission on every launch.
#define AppName "Kia VPN"
#define AppVersion "0.4.2"
#define Src "..\dist\stage_win"

[Setup]
AppId={{6F1B3A52-8C47-4E0E-9B64-KIAVPN000001}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=Kia VPN
DefaultDirName={autopf}\Kia VPN
DefaultGroupName=Kia VPN
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\dist\out
OutputBaseFilename=Kia-VPN-Setup
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\kia_vpn.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Shortcuts:"
Name: "openvpn"; Description: "Install OpenVPN components (needed for the OpenVPN and SoftEther tabs)"; GroupDescription: "Components:"

[Files]
Source: "{#Src}\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs ignoreversion
Source: "register-task.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "deps\OpenVPN-2.7.10-I001-amd64.msi"; DestDir: "{app}\deps"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\Kia VPN"; Filename: "{sys}\schtasks.exe"; Parameters: "/run /tn ""Kia VPN"""; IconFilename: "{app}\kia_vpn.exe"; WorkingDir: "{app}"; Flags: runminimized
Name: "{autodesktop}\Kia VPN"; Filename: "{sys}\schtasks.exe"; Parameters: "/run /tn ""Kia VPN"""; IconFilename: "{app}\kia_vpn.exe"; WorkingDir: "{app}"; Flags: runminimized; Tasks: desktopicon

[Run]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -ExecutionPolicy Bypass -File ""{app}\register-task.ps1"" -Exe ""{app}\kia_vpn.exe"" -User ""{username}"""; Flags: runhidden; StatusMsg: "Registering the launcher..."
Filename: "{sys}\msiexec.exe"; Parameters: "/i ""{app}\deps\OpenVPN-2.7.10-I001-amd64.msi"" /qn /norestart ADDLOCAL=OpenVPN,Drivers.TAPWindows6,Drivers.OvpnDco"; Flags: runhidden waituntilterminated; Tasks: openvpn; StatusMsg: "Installing OpenVPN components..."
Filename: "{sys}\schtasks.exe"; Parameters: "/run /tn ""Kia VPN"""; Description: "Start Kia VPN"; Flags: runhidden postinstall nowait skipifsilent

[UninstallRun]
Filename: "{sys}\taskkill.exe"; Parameters: "/im kia_vpn.exe /f"; Flags: runhidden; RunOnceId: "KillApp"
Filename: "{sys}\taskkill.exe"; Parameters: "/im sing-box.exe /f"; Flags: runhidden; RunOnceId: "KillCore"
Filename: "{sys}\schtasks.exe"; Parameters: "/delete /tn ""Kia VPN"" /f"; Flags: runhidden; RunOnceId: "DelTask"
