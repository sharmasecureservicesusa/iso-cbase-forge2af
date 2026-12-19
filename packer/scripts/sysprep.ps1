#Requires -Version 5.1
# Generalize the image with Cloudbase-Init's Unattend.xml + Sysprep, then shut
# down so Packer can capture the raw disk. This is the last provisioner.
$ErrorActionPreference = 'Stop'

$cbRoot  = "$env:ProgramFiles\Cloudbase Solutions\Cloudbase-Init"
$conf    = Join-Path $cbRoot 'conf'
$unattendConf = Join-Path $conf 'cloudbase-init-unattend.conf'
$unattendXml  = Join-Path $conf 'Unattend.xml'
if (-not (Test-Path $unattendXml)) { throw "Cloudbase-Init Unattend.xml not found at $unattendXml" }

# Clean up build-time artifacts that must not be baked into the golden image.
Remove-Item -LiteralPath "$env:ProgramData\winuup\firstboot.log" -Force -ErrorAction SilentlyContinue
Get-ChildItem -Path $env:TEMP -Recurse -File -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue

Write-Host 'Running Sysprep /generalize /oobe /shutdown'
$sysprep = Join-Path $env:WINDIR 'System32\Sysprep\sysprep.exe'
$p = Start-Process -FilePath $sysprep -ArgumentList @(
    '/generalize', '/oobe', '/shutdown', "/unattend:`"$unattendXml`""
) -Wait -PassThru -NoNewWindow
if ($p.ExitCode -ne 0) { throw "sysprep exited $($p.ExitCode)" }

Write-Host 'Sysprep complete; machine is shutting down.'
exit 0
