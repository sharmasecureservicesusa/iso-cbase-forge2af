#Requires -Version 5.1
# Bakes the machine-wide, generalizable parts of servercoredeploy.ps1,
# winssh.ps1 and tailscale.ps1 into the image. Anything that depends on the
# deployed instance (hostname, auth keys, tailscale up, GUI apps) is left to
# packer/scripts/firstboot.ps1, which Cloudbase-Init runs via LocalScripts.
#
# Source (for provenance):
# https://gist.github.com/adminsharmasecureservicescausa/baf421e2e33c55ed9ee87c2f11130639
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step([string]$msg) { Write-Host "=== $msg ===" -ForegroundColor Cyan }

# --- local admin accounts (generalizable: same accounts on every clone) ------
Write-Step 'Creating local admin accounts'
$localadminacts = @('svradmin','netadmin','machinelogin','autouser','ntsysrunner')
# Password comes from the WIN_ADMINISTRATOR_PASSWORD org secret, injected by
# Packer as an environment variable; never hardcoded.
if (-not $env:BAKE_LOCALADMIN_PASSWORD) { throw 'BAKE_LOCALADMIN_PASSWORD is not set' }
$userpass = ConvertTo-SecureString $env:BAKE_LOCALADMIN_PASSWORD -AsPlainText -Force
foreach ($user in $localadminacts) {
    if (-not (Get-LocalUser -Name $user -ErrorAction SilentlyContinue)) {
        New-LocalUser $user -Password $userpass -FullName $user -Description 'Local Admin Account' | Out-Null
    }
    Add-LocalGroupMember -Group 'Administrators' -Member $user -ErrorAction SilentlyContinue
}
Remove-Variable userpass

# --- RDP / power / remoting --------------------------------------------------
Write-Step 'Enabling RDP, power plan and PSRemoting'
Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
powercfg /s 8c5e7cd5-532b-4b0a-9230-b5028727b471 | Out-Null
Enable-PSRemoting -Force -SkipNetworkProfileCheck | Out-Null
Set-ExecutionPolicy Bypass -Scope LocalMachine -Force
Install-PackageProvider -Name NuGet -Force | Out-Null
Register-PSRepository -Default -ErrorAction SilentlyContinue
Set-PSRepository -Name PSGallery -InstallationPolicy Trusted -ErrorAction SilentlyContinue

