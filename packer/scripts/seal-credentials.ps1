#Requires -Version 5.1
# Seals instance-independent secrets into the generalized image.
#
# DPAPI (local user/machine scope) is NOT safe across Sysprep: the generalize
# phase changes the machine identity, so a DPAPI blob created before Sysprep
# cannot be unsealed afterwards. Instead we encrypt the credential store with
# AES via ConvertFrom-SecureString -Key, where the 256-bit key is derived from
# the S4 secret key (itself not stored in the image). At first boot the deployed
# instance obtains the key from Cloudbase-Init userdata/metadata, unseals the
# store in memory, and never writes plaintext secrets to disk.
$ErrorActionPreference = 'Stop'

$dir = Join-Path $env:ProgramData 'winuup'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$store = Join-Path $dir 'credentials.xml'

if (-not $env:PKR_S4_SECRET_KEY) {
    throw 'PKR_S4_SECRET_KEY is required to derive the credential-store key'
}

# 32-byte AES key = SHA256 of the S4 secret key. The same secret is available
# to the deployed instance (org secret / metadata), so it can reproduce the key
# without baking it into the image.
$sha = [System.Security.Cryptography.SHA256]::Create()
$key = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($env:PKR_S4_SECRET_KEY))
$sha.Dispose()

$map = [ordered]@{
    TAILSCALE_OAUTH_CLIENT_ID     = $env:PKR_TAILSCALE_OAUTH_CLIENT_ID
    TAILSCALE_OAUTH_CLIENT_SECRET = $env:PKR_TAILSCALE_OAUTH_CLIENT_SECRET
    TAILSCALE_SETUP_AUTH_KEY      = $env:PKR_TAILSCALE_SETUP_AUTH_KEY
    S4_ACCESS_KEY                 = $env:PKR_S4_ACCESS_KEY
    S4_SECRET_KEY                 = $env:PKR_S4_SECRET_KEY
    S4_BUCKET                     = $env:PKR_S4_BUCKET
    S4_ENDPOINT                   = $env:PKR_S4_ENDPOINT
}

$sealed = [ordered]@{}
foreach ($k in $map.Keys) {
    $v = $map[$k]
    if ([string]::IsNullOrWhiteSpace($v)) {
        Write-Host "Skipping unset credential $k"
        $sealed[$k] = ''
        continue
    }
    $sec = ConvertTo-SecureString -String $v -AsPlainText -Force
    $sealed[$k] = ($sec | ConvertFrom-SecureString -Key $key)
    Remove-Variable sec, v -ErrorAction SilentlyContinue
}
$sealed | Export-Clixml -LiteralPath $store -Force
Remove-Variable key -ErrorAction SilentlyContinue

# Lock the store down: SYSTEM + Administrators only, no inheritance.
icacls.exe $dir /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' /grant '*S-1-5-32-544:(OI)(CI)F' | Out-Null
icacls.exe $store /inheritance:r /grant '*S-1-5-18:F' /grant '*S-1-5-32-544:F' | Out-Null

# rclone config for first-boot S4 access (no credentials inside).
$rcloneConf = Join-Path $dir 'rclone.conf'
@"
[S4]
type = s3
provider = Mega
region = us-east-1
force_path_style = true
no_check_bucket = true
"@ | Set-Content -LiteralPath $rcloneConf -Encoding ASCII

Write-Host "Sealed $($sealed.Count) credentials to $store (AES-256 key derived from S4 secret)."
