#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Slipstream virtio-win drivers into a Windows install image (install.esd /
    install.wim and boot.wim) and build a bootable UEFI ISO (UEFI-only by
    default; add -Bios for BIOS dual-boot) with
    oscdimg from the Windows ADK.

.DESCRIPTION
    Intended as the second half of the UUP Dump workflow that starts with
    dluup.ps1. Expected input is a fully staged Windows Setup directory
    (everything the final ISO will contain, including bootloader files),
    produced by UUP Dump's converter scripts from the files dluup.ps1
    downloaded. An existing Windows ISO can also be passed and will be
    mounted and copied to a work directory first.

    Steps performed:

      1. Locate DISM (built in) and oscdimg (ADK Deployment Tools).
      2. Stage source media into a writable work directory.
      3. Resolve virtio-win drivers:
           - If a local path (ISO or directory) is given, use it directly.
           - Otherwise ('auto', the default), download the stable virtio-win
             ISO from fedorapeople.org and mount it.
      4. Build a per-OS driver staging folder containing only the virtio
         driver subfolders matching the target Windows build.
      5. Slipstream drivers into boot.wim (every index - at minimum WinPE
         setup needs viostor/vioscsi/NetKVM to see virtio disks and NICs
         during install).
      6. Slipstream drivers into install.esd / install.wim for the selected
         edition indexes. ESD images are converted to WIM first because
         mounting/modifying ESD is impractically slow; the resulting
         install.wim replaces install.esd in the staged tree.
      7. Call oscdimg to produce a UEFI bootable ISO (UEFI-only by default;
         -Bios adds a BIOS/legacy boot entry), optionally embedding an
         autounattend.xml answer file so the image installs hands-off.

.PARAMETER SourcePath
    Either a directory containing an extracted Windows Setup tree (with
    sources\install.esd or sources\install.wim and sources\boot.wim), or
    the path to an existing Windows ISO file.

.PARAMETER OutputIso
    Path to the ISO file to create. Optional when -ListEditions is used (in
    which case only the install image indexes are printed and the script exits).

.PARAMETER VirtioSource
    'auto' (default) downloads the stable virtio-win ISO from fedorapeople.org
    and mounts it; or a path to an existing virtio-win.iso; or a path to a
    directory containing the extracted virtio-win drivers (NetKVM\, viostor\, ...).

.PARAMETER VirtioUrl
    Override the URL used when -VirtioSource is 'auto'. Useful if the
    upstream mirror moves again.

.PARAMETER NoAdkInstall
    By default, if oscdimg.exe (part of the ADK Deployment Tools) is missing,
    the script downloads and silently installs the Windows ADK automatically.
    Pass -NoAdkInstall to disable that and instead fail with an error.

.PARAMETER ListEditions
    List the editions (image indexes) contained in the source install image
    using DISM /Get-ImageInfo and exit. No drivers are injected and no ISO is
    built. Useful for choosing -EditionIndex values.

.PARAMETER VirtioFlavor
    virtio-win subdirectory that matches the target OS version, e.g. '2k25',
    '2k22', 'w11'. Default 'auto' picks based on the Windows build number of
    the first install.wim/esd index, with a small fallback list.

.PARAMETER EditionIndex
    One or more image indexes (from DISM /Get-ImageInfo) to include in the
    final install.wim. Omit to include every index.

.PARAMETER InstallEdition
    Edition to install unattended, matched against the install image's Name
    (e.g. 'ServerStandard', 'ServerDatacenter', 'Enterprise'). Resolved to an
    image index at build time and written into autounattend.xml as
    /IMAGE/INDEX. Use this when the image contains more than one edition -
    index 1 is often a Core edition with no desktop.

.PARAMETER InstallIndex
    Explicit image index to install unattended. Overrides -InstallEdition and
    the default of index 1.

.PARAMETER AdkPath
    Override the ADK root. Defaults to the standard location under
    'C:\Program Files (x86)\Windows Kits\10'.

.PARAMETER OscdimgPath
    Explicit path to oscdimg.exe. When supplied it is used as-is and the ADK
    is never downloaded or installed. buildall.ps1 passes the copy that ships
    inside the UUP converter package (bin\oscdimg.exe), which removes the ADK
    requirement entirely.

.PARAMETER WorkDir
    Scratch directory. Defaults to a temp folder under $env:TEMP.

.PARAMETER KeepWork
    Do not delete the work directory after a successful run (useful for
    debugging).

.PARAMETER Label
    Volume label for the ISO. Defaults to 'WIN_SERVER_VIRTIO'. Max 32 chars.

.PARAMETER WimCompression
    DISM compression used when exporting install.esd -> install.wim. 'fast' is
    much quicker than 'max' at the cost of a larger image. Defaults to 'max'.

.PARAMETER SkipIntegrityCheck
    Omit DISM /CheckIntegrity during export for a faster build. Only skip when
    the source files are trusted.

.PARAMETER Bios
    By default a UEFI-only ISO is produced: it boots straight into Setup with no
    prompt (efisys_noprompt.bin when present, otherwise efisys.bin). Pass -Bios
    to also add a BIOS/legacy boot entry, producing a dual-boot ISO.

.PARAMETER Unattend
    Path to a custom autounattend.xml that is copied to the root of the staged
    ISO so Windows Setup applies it automatically. If omitted, a built-in answer
    file is generated: it accepts the EULA, wipes disk 0 with a UEFI GPT layout,
    installs the first edition of the resulting image, and runs OOBE hands-off.
    -AdminPassword is required for this built-in answer file; there is no
    hardcoded fallback password.

.PARAMETER AdminPassword
    SecureString password for the built-in autounattend.xml's local
    Administrator account, i.e. the account that auto-logs on to the desktop.
    Only used when -Unattend is not supplied.

.EXAMPLE
    .\mkiso.ps1 -SourcePath D:\ServerISO -OutputIso D:\WinServer-virtio.iso `
                -VirtioSource D:\virtio-win.iso

    Slipstream drivers from a pre-downloaded virtio-win ISO into the Windows
    Setup tree at D:\ServerISO and produce a bootable WinServer-virtio.iso.

.EXAMPLE
    .\mkiso.ps1 -SourcePath D:\ServerISO -OutputIso D:\out.iso `
                -EditionIndex 2

    Keep only edition index 2 (e.g. Datacenter Desktop Experience) and
    auto-fetch the stable virtio-win drivers.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$SourcePath,

    [string]$OutputIso,

    [string]$VirtioSource = 'auto',

    [string]$VirtioUrl,

    [string]$VirtioFlavor = 'auto',

    [int[]]$EditionIndex,

    [string]$InstallEdition,

    [int]$InstallIndex,

    # Setup product key baked into the built-in autounattend.xml. When omitted,
    # a Generic Volume License Key (KMS client setup key) matching the installed
    # image's edition is used automatically. Server 2025 and newer show an
    # interactive "choose a licensing method" screen during unattended installs
    # unless the answer file carries a product key, so this matters.
    [string]$ProductKey,

    [string]$AdkPath,

    [string]$OscdimgPath,

    [switch]$NoAdkInstall,

    [switch]$Bios,

    [string]$Unattend,

    [System.Security.SecureString]$AdminPassword,

    [switch]$ListEditions,

    [string]$WorkDir,

    [switch]$KeepWork,

    [ValidateLength(1, 32)]
    [string]$Label = 'WIN_SERVER_VIRTIO',

    [ValidateSet('fast', 'max', 'none')]
    [string]$WimCompression = 'max',

    [switch]$SkipIntegrityCheck
)

