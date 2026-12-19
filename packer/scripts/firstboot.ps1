#Requires -Version 5.1
# Cloudbase-Init LocalScripts entry point, executed at first boot of a deployed
# clone (NOT during image build). Everything here is instance-specific: it reads
# the DPAPI-sealed credentials baked into the image and performs the actions
# that cannot be generalized (tailscale up with this host's identity, and any
# S4-driven deployment step).
#
# Exit codes are Cloudbase-Init's LocalScriptsPlugin protocol:
#   0    done, do not run again
#   1002 do not reboot, run again on next boot
#   1003 reboot and run again
$ErrorActionPreference = 'Stop'
$log = Join-Path $env:ProgramData 'winuup\firstboot.log'
New-Item -ItemType Directory -Force -Path (Split-Path $log) | Out-Null
function Log([string]$m) {
    $line = "$(Get-Date -Format o) $m"
    Add-Content -LiteralPath $log -Value $line
    Write-Host $line
}

try {
    Log 'First-boot customization starting.'

    $store = Join-Path $env:ProgramData 'winuup\credentials.xml'
    if (-not (Test-Path $store)) { throw "DPAPI credential store missing: $store" }

    # The store was sealed with DPAPI in the LocalSystem context during the
    # Packer build. Cloudbase-Init runs as LocalSystem, so ConvertTo-SecureString
    # can unseal it. Never write plaintext secrets to disk or to the log.
    $creds = Import-Clixml -LiteralPath $store

    # --- instance-specific tailscale up (from tailscale.ps1) -----------------
    $ts = "$env:ProgramFiles\Tailscale\tailscale.exe"
    if (-not (Test-Path $ts)) { throw 'Tailscale is not installed in the image' }

    # Tailscale OAuth client credentials ARE an auth key: `tailscale up`
    # accepts the client secret (tskey-client-...) directly and the API minting
    # of node keys happens inside the client. So there is no token exchange to
    # do here; just pick the strongest credential that was sealed at build time.
    $authKey = $null
    if ($creds.TAILSCALE_OAUTH_CLIENT_SECRET) {
        Log 'Using the sealed Tailscale OAuth client secret as the auth key.'
        $authKey = $creds.TAILSCALE_OAUTH_CLIENT_SECRET
    }
    if (-not $authKey -and $creds.TAILSCALE_SETUP_AUTH_KEY) {
        Log 'Using the sealed Tailscale setup auth key.'
        $authKey = $creds.TAILSCALE_SETUP_AUTH_KEY
    }
    if (-not $authKey) { throw 'No usable Tailscale credential in the DPAPI store' }

    Log "Bringing up Tailscale as $env:COMPUTERNAME"
    & $ts up --auth-key=$authKey --unattended --hostname=$env:COMPUTERNAME `
        --accept-routes --advertise-exit-node
    if ($LASTEXITCODE -ne 0) { throw "tailscale up exited $LASTEXITCODE" }

    # --- S4-backed deployment step (instance-specific) ----------------------
    # The baked image only carries the S4 keys; which object to pull and where
    # to put it depends on userdata/metadata, so do it here, not in the image.
    $userData = Join-Path $env:ProgramData 'winuup\userdata.json'
    if (Test-Path $userData) {
        $cfg = Get-Content -LiteralPath $userData -Raw | ConvertFrom-Json
        if ($cfg.s4_object) {
            Log "Fetching S4 object $($cfg.s4_object)"
            & rclone copyto "S4:$($creds.S4_BUCKET)/$($cfg.s4_object)" `
                (Join-Path $env:TEMP (Split-Path $cfg.s4_object -Leaf)) --config "$env:ProgramData\winuup\rclone.conf"
        }
    }

    Remove-Variable authKey -ErrorAction SilentlyContinue
    Log 'First-boot customization complete.'
    exit 0
}
catch {
    Log "ERROR: $($_.Exception.Message)"
    exit 1002   # retry on next boot rather than silently leaving a broken node
}
