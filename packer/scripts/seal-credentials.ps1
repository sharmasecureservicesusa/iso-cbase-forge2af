#Requires -Version 5.1
# Seals instance-independent secrets into the image using DPAPI, so they are
# never stored as plaintext. Runs in the Packer guest (elevated, LocalSystem-
# equivalent context) BEFORE Sysprep.
#
# Only identifies/keys that are the same for every clone are sealed. Anything
# derived from the deployed instance (hostname, node key, userdata) belongs in
# firstboot.ps1.
$ErrorActionPreference = 'Stop'

$dir = Join-Path $env:ProgramData 'winuup'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$store = Join-Path $dir 'credentials.xml'

# Workflow injects these as environment variables from GitHub org secrets,
# forwarded into the guest by Packer provisioner `env_vars`.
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
    # ConvertFrom-SecureString with no -Key uses DPAPI, bound to the local
    # machine/user context. LocalScripts runs as LocalSystem at first boot, so
    # the sealed blob must be created in that same context; if this ever fails
    # to unseal, firstboot.ps1 exits 1002 and retries on next boot.
    $sec = ConvertTo-SecureString -String $v -AsPlainText -Force
    $sealed[$k] = ($sec | ConvertFrom-SecureString)
    Remove-Variable sec, v -ErrorAction SilentlyContinue
}
$sealed | Export-Clixml -LiteralPath $store -Force

# Lock the store down: SYSTEM + Administrators only, no inheritance.
icacls.exe $dir /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' /grant '*S-1-5-32-544:(OI)(CI)F' | Out-Null
icacls.exe $store /inheritance:r /grant '*S-1-5-18:F' /grant '*S-1-5-32-544:F' | Out-Null

# rclone config for first-boot S4 access (no credentials inside; they are read
# from the DPAPI store at runtime and passed via environment).
$rcloneConf = Join-Path $dir 'rclone.conf'
@"
[S4]
type = s3
provider = Mega
region = us-east-1
force_path_style = true
no_check_bucket = true
"@ | Set-Content -LiteralPath $rcloneConf -Encoding ASCII

Write-Host "Sealed $($sealed.Count) credentials to $store (DPAPI)."