$ErrorActionPreference = 'Stop'

# OutputIso is required unless we are only listing editions.
if (-not $ListEditions -and -not $OutputIso) {
    throw "OutputIso is required unless -ListEditions is specified."
}

# TLS 1.2 for fedorapeople.org on PS 5.1.
try {
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
} catch { }

#------------------------------------------------------------------------------
# Tool discovery
#------------------------------------------------------------------------------
function Resolve-Tool {
    param([string]$Name, [string[]]$Candidates)

    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Path }
    foreach ($c in $Candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return $c }
    }
    # Return $null instead of throwing so callers can decide how to recover.
    return $null
}

# Download and silently install the Windows ADK Deployment Tools (which ship
# oscdimg.exe) when it is missing. Requires elevation (see #Requires above).
function Install-WindowsAdk {
    param([string]$InstallPath)

    $adkSetup = Join-Path $env:TEMP ('adksetup-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.exe')
    $adkUrl   = 'https://go.microsoft.com/fwlink/?linkid=2289980'

    Write-Host "Downloading Windows ADK installer ($adkUrl)..." -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $InstallPath)) {
        New-Item -ItemType Directory -Force -Path $InstallPath | Out-Null
    }
    Invoke-WebRequest -Uri $adkUrl -OutFile $adkSetup -UseBasicParsing

    Write-Host "Installing Windows ADK Deployment Tools (this can take several minutes)..." -ForegroundColor Cyan
    # Build one quoted command line: Start-Process -ArgumentList given an array
    # joins elements with bare spaces, which splits an install path containing
    # spaces and makes the installer fail immediately.
    $adkArgLine = @(
        '/quiet',
        '/norestart',
        '/installpath', ('"' + $InstallPath + '"'),
        '/features', 'OptionId.DeploymentTools'
    ) -join ' '
    $proc = Start-Process -FilePath $adkSetup `
        -ArgumentList $adkArgLine `
        -Wait -PassThru
    # 0 = success, 3010 = success but reboot requested.
    if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 3010) {
        throw "Windows ADK setup exited with code $($proc.ExitCode)."
    }
    Remove-Item -LiteralPath $adkSetup -Force -ErrorAction SilentlyContinue
}

$dism = Resolve-Tool -Name 'dism.exe' -Candidates @(
    (Join-Path $env:WINDIR 'System32\dism.exe')
)
if (-not $dism) {
    # DISM ships with Windows; missing it is effectively fatal.
    throw "Unable to locate dism.exe. Searched PATH and $env:WINDIR\System32\dism.exe."
}

$adkRoots = @()
if ($AdkPath) { $adkRoots += $AdkPath }
$adkRoots += @(
    "${env:ProgramFiles(x86)}\Windows Kits\10",
    "${env:ProgramFiles}\Windows Kits\10"
) | Where-Object { $_ }

$oscdimgCandidates = foreach ($r in $adkRoots) {
    Join-Path $r 'Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe'
    Join-Path $r 'Assessment and Deployment Kit\Deployment Tools\x86\Oscdimg\oscdimg.exe'
}

if ($OscdimgPath) {
    if (-not (Test-Path -LiteralPath $OscdimgPath)) {
        throw "-OscdimgPath '$OscdimgPath' does not exist."
    }
    $oscdimg = (Resolve-Path -LiteralPath $OscdimgPath).Path
    Write-Host "oscdimg supplied: $oscdimg"
}
else {
    $oscdimg = Resolve-Tool -Name 'oscdimg.exe' -Candidates $oscdimgCandidates
}

#------------------------------------------------------------------------------
# Optional: list the install image indexes (-ListEditions) and exit. This only
# needs DISM, so it runs before any ADK/oscdimg requirement.
#------------------------------------------------------------------------------
if ($ListEditions) {
    Write-Host "Locating install image in source for edition listing..." -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $SourcePath)) {
        throw "SourcePath '$SourcePath' does not exist."
    }
    $installForList = $null
    $isoToDismount  = $null
    $srcItem = Get-Item -LiteralPath $SourcePath
    if ($srcItem.PSIsContainer) {
        $sDir = Join-Path $srcItem.FullName 'sources'
        foreach ($c in (Join-Path $sDir 'install.wim'), (Join-Path $sDir 'install.esd')) {
            if (Test-Path -LiteralPath $c) { $installForList = $c; break }
        }
    }
    else {
        $img = Mount-DiskImage -ImagePath (Resolve-Path -LiteralPath $SourcePath) -PassThru
        $isoToDismount = (Resolve-Path -LiteralPath $SourcePath).Path
        $drive = ($img | Get-Volume).DriveLetter + ':\'
        $sDir  = Join-Path $drive 'sources'
        foreach ($c in (Join-Path $sDir 'install.wim'), (Join-Path $sDir 'install.esd')) {
            if (Test-Path -LiteralPath $c) { $installForList = $c; break }
        }
    }

    if (-not $installForList) {
        if ($isoToDismount) { Dismount-DiskImage -ImagePath $isoToDismount -ErrorAction SilentlyContinue | Out-Null }
        throw "No install.wim or install.esd found under the source 'sources' folder."
    }

    Write-Host ''
    Write-Host "Editions (image indexes) in: $installForList" -ForegroundColor Green
    & $dism /Get-ImageInfo "/ImageFile:$installForList" /English

    if ($isoToDismount) { Dismount-DiskImage -ImagePath $isoToDismount -ErrorAction SilentlyContinue | Out-Null }
    return
}

#------------------------------------------------------------------------------
# Auto-install ADK if oscdimg is missing (and the user did not opt out).
#------------------------------------------------------------------------------
if (-not $oscdimg) {
    if ($NoAdkInstall) {
        throw "oscdimg.exe not found and -NoAdkInstall was specified. Install the Windows ADK Deployment Tools manually or omit -NoAdkInstall."
    }
    Write-Warning "oscdimg.exe not found - downloading and installing the Windows ADK Deployment Tools (elevated)."
    $adkInstallPath = if ($AdkPath) { $AdkPath } else { "${env:ProgramFiles(x86)}\Windows Kits\10" }
    Install-WindowsAdk -InstallPath $adkInstallPath
    $oscdimg = Resolve-Tool -Name 'oscdimg.exe' -Candidates $oscdimgCandidates
    if (-not $oscdimg) {
        throw "oscdimg.exe still not found after installing the ADK. Resolve it manually with -AdkPath."
    }
}

