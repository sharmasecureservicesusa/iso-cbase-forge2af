#Requires -Version 5.1
# Installs Cloudbase-Init and configures it to run LocalScripts at first boot.
# Runs in the Packer guest while the machine is still specialized, so everything
# written here survives Sysprep into the generalized image.
$ErrorActionPreference = 'Stop'

$root    = "$env:ProgramFiles\Cloudbase Solutions\Cloudbase-Init"
$conf    = Join-Path $root 'conf'
$scripts = Join-Path $root 'LocalScripts'
$log     = Join-Path $root 'log'

# --- installer (pinned stable build; override via env if needed) -------------
$msiUrl = if ($env:CLOUDBASE_INIT_MSI) { $env:CLOUDBASE_INIT_MSI } else {
    'https://cloudbase.it/downloads/CloudbaseInitSetup_Stable_x64.msi'
}
$msi = Join-Path $env:TEMP 'CloudbaseInitSetup.msi'
Write-Host "Downloading Cloudbase-Init from $msiUrl"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -Uri $msiUrl -OutFile $msi -UseBasicParsing
$p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$msi`"", '/qn', '/norestart') -Wait -PassThru -NoNewWindow
if ($p.ExitCode -ne 0) { throw "Cloudbase-Init installer exited $($p.ExitCode)" }
Remove-Item $msi -Force -ErrorAction SilentlyContinue

if (-not (Test-Path $conf)) { throw "Cloudbase-Init conf dir not found at $conf" }
New-Item -ItemType Directory -Force -Path $scripts, $log | Out-Null

# Machine-wide config: NoCloud config-drive for real clouds, EmptyMetadataService
# as a fallback so LocalScripts still runs without a cloud metadata source.
# Plugins are restricted to idempotent / metadata-independent ones plus
# LocalScripts; user/password plugins are left to userdata on deployment.
$ini = @"
[DEFAULT]
username=Admin
groups=Administrators
inject_user_password=true
first_logon_behaviour=no
config_drive_raw_hhd=true
config_drive_cdrom=true
config_drive_vfat=true
bsdtar_path=$root\bin\bsdtar.exe
verbose=true
debug=true
logdir=$log\
logfile=cloudbase-init.log
default_log_levels=comtypes=INFO,suds=INFO,iso8601=WARN
logging_serial_port_settings=
mtu_use_dhcp_config=true
ntp_use_dhcp_config=true
local_scripts_path=$scripts\
metadata_services=cloudbaseinit.metadata.services.nocloudservice.NoCloudConfigDriveService,cloudbaseinit.metadata.services.configdrive.ConfigDriveService,cloudbaseinit.metadata.services.base.EmptyMetadataService
plugins=cloudbaseinit.plugins.common.mtu.MTUPlugin,cloudbaseinit.plugins.windows.ntpclient.NTPClientPlugin,cloudbaseinit.plugins.windows.extendvolumes.ExtendVolumesPlugin,cloudbaseinit.plugins.common.localscripts.LocalScriptsPlugin,cloudbaseinit.plugins.common.userdata.UserDataPlugin
allow_reboot=false
stop_service_on_exit=false
"@
Set-Content -LiteralPath (Join-Path $conf 'cloudbase-init.conf') -Value $ini -Encoding UTF8

# Sysprep-phase config: minimum plugins, no local scripts during specialize.
$unattendIni = @"
[DEFAULT]
username=Admin
groups=Administrators
inject_user_password=true
config_drive_raw_hhd=true
config_drive_cdrom=true
bsdtar_path=$root\bin\bsdtar.exe
verbose=true
debug=true
logdir=$log\
logfile=cloudbase-init-unattend.log
default_log_levels=comtypes=INFO,suds=INFO,iso8601=WARN
logging_serial_port_settings=
mtu_use_dhcp_config=true
ntp_use_dhcp_config=true
metadata_services=cloudbaseinit.metadata.services.base.EmptyMetadataService
plugins=cloudbaseinit.plugins.common.mtu.MTUPlugin,cloudbaseinit.plugins.common.sethostname.SetHostNamePlugin
allow_reboot=false
stop_service_on_exit=false
"@
Set-Content -LiteralPath (Join-Path $conf 'cloudbase-init-unattend.conf') -Value $unattendIni -Encoding UTF8

# do not start cloudbase-init before sysprep / generalize
Set-Service cloudbase-init -StartupType Manual -ErrorAction SilentlyContinue

Write-Host 'Cloudbase-Init installed and configured.'
