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

    # The store is AES-encrypted with a key derived from the S4 secret, which
    # the deployed instance gets from userdata/metadata (or the org secret).
    # DPAPI cannot be used here because Sysprep invalidates pre-bake DPAPI
    # blobs. Never write plaintext secrets to disk or to the log.
    $keySource = $env:WINUUP_CREDENTIAL_KEY
    if (-not $keySource) { throw 'WINUUP_CREDENTIAL_KEY is not available; cannot unseal credentials' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $key = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($keySource))
    $sha.Dispose()

    $blob = Import-Clixml -LiteralPath $store
    $creds = [ordered]@{}
    foreach ($p in $blob.GetEnumerator()) {
        if ([string]::IsNullOrWhiteSpace([string]$p.Value)) { $creds[$p.Key] = ''; continue }
        $sec = $p.Value | ConvertTo-SecureString -Key $key
        $creds[$p.Key] = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
            [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        Remove-Variable sec -ErrorAction SilentlyContinue
    }
    Remove-Variable key, keySource -ErrorAction SilentlyContinue

    # --- instance-specific toolchain (deferred from servercoredeploy.ps1) ----
    # The image bakes only Chocolatey, the virtio/QEMU/rclone essentials and the
    # Tailscale MSI. Scoop and the rest of the toolchain are installed here on
    # the deployed node so the image build stays short and each clone gets fresh
    # packages.
    $marker = Join-Path $env:ProgramData 'winuup\tools-installed.txt'
    if (-not (Test-Path -LiteralPath $marker)) {
        $ProgressPreference = 'SilentlyContinue'
        Log 'Installing the deferred Chocolatey/Scoop toolchain.'

        $chocoTools = @(
            'sysinternals','openssl','vcredist140','jq','ripgrep','fzf','gh','oh-my-posh',
            'nodejs-lts','python313','golang','azure-cli','awscli','kubernetes-cli',
            'terraform --pre','wget','nuget.commandline','openssh --pre','msys2',
            'dotnet-sdk','procdump'
        )
        foreach ($tool in $chocoTools) {
            & cmd.exe /c "choco install $tool --confirm --no-progress --ignorechecksum --allowemptychecksumsecure" | Out-Null
            if ($LASTEXITCODE -ne 0) { Log "WARN: choco install $tool exited $LASTEXITCODE" }
        }

        # Install Scoop globally (get.scoop.sh can return transient 503s).
        $env:SCOOP = 'C:\ProgramData\scoop'
        $env:SCOOP_GLOBAL = 'C:\ProgramData\scoop\global'
        [Environment]::SetEnvironmentVariable('SCOOP', $env:SCOOP, 'Machine')
        [Environment]::SetEnvironmentVariable('SCOOP_GLOBAL', $env:SCOOP_GLOBAL, 'Machine')
        if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
            for ($attempt = 1; $attempt -le 5; $attempt++) {
                try {
                    Invoke-RestMethod -Uri https://get.scoop.sh -OutFile "$env:TEMP\install_scoop.ps1"
                    & "$env:TEMP\install_scoop.ps1" -RunAsAdmin
                    Remove-Item "$env:TEMP\install_scoop.ps1" -Force -ErrorAction SilentlyContinue
                    break
                } catch { Start-Sleep -Seconds 15 }
            }
            $env:Path += ";$env:SCOOP\shims"
        }
        if (Get-Command scoop -ErrorAction SilentlyContinue) {
            $scoopBuckets = @(
                'extras','nonportable','java','nerd-fonts','sysinternals'
            )
            # (idempotent; scoop tolerates existing buckets)
            foreach ($bucket in $scoopBuckets) {
                & scoop bucket add $bucket 2>&1 | Out-Null
            }
            $scoopApps = @(
                'caddy','chroot','chromedriver','acmesharp','actionlint','autossh','bicep',
                'cloudflared','helm','docker','docker-buildx','gnupg','ghz','buildkit','ffmpeg'
            )
            foreach ($app in $scoopApps) {
                & scoop install $app --global --no-cache 2>&1 | Out-Null
            }
        } else {
            Log 'WARN: Scoop unavailable; skipping Scoop apps'
        }
        Set-Content -LiteralPath $marker -Value (Get-Date -Format o)
        Log 'Deferred toolchain installed.'
    } else {
        Log 'Deferred toolchain already installed; skipping.'
    }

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