Write-Host "dism    : $dism"
Write-Host "oscdimg : $oscdimg"
Write-Host ''

#------------------------------------------------------------------------------
# Work directory setup
#------------------------------------------------------------------------------
if (-not $WorkDir) {
    $WorkDir = Join-Path $env:TEMP ("mkiso-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
}
$stageDir   = Join-Path $WorkDir 'iso'
$mountDir   = Join-Path $WorkDir 'mount'
$driverDir  = Join-Path $WorkDir 'drivers'
$virtioMnt  = Join-Path $WorkDir 'virtio-mnt'

foreach ($d in $stageDir, $mountDir, $driverDir) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}
Write-Host "Work dir : $WorkDir"

$diskImagesToDismount = New-Object System.Collections.Generic.List[string]
$mountedForCleanup    = $null

# NOTE: do not name the second parameter '$Args' - that is a PowerShell
# automatic variable, and using it as a parameter name breaks binding (the
# tool is then invoked with no arguments at all).
function Invoke-Checked {
    param([string]$Exe, [string[]]$ArgumentList)
    Write-Host ("> {0} {1}" -f (Split-Path -Leaf $Exe), ($ArgumentList -join ' ')) -ForegroundColor DarkGray
    & $Exe @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw "$Exe failed with exit code $LASTEXITCODE"
    }
}

#------------------------------------------------------------------------------
# Step 1 - stage the source into a writable tree.
#------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $SourcePath)) {
    throw "SourcePath '$SourcePath' does not exist."
}

$sourceItem = Get-Item -LiteralPath $SourcePath
if ($sourceItem.PSIsContainer) {
    Write-Host "Staging directory contents from: $SourcePath" -ForegroundColor Cyan
    # robocopy returns 0-7 as success.
    & robocopy $SourcePath $stageDir /E /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE" }
}
else {
    Write-Host "Mounting source ISO: $SourcePath" -ForegroundColor Cyan
    $img = Mount-DiskImage -ImagePath (Resolve-Path -LiteralPath $SourcePath) -PassThru
    $diskImagesToDismount.Add((Resolve-Path -LiteralPath $SourcePath).Path)
    $drive = ($img | Get-Volume).DriveLetter + ':\'
    Write-Host "Mounted at $drive, copying to $stageDir..."
    & robocopy $drive $stageDir /E /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed with exit code $LASTEXITCODE" }
}

$sourcesDir = Join-Path $stageDir 'sources'
if (-not (Test-Path -LiteralPath $sourcesDir)) {
    throw "Staged tree is missing a 'sources' folder - not a valid Windows Setup layout."
}

$bootWim    = Join-Path $sourcesDir 'boot.wim'
$installEsd = Join-Path $sourcesDir 'install.esd'
$installWim = Join-Path $sourcesDir 'install.wim'

if (-not (Test-Path -LiteralPath $bootWim)) {
    throw "Missing $bootWim - boot.wim is required to inject WinPE drivers."
}
$installImage = $null
foreach ($candidate in $installWim, $installEsd) {
    if (Test-Path -LiteralPath $candidate) { $installImage = $candidate; break }
}
if (-not $installImage) {
    throw "No install.wim or install.esd found under $sourcesDir."
}
Write-Host "boot.wim      : $bootWim"
Write-Host "install image : $installImage"
Write-Host ''

#------------------------------------------------------------------------------
# Step 2 - resolve virtio-win driver source.
#------------------------------------------------------------------------------

# Sortable key for virtio-win archive directory names such as '0.1.302-1'.
function Get-VirtioVersionKey {
    param([string]$Version)
    ($Version -split '[.\-]' | ForEach-Object { '{0:D6}' -f [int]$_ }) -join '.'
}

