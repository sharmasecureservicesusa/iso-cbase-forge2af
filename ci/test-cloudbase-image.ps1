#Requires -Version 5.1
<#
.SYNOPSIS
    Static guard for the Cloudbase-Init generalized-image pipeline.

.DESCRIPTION
    Verifies the division of labour that makes the image generalizable:
      * QEMU/KVM boots the final ISO on the larger runner; pywinrm provisions
        the guest (Packer's go-winrm cannot authenticate to Negotiate)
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
$provision = Get-Content -LiteralPath (Join-Path $root 'packer/provision.py') -Raw

Write-Host '--- 0. Provisioning scripts parse cleanly ---'
foreach ($scriptFile in (Get-ChildItem -LiteralPath (Join-Path $root 'packer/scripts') -Filter '*.ps1')) {
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseFile($scriptFile.FullName, [ref]$null, [ref]$errs) | Out-Null
    Assert ($errs.Count -eq 0) "$($scriptFile.Name) is valid PowerShell"
}

Write-Host '--- 1. QEMU/KVM + pywinrm provisioning on the right runner ---'
Assert ($workflow -match 'runs-on:\s*\$\{\{ inputs\.runner \}\}') 'workflow uses the selectable runner input'
Assert ($workflow -match 'ubu32C128M1200gb') '32-core/1200 GB runner is offered (default)'
Assert ($workflow -match 'ubuntu-24\.04-16core') '16-core/600 GB runner is offered as the cheaper option'
Assert ($workflow -match 'pywinrm') 'pywinrm is installed for Negotiate/NTLM WinRM'
Assert ($workflow -match 'python3 packer/provision\.py') 'workflow runs the provisioning driver'
Assert ($workflow -notmatch 'packer (init|validate|build)') 'no Packer communicator steps left'
Assert ($provision -match 'qemu-system-x86_64') 'driver boots the ISO under QEMU'
Assert ($provision -match 'accel=kvm') 'driver uses KVM acceleration'
Assert ($provision -match 'transport="ntlm"') 'driver uses the NTLM/Negotiate WinRM transport'
Assert ($provision -match 'qemu-img.*create.*raw') 'driver produces a raw disk image'
Assert ($provision -match 'install-cloudbase-init\.ps1') 'driver installs Cloudbase-Init'
Assert ($provision -match 'sysprep') 'driver generalizes the image with Sysprep'

Write-Host '--- 2. Cloudbase-Init is configured for first boot + sysprep ---'
Assert ($install -match 'localscripts.LocalScriptsPlugin') 'cloudbase-init.conf enables LocalScriptsPlugin'
Assert ($install -match 'nocloudservice.NoCloudConfigDriveService') 'cloudbase-init.conf uses NoCloud config drive'
Assert ($install -match 'cloudbase-init-unattend.conf') 'unattend config is written'
Assert ($install -match 'local_scripts_path=') 'local_scripts_path is set'
Assert ($sysprep -match '/generalize') 'sysprep generalizes the image'
Assert ($provision -match '01-winuuup-firstboot\.ps1') 'first-boot script is installed into LocalScripts'

Write-Host '--- 3. Baked vs deferred split ---'
# Baked (generalizable)
Assert ($bake -match 'Enable-PSRemoting') 'PSRemoting baked'
Assert ($bake -match 'New-NetFirewallRule') 'firewall rules baked'
Assert ($bake -match 'OpenSSH.Server') 'OpenSSH server baked'
Assert ($bake -match 'choco install') 'minimal toolchain baked'
Assert ($bake -match 'tailscale-setup-latest-amd64\.msi') 'Tailscale MSI baked'
# Bake must stay minimal; the bulk of installs belongs to firstboot.ps1.
Assert ($bake -notmatch 'sysinternals.*openssl.*jq') 'heavy choco toolchain is not baked'
Assert ($bake -notmatch 'scoop bucket add') 'scoop buckets are not baked'
# Deferred (instance-specific)
Assert ($first -match 'chocoTools') 'deferred Chocolatey tools installed at first boot'
Assert ($first -match 'scoopApps') 'deferred Scoop apps installed at first boot'
Assert ($first -match 'tools-installed\.txt') 'deferred install is idempotent across 1002 retries'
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
Assert ($provision -match 'seal-credentials\.ps1') 'driver runs the credential sealing script'
Assert ($first -match 'Import-Clixml') 'first boot reads the sealed store'
Assert ($first -match 'WINUUP_CREDENTIAL_KEY') 'first boot requires the key from userdata/metadata'
Assert ($first -match 'ConvertTo-SecureString -Key') 'first boot unseals with the same derived key'
Assert ($workflow -notmatch 'tskey-') 'no plaintext Tailscale auth key in the workflow'
Assert ($workflow -match 'secrets\.TAILSCALE_OAUTH_CLIENT_SECRET') 'workflow sources Tailscale OAuth secret'
Assert ($workflow -match 'secrets\.WIN_ADMINISTRATOR_PASSWORD') 'workflow sources the admin password secret'

Write-Host '--- 4b. pywinrm reaches the guest (WinRM in the ISO answer file) ---'
# Offline diagnostic (dislocker + Panther logs) showed specialize/oobeSystem
# exit 0x0, all LogonCommands registered, and AUTOBOOT_OK on COM1. The
# listener works; only Packer's Basic-only go-winrm client could not
# authenticate (401 - invalid content type), so pywinrm/NTLM is used.
Assert ($workflow -match 'Verify ISO is provision-ready') 'workflow fails fast on older ISOs without the WinRM setup'
Assert ($workflow -match "7z e") 'workflow extracts autounattend.xml from the ISO to verify it'
Assert ($workflow -notmatch 'xorriso') 'workflow does not patch the ISO boot catalog'
$mkiso = Get-Content -LiteralPath (Join-Path $root 'mkiso.ps1') -Raw
Assert ($mkiso -match 'FirstLogonCommands') 'mkiso.ps1 uses the proven FirstLogonCommands pass'
Assert ($mkiso -notmatch '<RunSynchronous>') 'no specialize RunSynchronous block (those commands never ran)'
Assert ($mkiso -match 'EncodedCommand') 'WinRM setup uses -EncodedCommand (no cmd quoting issues)'
Assert ($mkiso -match 'ToBase64String.*Unicode.GetBytes') 'setup is UTF-16LE encoded'
Assert ($mkiso -match 'Enable-PSRemoting') 'answer file enables PSRemoting'
Assert ($mkiso -match 'Basic=') 'answer file enables WinRM Basic auth'
Assert ($mkiso -match 'AllowUnencrypted') 'answer file allows unencrypted WinRM'
Assert ($mkiso -match 'localport=5985') 'answer file opens the WinRM firewall port'
Assert ($mkiso -match 'AUTOBOOT_OK') 'answer file keeps the COM1 desktop marker'
Assert ($provision -match 'bootindex=0' -and $provision -match 'bootindex=1') 'QEMU uses the proven disk-first/CD-second boot order'
Assert ($provision -match 'tpm-tis,tpmdev=tpm0') 'Win11 guest gets a TPM 2.0 device'
# The guest screenshot showed Setup stopping at "The PC must support Secure
# Boot" because the plain OVMF_CODE_4M.fd was used for Win11.
Assert ($workflow -match 'OVMF_CODE_4M\.secboot\.ms|OVMF_CODE_4M\.ms') 'workflow selects a Secure Boot OVMF variant for Windows 11'
Assert ($workflow -match 'OVMF_CODE: \$\{\{ steps\.ovmf\.outputs\.code \}\}') 'detected OVMF code is passed to the driver'
Assert ($workflow -match 'guest-\*\.png') 'guest console screenshots are captured on failure'


Write-Host '--- 5. Compressed raw uploaded as a private S4 object ---'
Assert ($workflow -match 'zstd|gzip') 'workflow compresses the raw image'
Assert ($workflow -match 'rclone copyto.*S4:\$S4_BUCKET/\$S4_KEY') 'workflow uploads the raw object with rclone'
Assert ($workflow -match 'Verified private object size') 'workflow verifies the uploaded object size'
Assert ($workflow -notmatch 'ci/publish-s4\.sh') 'raw image does not reuse the ISO-retention publisher'
Assert ($workflow -notmatch 'public-read|--acl|x-amz-acl') 'no public ACL set'

Write-Host ''
if ($failures.Count -gt 0) { throw "RESULT: FAIL - $($failures.Count) cloudbase-image check(s) failed." }
Write-Host 'RESULT: PASS - generalized image bakes only generalizable state.' -ForegroundColor Green
