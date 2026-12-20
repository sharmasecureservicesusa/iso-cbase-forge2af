#Requires -Version 5.1
<#
.SYNOPSIS
    Static guard for the Packer / Cloudbase-Init image pipeline.

.DESCRIPTION
    Verifies the division of labour that makes the image generalizable:
      * Packer uses the QEMU/KVM builder on the 16-core/600 GB runner
      * Cloudbase-Init is configured with LocalScripts and a Sysprep unattend
      * machine-wide settings are baked, instance-specific actions stay in
        firstboot.ps1 (tailscale up with hostname, userdata-driven S4 fetch)
      * Tailscale + S4 credentials are AES-sealed (Sysprep invalidates DPAPI
        blobs), never plaintext
      * the compressed raw image goes back to MEGA S4 as a private object
.EXAMPLE
    .\ci\test-cloudbase-image.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$failures = New-Object System.Collections.Generic.List[string]

function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "  [PASS] $Message" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Message" -ForegroundColor Red; $script:failures.Add($Message) }
}

$workflow = Get-Content -LiteralPath (Join-Path $root '.github/workflows/build-cloudbase-images.yml') -Raw
$hcl      = Get-Content -LiteralPath (Join-Path $root 'packer/cloudbase-init.pkr.hcl') -Raw
$install  = Get-Content -LiteralPath (Join-Path $root 'packer/scripts/install-cloudbase-init.ps1') -Raw
$bake     = Get-Content -LiteralPath (Join-Path $root 'packer/scripts/bake-generalized.ps1') -Raw
$seal     = Get-Content -LiteralPath (Join-Path $root 'packer/scripts/seal-credentials.ps1') -Raw
$first    = Get-Content -LiteralPath (Join-Path $root 'packer/scripts/firstboot.ps1') -Raw
$sysprep  = Get-Content -LiteralPath (Join-Path $root 'packer/scripts/sysprep.ps1') -Raw

Write-Host '--- 1. Packer QEMU/KVM build on the right runner ---'
Assert ($workflow -match 'runs-on:\s*\$\{\{ inputs\.runner \}\}') 'workflow uses the selectable runner input'
Assert ($workflow -match 'ubu32C128M1200gb') '32-core/1200 GB runner is offered (default)'
Assert ($workflow -match 'ubuntu-24\.04-16core') '16-core/600 GB runner is offered as the cheaper option'
Assert ($workflow -match 'packer (init|validate|build)') 'workflow runs packer init/validate/build'
Assert ($hcl -match 'source\s+"qemu"\s+"windows"') 'Packer uses the qemu builder'
Assert ($hcl -match 'accelerator\s*=\s*"kvm"') 'Packer uses KVM acceleration'
Assert ($hcl -match 'format\s*=\s*"raw"') 'Packer outputs a raw image'
Assert ($hcl -match 'communicator\s*=\s*"ssh"') 'Packer connects over SSH'
Assert ($hcl -match 'ssh_username' -and $hcl -match 'ssh_password') 'SSH credentials come from the admin password secret'
Assert ($hcl -match 'hostfwd=tcp::\{\{ \.SSHHostPort \}\}-:22') 'QEMU forwards the communicator port to sshd'
Assert ($hcl -match 'shutdown_command.*winuup-sysprep') 'sysprep is the shutdown command'

Write-Host '--- 2. Cloudbase-Init is configured for first boot + sysprep ---'
Assert ($install -match 'localscripts.LocalScriptsPlugin') 'cloudbase-init.conf enables LocalScriptsPlugin'
Assert ($install -match 'nocloudservice.NoCloudConfigDriveService') 'cloudbase-init.conf uses NoCloud config drive'
Assert ($install -match 'cloudbase-init-unattend.conf') 'unattend config is written'
Assert ($install -match 'local_scripts_path=') 'local_scripts_path is set'
Assert ($sysprep -match '/generalize') 'sysprep generalizes the image'
Assert ($bake -match 'LocalScripts.*01-winuuup-firstboot|01-winuuup-firstboot\.ps1') 'first-boot script is installed into LocalScripts'

Write-Host '--- 3. Baked vs deferred split ---'
# Baked (generalizable)
Assert ($bake -match 'Enable-PSRemoting') 'PSRemoting baked'
Assert ($bake -match 'New-NetFirewallRule') 'firewall rules baked'
Assert ($bake -match 'OpenSSH.Server') 'OpenSSH server baked'
Assert ($bake -match 'choco install') 'toolchain baked'
Assert ($bake -match 'tailscale-setup-latest-amd64\.msi') 'Tailscale MSI baked'
# Deferred (instance-specific)
Assert ($bake -notmatch 'tailscale\.exe.*up') 'build does NOT run tailscale up'
Assert ($first -match 'tailscale up' -or $first -match '& \$ts up') 'first boot runs tailscale up'
Assert ($first -match 'COMPUTERNAME') 'first boot uses the instance hostname'
Assert ($first -match 'TAILSCALE_OAUTH_CLIENT_SECRET|TAILSCALE_SETUP_AUTH_KEY') 'first boot uses the sealed Tailscale credential'
Assert ($first -match '1002') 'first boot retries via LocalScriptsPlugin exit code 1002'