$virtioRoot = $null
if ($VirtioSource -eq 'auto') {
    # 'auto' (the default) fetches a virtio-win ISO when no local driver source
    # was supplied ("if not available, download").
    #
    # The upstream group path is /groups/virt/ (not /groups/virtio-win/), and the
    # stable/latest aliases 301-redirect to a plain http:// URL. Some CI egress
    # proxies answer that http hop with a small block page, which is then written
    # to disk and only surfaces much later as "file or directory is corrupted".
    # So resolve the newest build from the HTTPS archive index and download the
    # versioned file directly, never following an http redirect. Every payload
    # is size-checked, and curl.exe is used as a fallback.
    $virtioIso      = Join-Path $WorkDir 'virtio-win.iso'
    $minVirtioBytes = 50MB
    $downloaded     = $false

    $base = 'https://fedorapeople.org/groups/virt/virtio-win/direct-downloads'
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($VirtioUrl) { $candidates.Add($VirtioUrl) }
    else {
        try {
            $indexHtml = (Invoke-WebRequest -Uri "$base/archive-virtio/" -UseBasicParsing `
                -Headers @{ 'User-Agent' = 'winuup' }).Content
            $versions = [regex]::Matches($indexHtml, 'virtio-win-(\d+\.\d+\.\d+-\d+)') |
                ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
            $best = $versions |
                Sort-Object -Property @{ Expression = { Get-VirtioVersionKey $_ } } |
                Select-Object -Last 1
            if ($best) {
                $stem = $best -replace '-\d+$', ''
                Write-Host "Newest virtio-win build: $best" -ForegroundColor Cyan
                foreach ($name in @("virtio-win-$stem.iso", 'virtio-win.iso', "virtio-win-$best.iso")) {
                    $candidates.Add("$base/archive-virtio/virtio-win-$best/$name")
                }
            }
        }
        catch {
            Write-Warning "Could not read the virtio-win archive index: $($_.Exception.Message)"
        }
        # Last resorts: the aliases (they work when http redirects are allowed).
        $candidates.Add("$base/stable-virtio/virtio-win.iso")
        $candidates.Add("$base/latest-virtio/virtio-win.iso")
    }

    $curlExe = (Get-Command 'curl.exe' -ErrorAction SilentlyContinue).Source
    foreach ($url in $candidates) {
        foreach ($method in @('iwr', 'curl')) {
            if ($method -eq 'curl' -and -not $curlExe) { continue }
            try {
                Write-Host "Downloading virtio-win from $url ($method) ..." -ForegroundColor Cyan
                if (Test-Path -LiteralPath $virtioIso) { Remove-Item -LiteralPath $virtioIso -Force }
                if ($method -eq 'iwr') {
                    Invoke-WebRequest -Uri $url -OutFile $virtioIso -UseBasicParsing -MaximumRedirection 10
                }
                else {
                    $curlArgs = @('-L', '--fail', '-sS', '-o', $virtioIso, $url)
                    & $curlExe @curlArgs
                    if ($LASTEXITCODE -ne 0) { throw "curl exited with $LASTEXITCODE" }
                }
                $len = (Get-Item -LiteralPath $virtioIso).Length
                if ($len -lt $minVirtioBytes) {
                    throw ("downloaded only {0:N1} KiB - that is an error page, not an ISO" -f ($len / 1KB))
                }
                Write-Host ("virtio-win ISO : {0:N1} MiB" -f ($len / 1MB)) -ForegroundColor Green
                $downloaded = $true
                break
            }
            catch {
                Write-Warning "  $method failed: $($_.Exception.Message)"
            }
        }
        if ($downloaded) { break }
    }

    if (-not $downloaded) {
        throw "Could not download virtio-win. Pass -VirtioSource <iso-or-dir> or -VirtioUrl <url>."
    }
    $VirtioSource = $virtioIso
}

if (-not (Test-Path -LiteralPath $VirtioSource)) {
    throw "VirtioSource '$VirtioSource' does not exist."
}

if ((Get-Item -LiteralPath $VirtioSource).PSIsContainer) {
    $virtioRoot = (Resolve-Path -LiteralPath $VirtioSource).Path
}
else {
    Write-Host "Mounting virtio-win ISO: $VirtioSource" -ForegroundColor Cyan
    $vimg = Mount-DiskImage -ImagePath (Resolve-Path -LiteralPath $VirtioSource) -PassThru
    $diskImagesToDismount.Add((Resolve-Path -LiteralPath $VirtioSource).Path)
    $vdrive = ($vimg | Get-Volume).DriveLetter + ':\'
    $virtioRoot = $vdrive
}
Write-Host "virtio root   : $virtioRoot"

# Discover the per-driver subdirectories available for amd64.
# virtio-win layout is: <DriverName>\<OSTag>\amd64\*.inf
$driverNames = @(Get-ChildItem -LiteralPath $virtioRoot -Directory -ErrorAction SilentlyContinue |
                 Where-Object { Test-Path (Join-Path $_.FullName '*\amd64') } |
                 Select-Object -ExpandProperty Name)
if (-not $driverNames) {
    throw "No <driver>\<os>\amd64 structure found under $virtioRoot - is this really virtio-win?"
}

#------------------------------------------------------------------------------
# Step 3 - decide virtio OS subdirectory.
#------------------------------------------------------------------------------
# Pull the build number from image index 1 so we can choose the right flavor.
$infoXml = & $dism /Get-ImageInfo "/ImageFile:$installImage" /Index:1 /English | Out-String
$build = $null
if ($infoXml -match 'Version\s*:\s*\d+\.\d+\.(\d+)') { $build = [int]$matches[1] }

function Get-DefaultVirtioFlavor([int]$build, [string[]]$available) {
    # Build→OSTag map (best-effort for Windows Server). Fall through if not
    # present in the virtio-win release.
    $preferred = switch ($true) {
        ($build -ge 26000) { @('2k25', 'w11', '2k22') ; break }
        ($build -ge 22000) { @('2k22', 'w11', '2k25') ; break }
        ($build -ge 20300) { @('2k22', 'w11')         ; break }
        ($build -ge 20000) { @('2k22', 'w10')         ; break }
        ($build -ge 17700) { @('2k19', 'w10')         ; break }
        ($build -ge 14300) { @('2k16', 'w10')         ; break }
        default            { @('w10')                 ; break }
    }
    foreach ($p in $preferred) { if ($available -contains $p) { return $p } }
    return $available | Select-Object -First 1
}

# Discover OS tags that actually exist in the mounted virtio source.
$osTags = @()
foreach ($dn in $driverNames) {
    foreach ($sub in Get-ChildItem -LiteralPath (Join-Path $virtioRoot $dn) -Directory -ErrorAction SilentlyContinue) {
        if (Test-Path (Join-Path $sub.FullName 'amd64')) { $osTags += $sub.Name }
    }
}
$osTags = $osTags | Sort-Object -Unique

if ($VirtioFlavor -eq 'auto') {
    if (-not $build) {
        throw "Could not determine Windows build from $installImage and -VirtioFlavor is 'auto'."
    }
    $VirtioFlavor = Get-DefaultVirtioFlavor -build $build -available $osTags
    Write-Host ("Detected Windows build {0}; using virtio flavor '{1}' (available: {2})" -f `
        $build, $VirtioFlavor, ($osTags -join ', ')) -ForegroundColor Green
}
elseif ($osTags -notcontains $VirtioFlavor) {
    throw "Requested VirtioFlavor '$VirtioFlavor' not in virtio-win source. Available: $($osTags -join ', ')"
}

# Step 4 - build a lean driver staging dir with only the chosen flavor's amd64 bits.
Write-Host ("Copying virtio drivers ({0}\amd64) into {1}" -f $VirtioFlavor, $driverDir) -ForegroundColor Cyan
$copiedAny = $false
foreach ($dn in $driverNames) {
    $src = Join-Path $virtioRoot "$dn\$VirtioFlavor\amd64"
    if (Test-Path -LiteralPath $src) {
        $dst = Join-Path $driverDir "$dn"
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        & robocopy $src $dst /E /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "robocopy failed copying virtio driver '$dn'." }
        $copiedAny = $true
    }
}
if (-not $copiedAny) {
    throw "No driver subfolders matched flavor '$VirtioFlavor' under $virtioRoot."
}
Write-Host ''

#------------------------------------------------------------------------------
# Step 5 - helpers to mount, inject, and commit a WIM image.
#------------------------------------------------------------------------------
function Add-DriversToImage {
    param(
        [string]$ImageFile,
        [int]   $Index,
        [string]$DriverPath,
        [string]$MountPoint
    )

    # Clean any stale mount at this path.
    & $dism /Unmount-Image "/MountDir:$MountPoint" /Discard 2>$null | Out-Null
    Remove-Item -LiteralPath $MountPoint -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $MountPoint | Out-Null

    Write-Host (" - Mounting [{0}] index {1} ..." -f (Split-Path -Leaf $ImageFile), $Index) -ForegroundColor Cyan
    $script:mountedForCleanup = $MountPoint
    try {
        Invoke-Checked $dism @(
            '/Mount-Image',
            "/ImageFile:$ImageFile",
            "/Index:$Index",
            "/MountDir:$MountPoint"
        )

        Invoke-Checked $dism @(
            "/Image:$MountPoint",
            '/Add-Driver',
            "/Driver:$DriverPath",
            '/Recurse',
            '/ForceUnsigned'
        )

        Write-Host " - Committing..." -ForegroundColor Cyan
        Invoke-Checked $dism @(
            '/Unmount-Image',
            "/MountDir:$MountPoint",
            '/Commit'
        )
        $script:mountedForCleanup = $null
    }
    catch {
        Write-Warning "Driver injection failed; discarding mount."
        & $dism '/Unmount-Image' "/MountDir:$MountPoint" '/Discard' 2>$null | Out-Null
        $script:mountedForCleanup = $null
        throw
    }
}

function Get-WimIndexes {
    param([string]$ImageFile)
    $out = & $dism /Get-ImageInfo "/ImageFile:$ImageFile" /English | Out-String
    [regex]::Matches($out, 'Index\s*:\s*(\d+)') |
        ForEach-Object { [int]$_.Groups[1].Value }
}

# Parse DISM /Get-ImageInfo into a table of index -> name/description so the
# unattended install can target a specific edition instead of blindly using
# index 1 (which is frequently a Core edition with no desktop).
function Get-ImageInfoTable {
    param([string]$ImageFile)

    $out = & $dism /Get-ImageInfo "/ImageFile:$ImageFile" /English | Out-String
    $rows = New-Object System.Collections.Generic.List[object]
    $cur  = $null

    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match '^\s*Index\s*:\s*(\d+)\s*$') {
            $cur = [PSCustomObject]@{
                Index       = [int]$matches[1]
                Name        = ''
                Description = ''
                DisplayName = ''
            }
            $rows.Add($cur)
        }
        elseif ($cur -and $line -match '^\s*Display Name\s*:\s*(.*?)\s*$') { $cur.DisplayName = $matches[1] }
        elseif ($cur -and $line -match '^\s*Description\s*:\s*(.*?)\s*$') { $cur.Description  = $matches[1] }
        elseif ($cur -and $line -match '^\s*Name\s*:\s*(.*?)\s*$')        { $cur.Name        = $matches[1] }
    }
    return $rows
}