# --- firewall (generalizable port set from the gist) ------------------------
Write-Step 'Creating DevOps firewall rules'
$DevOpsPorts = '20-22, 25, 37, 41, 53, 80-81, 112, 119, 141, 161-162, 286, 389, 443, 445, 450, 455, 465, 500, 636, 750, 990-993, 1080-1082, 1433, 1716, 2076, 3389, 5900-5910, 5985-5986, 6443-6448, 7000-7010, 7443-7448, 8000-8010, 8080-8084, 8443-8448, 9000-9010, 9443-9448, 9991-9999, 21688-21699'
foreach ($proto in 'TCP','UDP') {
    $name = "DevOps-$proto-In"
    if (-not (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -Enabled True -LocalPort $DevOpsPorts -Protocol $proto -Direction Inbound `
            -Profile Domain,Private -Action Allow -DisplayName $name -ErrorAction SilentlyContinue | Out-Null
    }
}

# --- package managers and the generalizable toolchain -----------------------
Write-Step 'Installing Chocolatey'
if (-not (Get-Command choco -ErrorAction SilentlyContinue)) {
    Invoke-Expression ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
} else { choco upgrade chocolatey -y --no-progress | Out-Null }
$env:Path = [System.Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [System.Environment]::GetEnvironmentVariable('Path','User')
choco feature disable --name=checksumFiles | Out-Null
choco feature enable --name=allowEmptyChecksums | Out-Null

# Only generalizable/headless tools: virtio + QEMU guest agent, cloud CLIs,
# runtimes and shells. GUI/IDE packages (wingetapps.ps1) are NOT baked.
$chocoTools = @(
    'sysinternals','openssl','vcredist140','jq','ripgrep','fzf','gh','oh-my-posh',
    'nodejs-lts','python313','golang','rclone','azure-cli','awscli','kubernetes-cli',
    'terraform --pre','wget','nuget.commandline','openssh --pre','msys2','dotnet-sdk',
    'procdump','RedHat.VirtIO','SoftwareFreedomConservancy.QEMUGuestAgent'
)
foreach ($tool in $chocoTools) {
    Write-Host "choco install $tool"
    & cmd.exe /c "choco install $tool --confirm --no-progress --ignorechecksum --allowemptychecksumsecure" | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Warning "choco install $tool exited $LASTEXITCODE" }
}

Write-Step 'Installing Scoop (global)'
$env:SCOOP = 'C:\ProgramData\scoop'
$env:SCOOP_GLOBAL = 'C:\ProgramData\scoop\global'
[Environment]::SetEnvironmentVariable('SCOOP', $env:SCOOP, 'Machine')
[Environment]::SetEnvironmentVariable('SCOOP_GLOBAL', $env:SCOOP_GLOBAL, 'Machine')
if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
    Invoke-RestMethod -Uri https://get.scoop.sh -OutFile "$env:TEMP\install_scoop.ps1"
    & "$env:TEMP\install_scoop.ps1" -RunAsAdmin
    Remove-Item "$env:TEMP\install_scoop.ps1" -Force -ErrorAction SilentlyContinue
    $env:Path += ";$env:SCOOP\shims"
}
& scoop install 7zip git sudo aria2 --global --no-cache 2>&1 | Out-Null

# --- OpenSSH server (generalizable part of winssh.ps1) ----------------------
Write-Step 'Installing OpenSSH server'
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue
if ($cap -and $cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name $cap.Name | Out-Null }
Set-Service sshd -StartupType Automatic -ErrorAction SilentlyContinue
Start-Service sshd -ErrorAction SilentlyContinue
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
        -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
}
$SshDir = "$env:ProgramData\ssh"
New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
$AuthFile = Join-Path $SshDir 'administrators_authorized_keys'
[IO.File]::WriteAllLines($AuthFile, [string[]]@(
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEBN7BqnYGoEQwe8zZTNd/YAJFygJ5Vi8vPTxqC78IBH orgautomation@ghenterprise'
), (New-Object Text.ASCIIEncoding))
icacls.exe $AuthFile /inheritance:r /grant '*S-1-5-18:F' /grant '*S-1-5-32-544:F' | Out-Null

# --- Tailscale MSI only (generalizable part of tailscale.ps1) ----------------
# 'tailscale up' with auth key + hostname is instance-specific -> firstboot.ps1
Write-Step 'Installing Tailscale (MSI only)'
$tsDir = "$env:ProgramFiles\Tailscale"
if (-not (Test-Path "$tsDir\tailscale.exe")) {
    $tsMsi = Join-Path $env:TEMP 'tailscale-setup.msi'
    Invoke-WebRequest 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi' -OutFile $tsMsi -UseBasicParsing
    $q = Start-Process msiexec.exe -ArgumentList @('/i', "`"$tsMsi`"", '/qn', '/norestart') -Wait -PassThru -NoNewWindow
    if ($q.ExitCode -ne 0) { throw "Tailscale MSI exited $($q.ExitCode)" }
    Remove-Item $tsMsi -Force -ErrorAction SilentlyContinue
}

# --- first-boot script into Cloudbase-Init's LocalScripts -------------------
Write-Step 'Installing first-boot local script'
$cbRoot = "$env:ProgramFiles\Cloudbase Solutions\Cloudbase-Init"
$localScripts = Join-Path $cbRoot 'LocalScripts'
New-Item -ItemType Directory -Force -Path $localScripts | Out-Null
# Packer's file provisioner staged this in the guest before this script ran.
$staged = 'C:\Windows\Temp\firstboot.ps1'
if (-not (Test-Path -LiteralPath $staged)) { throw "firstboot.ps1 was not staged at $staged" }
Copy-Item -LiteralPath $staged -Destination (Join-Path $localScripts '01-winuuup-firstboot.ps1') -Force
Remove-Item -LiteralPath $staged -Force

Write-Host 'Generalized baking complete.' -ForegroundColor Green