Write-Host '--- 4. AES-sealed credentials, never plaintext ---'
Assert ($seal -match 'ConvertFrom-SecureString -Key') 'credentials sealed with a keyed ConvertFrom-SecureString'
Assert ($seal -match 'SHA256') 'sealing key derived from the S4 secret'
Assert ($seal -notmatch 'ConvertFrom-SecureString\s*\|') 'no unkeyed DPAPI ConvertFrom-SecureString'
Assert ($seal -match 'Export-Clixml') 'sealed store written with Export-Clixml'
Assert ($seal -match "TAILSCALE_OAUTH_CLIENT_SECRET") 'Tailscale OAuth secret included'
Assert ($seal -match 'S4_ACCESS_KEY' -and $seal -match 'S4_SECRET_KEY') 'S4 keys included'
Assert ($hcl -match 'elevated_user\s*=\s*"SYSTEM"') 'sealing provisioner runs as SYSTEM'
Assert ($first -match 'Import-Clixml') 'first boot reads the sealed store'
Assert ($first -match 'WINUUP_CREDENTIAL_KEY') 'first boot requires the key from userdata/metadata'
Assert ($first -match 'ConvertTo-SecureString -Key') 'first boot unseals with the same derived key'
Assert ($hcl -notmatch 'tskey-') 'no plaintext Tailscale auth key in the Packer template'
Assert ($workflow -match 'secrets\.TAILSCALE_OAUTH_CLIENT_SECRET') 'workflow sources Tailscale OAuth secret'
Assert ($workflow -match 'secrets\.WIN_ADMINISTRATOR_PASSWORD') 'workflow sources the admin password secret'

Write-Host '--- 4b. Packer can reach the guest (SSH in the ISO answer file) ---'
# WinRM advertised only Negotiate, which go-winrm (Basic-only) cannot use;
# patching the ISO with xorriso also broke oscdimg's hidden EFI boot catalog.
# RunSynchronousCommand works, but A:\ floppy paths do not resolve in
# specialize, so all SSH commands must be self-contained.
Assert ($workflow -match 'Verify ISO is Packer-ready') 'workflow fails fast on older ISOs without the SSH setup'
Assert ($workflow -match "7z e") 'workflow extracts autounattend.xml from the ISO to verify it'
Assert ($workflow -notmatch 'xorriso') 'workflow does not patch the ISO boot catalog'
$mkiso = Get-Content -LiteralPath (Join-Path $root 'mkiso.ps1') -Raw
Assert ($mkiso -match 'RunSynchronousCommand') 'mkiso.ps1 bakes OpenSSH specialize commands into the ISO'
Assert ($mkiso -match 'Add-WindowsCapability.*OpenSSH.Server') 'answer file installs OpenSSH Server'
Assert ($mkiso -match 'Start-Service -Name sshd') 'answer file starts sshd before Packer polls'
Assert ($mkiso -match 'localport=22') 'answer file opens the SSH firewall port'
Assert (-not $mkiso.Contains('A:')) 'no floppy drive references in the answer file'
Assert ($mkiso -notmatch 'ssh\.cmd') 'no floppy script dependencies in the answer file'
Assert ($hcl -notmatch 'floppy_files|cd_files') 'no removable-media answer-file games'
Assert ($hcl -notmatch 'winrm_|communicator\s*=\s*"winrm"') 'no WinRM communicator left'
# With no boot order OVMF can boot the tiny non-bootable answer-file CD, so
# Setup never starts and the serial log stays empty.
Assert ($hcl -match '-boot", "order=d') 'QEMU is forced to boot from the install ISO CD'
Assert ($hcl -match 'tpm-tis,tpmdev=tpm0') 'Win11 leg gets a TPM 2.0 device'
# The guest screenshot showed Setup stopping at "The PC must support Secure
# Boot" because the plain OVMF_CODE_4M.fd was used for Win11.
Assert ($workflow -match 'OVMF_CODE_4M\.secboot\.ms|OVMF_CODE_4M\.ms') 'workflow selects a Secure Boot OVMF variant for Windows 11'
Assert ($workflow -match 'steps\.ovmf\.outputs\.code') 'detected OVMF code is passed to Packer'
Assert ($hcl -match 'efi_firmware_code\s*=\s*var\.ovmf_code') 'HCL uses the selected OVMF code'
Assert ($workflow -match 'guest-\*\.png') 'guest console screenshots are captured on failure'
Assert ($hcl -notmatch '\.EFIFirmwareCode|\.VNCDisplay') 'no unsupported qemuargs template variables'


Write-Host '--- 5. Compressed raw uploaded as a private S4 object ---'
Assert ($workflow -match 'zstd|gzip') 'workflow compresses the raw image'
Assert ($workflow -match 'rclone copyto.*S4:\$S4_BUCKET/\$S4_KEY') 'workflow uploads the raw object with rclone'
Assert ($workflow -match 'Verified private object size') 'workflow verifies the uploaded object size'
Assert ($workflow -notmatch 'ci/publish-s4\.sh') 'raw image does not reuse the ISO-retention publisher'
Assert ($workflow -notmatch 'public-read|--acl|x-amz-acl') 'no public ACL set'

Write-Host ''
if ($failures.Count -gt 0) { throw "RESULT: FAIL - $($failures.Count) cloudbase-image check(s) failed." }
Write-Host 'RESULT: PASS - generalized image bakes only generalizable state.' -ForegroundColor Green