function Format-ImageInfoTable {
    param([object[]]$Rows)
    Write-Host '  Index  Name' -ForegroundColor DarkGray
    foreach ($r in $Rows) {
        $label = if ($r.Name) { $r.Name } elseif ($r.DisplayName) { $r.DisplayName } else { $r.Description }
        Write-Host ("  {0,-6} {1}" -f $r.Index, $label) -ForegroundColor DarkGray
    }
}

# Does $Request equal the concatenation of a subsequence of $Tokens?
# This lets 'SERVERSTANDARD' (one token as typed) match an image named
# 'Windows Server 2028 Standard' (where SERVER and STANDARD are separate
# tokens, with a build number in between).
function Test-EditionSubsequence {
    param([string]$Request, [string[]]$Tokens)

    $reachable = New-Object 'System.Collections.Generic.HashSet[int]'
    [void]$reachable.Add(0)
    foreach ($t in $Tokens) {
        $tu = $t.ToUpperInvariant()
        if (-not $tu) { continue }
        foreach ($p in @($reachable)) {
            if (($p + $tu.Length) -le $Request.Length -and
                $Request.Substring($p, $tu.Length) -ceq $tu) {
                [void]$reachable.Add($p + $tu.Length)
            }
        }
    }
    return $reachable.Contains($Request.Length)
}

function Get-EditionTokens {
    param([string]$Text)
    @($Text -split '[^0-9A-Za-z]+' | Where-Object { $_ })
}

# Resolve a requested edition (e.g. 'ServerStandard', 'Enterprise') to an image
# index. Matching is order-aware and tolerant of the way UUP converter images
# name editions ('Windows Server 2028 Standard (Desktop Experience)'):
#
#  * A trailing 'CORE' in the request selects a Core image; without it the
#    Desktop Experience image is preferred, since that is what reaches a desktop.
#  * Whole-word token matching is tried first (older images such as
#    'ServerStandardCore'), then subsequence concatenation (newer images).
function Resolve-InstallIndex {
    param(
        [string]$ImageFile,
        [string]$Edition,
        [int[]]$AllowedIndexes
    )

    $rows = @(Get-ImageInfoTable -ImageFile $ImageFile)
    if (-not $rows) {
        throw "Could not read image info from $ImageFile."
    }

    Write-Host "Install image editions:" -ForegroundColor Cyan
    Format-ImageInfoTable -Rows $rows

    $candidates = @($rows)
    if ($AllowedIndexes) {
        $candidates = @($rows | Where-Object { $AllowedIndexes -contains $_.Index })
    }
    if (-not $candidates) {
        throw "No image indexes available to install from $ImageFile."
    }

    $wanted = ($Edition -replace '[^0-9A-Za-z]', '').ToUpperInvariant()
    if (-not $wanted) {
        throw "InstallEdition '$Edition' normalises to an empty string."
    }

    # A trailing CORE selects the Core image; otherwise Desktop Experience wins.
    $wantCore = $wanted.EndsWith('CORE')
    $request  = if ($wantCore) { $wanted.Substring(0, $wanted.Length - 4) } else { $wanted }
    if (-not $request) { $request = $wanted }

    $scored = foreach ($r in $candidates) {
        $text   = "$($r.Name) $($r.DisplayName) $($r.Description)"
        $squash = ($text -replace '[^0-9A-Za-z]', '').ToUpperInvariant()
        $tokens = Get-EditionTokens -Text $text
        $isCore = $text -match '(?i)core'
        $isDexp = $text -match '(?i)desktop experience'

        $isMatch =
            (Test-EditionSubsequence -Request $request -Tokens $tokens) -or
            ($request -and $squash.Contains($request))

        if ($isMatch) {
            [PSCustomObject]@{
                Row      = $r
                IsCore   = $isCore
                IsDexp   = $isDexp
                Squashed = $squash.Length
            }
        }
    }
    $scored = @($scored)

    if ($scored.Count -eq 0) {
        throw ("Edition '{0}' was not found in {1}. Pick an index from the table above with -InstallIndex." -f `
            $Edition, $ImageFile)
    }
    if ($scored.Count -eq 1) { return $scored[0].Row.Index }

    # Prefer the variant the caller implied (Core vs Desktop Experience).
    if ($wantCore) {
        $preferred = @($scored | Where-Object { $_.IsCore })
        if (-not $preferred) { $preferred = @($scored | Where-Object { -not $_.IsDexp }) }
    }
    else {
        $preferred = @($scored | Where-Object { $_.IsDexp })
        if (-not $preferred) { $preferred = @($scored | Where-Object { -not $_.IsCore }) }
    }
    if ($preferred.Count -eq 1) { return $preferred[0].Row.Index }

    # Then the closest name length (fewest extra words).
    if ($preferred.Count -gt 1) {
        $bestLen = ($preferred | Measure-Object -Property Squashed -Minimum).Minimum
        $closest = @($preferred | Where-Object { $_.Squashed -eq $bestLen })
        if ($closest.Count -eq 1) { return $closest[0].Row.Index }
        $preferred = $closest
    }

    throw ("Edition '{0}' matches more than one image index: {1}. Use -InstallIndex to pick one." -f `
        $Edition, (($preferred | ForEach-Object { $_.Row.Index }) -join ', '))
}

#------------------------------------------------------------------------------
# Setup product keys.
#------------------------------------------------------------------------------
# Server 2025 and newer (including Server 2028 Insider builds) show an
# interactive "choose a licensing method" screen when Setup runs without a
# product key, which stalls any unattended install. Supplying a key skips it.
# For volume-license images the Generic Volume License Keys ("KMS client setup
# keys", published by Microsoft at learn.microsoft.com) do exactly that: they
# pin the edition family (Standard / Datacenter / Azure Edition) and satisfy
# licensing. They do NOT activate Windows - activation still needs a KMS host,
# MAK or real key. Client images (Win10/11) don't have the licensing screen, but
# a matching key keeps Setup fully deterministic there too.
function Get-SetupKeyForImage {
    param([string]$ImageName)

    $u = if ($ImageName) { $ImageName.Trim().ToUpperInvariant() } else { '' }
    if (-not $u) { return $null }

    if ($u -match 'WINDOWS SERVER') {
        # Older servers keep their own version keys; Server 2025+ (including
        # 2028 / Insider builds) all use the Server 2025 set.
        $standard  = 'TVRH6-WHNXV-R9WG3-9XRFY-MY832'   # Server 2025 Standard
        $datacenter = 'D764K-2NDRG-47T6Q-P8T8W-YP6DF'   # Server 2025 Datacenter
        $azure     = 'XGN3F-F394H-FD2MY-PP6FD-8MCRC'   # Server 2025 DC Azure Edition
        if ($u -match '\b(2016|2019|2022)\b') {
            switch ($matches[1]) {
                '2016' { $standard = 'WC2BQ-8NRM3-FDDYY-2BFGV-KHKQY'; $datacenter = 'CB7KF-BWN84-R7R2Y-793K2-8XDDG' }
                '2019' { $standard = 'N69G4-B89J2-4G8F4-WWYCC-J464C'; $datacenter = 'WMDGN-G9PQG-XVVXX-R3X43-63DFG' }
                '2022' { $standard = 'VDYBN-27WPP-V4HQT-9VMD4-VMK7H'; $datacenter = 'WX4NM-KYWYW-QJJR4-XV3QB-6VM33'; $azure = 'NTBV8-9K7Q8-V27C6-M2BTV-KHMXV' }
            }
        }
        # Order matters: 'Datacenter Azure Edition' also contains 'Datacenter'.
        if ($u -match 'AZURE')     { return $azure }
        if ($u -match 'DATACENTER') { return $datacenter }
        if ($u -match 'STANDARD')   { return $standard }
        return $null
    }

    # Client editions (Win10/11). More specific names first.
    if ($u -match 'PRO EDUCATION')        { return '6TP4R-GNPTD-KYYHQ-7B7DP-J447Y' }
    if ($u -match 'PRO FOR WORKSTATIONS') { return 'NRG8B-VKK3Q-CXVCJ-9G2XF-6Q84J' }
    if ($u -match '\bPRO N\b')            { return 'MH37W-N47XK-V7XM9-C7227-GCQG9' }
    if ($u -match 'EDUCATION N')           { return '2WH4N-8QGBV-H22JP-CT43Q-MDWWJ' }
    if ($u -match 'ENTERPRISE N')         { return 'DPH2V-TTNVB-4X9Q3-TJR4H-KHJW4' }
    if ($u -match 'EDUCATION')            { return 'NW6C2-QMPVW-D7KKK-3GKT6-VCFB2' }
    if ($u -match 'ENTERPRISE')           { return 'NPPR9-FWDCX-D2C8J-H872K-2YT43' }
    if ($u -match '\bPRO\b')              { return 'W269N-WFGWX-YVC9B-4J6C9-T83GX' }
    return $null
}

# Build a minimal, hands-off answer file (autounattend.xml). It targets the first
# index of the resulting install image, lays down a UEFI/GPT disk layout, accepts
# the EULA, and skips OOBE prompts. $AdminPassword must be plaintext here.
# $ProductKey (optional) is written to UserData/ProductKey so Server 2025+
# unattended installs skip the interactive licensing-method screen.
function New-AutounattendXml {
    param(
        [int]   $ImageIndex,
        [string]$AdminPassword,
        [string]$ProductKey = ''
    )
    # The password is plaintext in the answer file, so it must be XML-escaped:
    # a real password containing & < > " or ' would otherwise corrupt the
    # document and break AdministratorPassword / AutoLogon for every edition.
    $adminPasswordXml = [System.Security.SecurityElement]::Escape($AdminPassword)
    $productKeyXml = if ($ProductKey) {
        @"
          <ProductKey>
            <Key>$ProductKey</Key>
            <WillShowUI>OnError</WillShowUI>
          </ProductKey>
"@
    }
    else {
        @"
          <ProductKey>
            <WillShowUI>OnError</WillShowUI>
          </ProductKey>
"@
    }
    @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <SetupUILanguage>
        <UILanguage>en-US</UILanguage>
      </SetupUILanguage>
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <AcceptEula>true</AcceptEula>
      <UserData>
        <AcceptEula>true</AcceptEula>
$productKeyXml
      </UserData>
      <DiskConfiguration>
        <Disk wcm:action="add">
          <CreatePartitions>
            <CreatePartition wcm:action="add">
              <Order>1</Order>
              <Type>EFI</Type>
              <Size>100</Size>
            </CreatePartition>
            <CreatePartition wcm:action="add">
              <Order>2</Order>
              <Type>MSR</Type>
              <Size>16</Size>
            </CreatePartition>
            <CreatePartition wcm:action="add">
              <Order>3</Order>
              <Type>Primary</Type>
              <Extend>true</Extend>
            </CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Order>1</Order>
              <PartitionID>1</PartitionID>
              <Label>System</Label>
              <Format>FAT32</Format>
            </ModifyPartition>
            <ModifyPartition wcm:action="add">
              <Order>2</Order>
              <PartitionID>2</PartitionID>
            </ModifyPartition>
            <ModifyPartition wcm:action="add">
              <Order>3</Order>
              <PartitionID>3</PartitionID>
              <Label>Windows</Label>
              <Format>NTFS</Format>
            </ModifyPartition>
          </ModifyPartitions>
          <DiskID>0</DiskID>
          <WillWipeDisk>true</WillWipeDisk>
        </Disk>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/INDEX</Key>
              <Value>$ImageIndex</Value>
            </MetaData>
          </InstallFrom>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>3</PartitionID>
          </InstallTo>
        </OSImage>
      </ImageInstall>
    </component>
  </settings>
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <TimeZone>UTC</TimeZone>
    </component>
    <!-- WinRM for HashiCorp Packer's communicator. The specialize pass runs as
         SYSTEM during Setup, so the listener exists before Packer polls; the
         FirstLogonCommands below would be too late. Simple cmd.exe paths with
         no nested quoting, since Setup parses these from the answer file. -->
    <component name="Microsoft-Windows-Deployment" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>powershell -NoProfile -Command Enable-PSRemoting -Force -SkipNetworkProfileCheck</Path>
          <Description>Enable WinRM for Packer (1)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>2</Order>
          <Path>cmd /c winrm quickconfig -q</Path>
          <Description>Enable WinRM for Packer (2)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>3</Order>
          <Path>cmd /c winrm set winrm/config/service/auth @{Basic="true"}</Path>
          <Description>Enable WinRM Basic auth for Packer (3)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>4</Order>
          <Path>cmd /c winrm set winrm/config/service @{AllowUnencrypted="true"}</Path>
          <Description>Allow unencrypted WinRM for Packer (4)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>5</Order>
          <Path>cmd /c netsh advfirewall firewall add rule name=WinRM5985 dir=in action=allow protocol=TCP localport=5985</Path>
          <Description>Open WinRM port for Packer (5)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>6</Order>
          <Path>cmd /c sc config WinRM start= auto</Path>
          <Description>Make WinRM start automatically (6)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
        <RunSynchronousCommand wcm:action="add">
          <Order>7</Order>
          <Path>cmd /c reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System /v LocalAccountTokenFilterPolicy /t REG_DWORD /d 1 /f</Path>
          <Description>Allow remote auth with a local Administrator account (7)</Description>
          <WillReboot>Never</WillReboot>
        </RunSynchronousCommand>
      </RunSynchronous>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <UserAccounts>
        <AdministratorPassword>
          <Value>$adminPasswordXml</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
      <TimeZone>UTC</TimeZone>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>1</ProtectYourPC>
        <SkipMachineOOBE>true</SkipMachineOOBE>
        <SkipUserOOBE>true</SkipUserOOBE>
      </OOBE>
      <AutoLogon>
        <Enabled>true</Enabled>
        <LogonCount>1</LogonCount>
        <Username>Administrator</Username>
        <Password>
          <Value>$adminPasswordXml</Value>
          <PlainText>true</PlainText>
        </Password>
      </AutoLogon>
      <!-- Deterministic "reached the desktop" signal for ci/boot-to-desktop.sh:
           the first logon writes a token to COM1, which the test harness wires
           to a host file. Harmless on machines without a COM1 (the failure is
           swallowed and OOBE continues). -->
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Description>Signal the autoboot test over COM1</Description>
          <CommandLine>cmd /c "echo AUTOBOOT_OK&gt;COM1 2&gt;nul"</CommandLine>
          <RequiresUserInput>false</RequiresUserInput>
        </SynchronousCommand>
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
"@
}

#------------------------------------------------------------------------------
# Step 6 - slipstream into boot.wim (every index).
#------------------------------------------------------------------------------
# boot.wim typically has: 1 = Windows PE, 2 = Windows Setup.
# Setup (index 2) is the one users actually land in; PE is a fallback. Inject
# into both so virtio disks/NICs are usable regardless of which path loads.
Write-Host "=== Slipstreaming boot.wim ===" -ForegroundColor Yellow
attrib -r $bootWim 2>$null | Out-Null
foreach ($idx in (Get-WimIndexes -ImageFile $bootWim)) {
    Add-DriversToImage -ImageFile $bootWim -Index $idx -DriverPath $driverDir -MountPoint $mountDir
}

#------------------------------------------------------------------------------
# Step 7 - slipstream into install.esd / install.wim.
# ESD is converted to WIM first (modifying ESD is slow and brittle). The
# resulting install.wim replaces install.esd in the staged tree; Windows
# Setup accepts either.
#------------------------------------------------------------------------------
Write-Host ""
Write-Host "=== Slipstreaming install image ===" -ForegroundColor Yellow

$isEsd = ($installImage -like '*.esd')
$targetWim = Join-Path $sourcesDir 'install.wim'
$compressArg = "/Compress:$WimCompression"

if ($isEsd) {
    $allIdx = Get-WimIndexes -ImageFile $installImage
    $indexes = if ($EditionIndex) { $EditionIndex } else { $allIdx }
    foreach ($i in $indexes) {
        if ($allIdx -notcontains $i) {
            throw "Edition index $i not present in $installImage (available: $($allIdx -join ', '))."
        }
    }

    # Build a fresh install.wim containing only the chosen indexes.
    if (Test-Path -LiteralPath $targetWim) { Remove-Item -LiteralPath $targetWim -Force }
    foreach ($i in $indexes) {
        Write-Host (" - Exporting ESD index {0} -> install.wim" -f $i) -ForegroundColor Cyan
        $exportArgs = @(
            '/Export-Image',
            "/SourceImageFile:$installImage",
            "/SourceIndex:$i",
            "/DestinationImageFile:$targetWim",
            $compressArg
        )
        if (-not $SkipIntegrityCheck) { $exportArgs += '/CheckIntegrity' }
        Invoke-Checked $dism $exportArgs
    }
    Remove-Item -LiteralPath $installImage -Force
    $installImage = $targetWim
}
elseif ($EditionIndex) {
    # install.wim already: rebuild to keep only requested indexes.
    $allIdx = Get-WimIndexes -ImageFile $installImage
    foreach ($i in $EditionIndex) {
        if ($allIdx -notcontains $i) {
            throw "Edition index $i not present in $installImage (available: $($allIdx -join ', '))."
        }
    }
    $tmpWim = Join-Path $sourcesDir 'install.filtered.wim'
    if (Test-Path -LiteralPath $tmpWim) { Remove-Item -LiteralPath $tmpWim -Force }
    foreach ($i in $EditionIndex) {
        $exportArgs = @(
            '/Export-Image',
            "/SourceImageFile:$installImage",
            "/SourceIndex:$i",
            "/DestinationImageFile:$tmpWim",
            $compressArg
        )
        if (-not $SkipIntegrityCheck) { $exportArgs += '/CheckIntegrity' }
        Invoke-Checked $dism $exportArgs
    }
    Remove-Item -LiteralPath $installImage -Force
    Move-Item -LiteralPath $tmpWim -Destination $installImage -Force
}

attrib -r $installImage 2>$null | Out-Null
foreach ($idx in (Get-WimIndexes -ImageFile $installImage)) {
    Add-DriversToImage -ImageFile $installImage -Index $idx -DriverPath $driverDir -MountPoint $mountDir
}

#------------------------------------------------------------------------------
# Step 7.5 - prepare autounattend.xml (hands-off install).
#------------------------------------------------------------------------------
$autoUnattendPath = Join-Path $stageDir 'autounattend.xml'
if ($Unattend) {
    if (-not (Test-Path -LiteralPath $Unattend)) {
        throw "Unattend file not found: $Unattend"
    }
    Write-Host "Copying custom autounattend.xml: $Unattend" -ForegroundColor Cyan
    Copy-Item -LiteralPath $Unattend -Destination $autoUnattendPath -Force
}
else {
    # Work out which image index the unattended install should target.
    #
    # After any filtering/export the desired edition is not necessarily index
    # 1: the UUP converter emits a multi-edition install.wim whose first
    # index is often a *Core* edition (no desktop). Resolve the index by
    # edition name when the caller asked for one, otherwise fall back to 1.
    $unattendIndex = 1
    if ($InstallIndex) {
        $unattendIndex = $InstallIndex
        Write-Host "Using -InstallIndex $unattendIndex for the unattended install." -ForegroundColor Cyan
    }
    elseif ($InstallEdition) {
        $unattendIndex = Resolve-InstallIndex -ImageFile $installImage -Edition $InstallEdition
        Write-Host ("Resolved edition '{0}' to image index {1}." -f $InstallEdition, $unattendIndex) -ForegroundColor Green
    }
    else {
        # No explicit choice: surface the edition table so the operator can
        # see what index 1 actually is (a Core edition would fail a
        # boot-to-desktop test).
        Write-Host 'No -InstallEdition/-InstallIndex given; defaulting to image index 1.' -ForegroundColor Yellow
        $rows = @(Get-ImageInfoTable -ImageFile $installImage)
        Format-ImageInfoTable -Rows $rows
    }

    # No hardcoded fallback: the desktop logon password must come from an
    # explicit source (the WIN_ADMINISTRATOR_PASSWORD secret in CI).
    if (-not $AdminPassword) {
        throw 'No -AdminPassword supplied. Provide the Administrator password used for desktop auto-logon (the WIN_ADMINISTRATOR_PASSWORD secret in CI); there is no default password.'
    }
    $plainPw = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto(
        [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($AdminPassword))
    if (-not $plainPw) {
        throw 'The supplied -AdminPassword is empty. Provide a non-empty Administrator password (the WIN_ADMINISTRATOR_PASSWORD secret in CI).'
    }

    # Resolve the setup product key. An explicit -ProductKey wins; otherwise a
    # Generic Volume License Key matching the image's edition is used. Server
    # 2025+ shows an interactive licensing-method screen without a key, which
    # would stall any unattended install.
    $setupKey = $ProductKey
    if (-not $setupKey) {
        $nameRows = @(Get-ImageInfoTable -ImageFile $installImage)
        $nameRow = @($nameRows | Where-Object { $_.Index -eq $unattendIndex }) | Select-Object -First 1
        $imgName = if ($nameRow) {
            if ($nameRow.Name) { $nameRow.Name }
            elseif ($nameRow.DisplayName) { $nameRow.DisplayName }
            else { $nameRow.Description }
        } else { '' }
        $setupKey = Get-SetupKeyForImage -ImageName $imgName
        if ($setupKey) {
            Write-Host ("Setup product key: GVLK for '{0}' ({1}-...)" -f $imgName, $setupKey.Substring(0, 5)) -ForegroundColor Cyan
        }
        else {
            Write-Host ("No GVLK known for image '{0}'; generating autounattend.xml without a product key." -f $imgName) -ForegroundColor Yellow
            Write-Warning "Server 2025+ images need a product key in the answer file or unattended Setup stops at the licensing screen."
        }
    }
    else {
        Write-Host 'Using the -ProductKey supplied on the command line.' -ForegroundColor Cyan
    }

    Write-Host "Generating autounattend.xml (installs image index $unattendIndex, UEFI GPT)..." -ForegroundColor Cyan
    $auXml = New-AutounattendXml -ImageIndex $unattendIndex -AdminPassword $plainPw -ProductKey $setupKey
    Set-Content -LiteralPath $autoUnattendPath -Value $auXml -Encoding UTF8
}

#------------------------------------------------------------------------------
# Step 8 - build the bootable ISO with oscdimg.
#------------------------------------------------------------------------------
Write-Host ""
Write-Host "=== Building ISO with oscdimg ===" -ForegroundColor Yellow

$etfs        = Join-Path $stageDir 'boot\etfsboot.com'
$efisys      = Join-Path $stageDir 'efi\microsoft\boot\efisys.bin'
$efiNoPrompt = Join-Path $stageDir 'efi\microsoft\boot\efisys_noprompt.bin'

$bootData = $null
if ($Bios) {
    # Dual-boot: BIOS (etfsboot.com) + UEFI (efisys.bin).
    if (-not (Test-Path -LiteralPath $etfs))  { throw "BIOS requested but boot\etfsboot.com missing in staged tree." }
    if (-not (Test-Path -LiteralPath $efisys)) { throw "BIOS requested but efi\microsoft\boot\efisys.bin missing in staged tree." }
    $bootData = "2#p0,e,b$etfs#pEF,e,b$efisys"
}
else {
    # UEFI-only, no boot prompt (auto-boot straight into Setup).
    $uefiBin = if (Test-Path -LiteralPath $efiNoPrompt) { $efiNoPrompt } else { $efisys }
    if (-not (Test-Path -LiteralPath $uefiBin)) {
        throw "UEFI boot file (efi\microsoft\boot\efisys_noprompt.bin or efisys.bin) not found in staged tree."
    }
    $bootData = "1#pEF,e,b$uefiBin"
}

# Ensure the output directory exists. Split-Path on the literal path is enough:
# resolving a path that does not exist yet yields $null, and piping that into
# Split-Path fails with "cannot bind argument to parameter 'Path'".
$outParent = Split-Path -Parent $OutputIso
if ($outParent -and -not (Test-Path -LiteralPath $outParent)) {
    New-Item -ItemType Directory -Force -Path $outParent | Out-Null
}

Invoke-Checked $oscdimg @(
    '-m',               # ignore max image size
    '-o',               # optimize storage by encoding duplicate files once
    '-u2',              # UDF 2.x file system
    '-udfver102',
    "-l$Label",
    "-bootdata:$bootData",
    $stageDir,
    $OutputIso
)

Write-Host ''
Write-Host "ISO created: $OutputIso" -ForegroundColor Green
Write-Host ("Size        : {0:N2} GiB" -f ((Get-Item -LiteralPath $OutputIso).Length / 1GB))

#------------------------------------------------------------------------------
# Cleanup
#------------------------------------------------------------------------------
foreach ($p in $diskImagesToDismount) {
    try { Dismount-DiskImage -ImagePath $p -ErrorAction SilentlyContinue | Out-Null } catch { }
}

if (-not $KeepWork) {
    Write-Host "Cleaning work dir: $WorkDir" -ForegroundColor DarkGray
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
else {
    Write-Host "Work dir preserved at: $WorkDir" -ForegroundColor DarkGray
}
