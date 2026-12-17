#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    End-to-end builder: download UUP files, convert them to an installable
    Windows image with the UUP Dump converter, then slipstream virtio-win
    drivers and produce a bootable ISO.

.DESCRIPTION
    Orchestrates the two helper scripts in this folder plus the UUP Dump
    converter:

      1. dluup.ps1  -> downloads every UUP file for the selected Windows
                       build (parallel, via Start-ThreadJob) into
                       -UupDir, along with uupset.json.
      2. <UUP Dump converter> -> turns the UUP files into an installable
                       image (an .iso or a staged 'sources' tree). The
                       default converter is the native Windows package
                       (convert-UUP.cmd + wimlib-imagex) from uupdump.net.
      3. mkiso.ps1  -> reads that image, injects virtio-win drivers into
                       boot.wim and install.wim/esd, and rebuilds a bootable
                       ISO at -OutputIso.

    Only the UUP Dump converter is an external prerequisite. Point -ConverterDir
    at an extracted package, or supply -ConverterUrl to fetch a .zip/.7z.

.PARAMETER OutputIso
    Final ISO to produce (after virtio slipstreaming). Required.

.PARAMETER UupDir
    Folder holding the dluup.ps1 output (UUP files + uupset.json). If omitted or
    missing, dluup.ps1 is run to create it.

.PARAMETER ConverterDir
    Path to an extracted UUP Dump converter package containing convert-UUP.cmd
    (the native Windows converter) and its bin/ folder. Either this or
    -ConverterUrl is required unless the upstream default is acceptable.

.PARAMETER ConverterUrl
    URL of a converter archive (.7z or .zip). When omitted, the default native
    Windows package (uup-converter-wimlib-v130.7z) is downloaded from the
    uupdump.net misc repository. .7z files require 7-Zip or the upstream 7zr.exe.

.PARAMETER ConverterScript
    Converter entry-point script inside -ConverterDir. Defaults to 'auto', which
    prefers convert-UUP.cmd, then falls back to uup_download_windows.cmd or
    convert.sh. Set an explicit name to pin one.

.PARAMETER ConverterBash
    Path to a bash interpreter (bash.exe) used only when the resolved converter
    is convert.sh. Auto-detects WSL (C:\Windows\System32\bash.exe) or a bash.exe
    on PATH (Git for Windows).

.PARAMETER ConverterUupMode
    How the downloaded UUP files are exposed to convert-UUP.cmd:
      copy  (default) - mirror the UUP dir into <ConverterDir>\UUPs. Safest for
                        re-runs, but duplicates ~17 GiB of data.
      move            - move the UUP dir into <ConverterDir>\UUPs. Fastest and
                        saves disk, but the original -UupDir is consumed.
      direct          - pass the -UupDir path directly. Fast and preserves the
                        original dir, but the converter moves files around inside
                        it (dluup.ps1 has been updated to resume from Original\).

.PARAMETER ConverterAutoStart
    Value written to ConvertConfig.ini AutoStart. 1 = AIO install.wim (default),
    2 = AIO install.esd, 3 = single install.wim, 4 = single install.esd. The
    mkiso.ps1 step expects an install.wim, so 1 or 3 are recommended.

.PARAMETER ConverterBuildIso
    By default the converter is told NOT to create an ISO (SkipISO=1) because
    mkiso.ps1 rebuilds the media with virtio drivers and autounattend.xml. Pass
    this switch to let the converter burn its own ISO as well.

.PARAMETER Arch
    Passed to dluup.ps1. Architecture: amd64 (default), arm64, x86, all.

.PARAMETER OS
    Target Windows family: 'windows-server' or 'windows-11'. Defaults to 'auto',
    which resolves to 'windows-11' if -Search contains 'Windows 11', otherwise
    'windows-server'. Maps to settings folder 'w11' for Windows 11 and 'ws22' for
    Windows Server.

.PARAMETER ConfigDir
    Path to a directory containing ConvertConfig.ini and CustomAppsList.txt.
    When omitted, defaults to the 'w11' or 'ws22' folder inside the script
    directory matching -OS.

.PARAMETER Search
    Passed to dluup.ps1. Defaults to 'Windows Server'.

.PARAMETER Language
    Passed to dluup.ps1. Defaults to 'en-us' (UUP-only sets must be en-us to
    match this workflow).

.PARAMETER Edition
    Passed to dluup.ps1. Specific edition(s) to download.

.PARAMETER IncludeCumulativeUpdates
    Passed to dluup.ps1. Include update-package builds (Cumulative/OOBE/Preview
    updates), which are excluded by default because they are not installable.

.PARAMETER BuildId
    Passed to dluup.ps1. Explicit UUP Dump build UUID.

.PARAMETER ThrottleLimit
    Passed to dluup.ps1. Concurrent downloads.

.PARAMETER MaxRetries
    Passed to dluup.ps1. Per-file retry attempts.

.PARAMETER ApiBase
    Passed to dluup.ps1. UUP Dump API base.

.PARAMETER SkipHashCheck
    Passed to dluup.ps1. Skip SHA-1 verification.

.PARAMETER DryRun
    Passed to dluup.ps1; also stops the pipeline after the download step.

.PARAMETER VirtioSource
    Passed to mkiso.ps1. 'auto' (default) downloads virtio-win.

.PARAMETER VirtioUrl
    Passed to mkiso.ps1. Override the virtio-win ISO URL used by 'auto'.

.PARAMETER VirtioFlavor
    Passed to mkiso.ps1. virtio-win OS subfolder; 'auto' detects from build.

.PARAMETER EditionIndex
    Passed to mkiso.ps1. Install image indexes to keep.

.PARAMETER InstallEdition
    Passed to mkiso.ps1. Edition to install unattended, matched by name
    (e.g. 'ServerStandard'). Resolved to an image index at build time.

.PARAMETER InstallIndex
    Passed to mkiso.ps1. Explicit image index to install unattended.

.PARAMETER ProductKey
    Passed to mkiso.ps1. Setup product key for the built-in autounattend.xml.
    When omitted, a Generic Volume License Key matching the installed edition is
    used automatically (Server 2025+ needs a key to install unattended).

.PARAMETER AdkPath
    Passed to mkiso.ps1. ADK root override.

.PARAMETER OscdimgPath
    Passed to mkiso.ps1. Explicit oscdimg.exe to use. When omitted, the copy
    bundled with the UUP converter package is used if present, so the ADK is
    not required.

.PARAMETER NoAdkInstall
    Passed to mkiso.ps1. Disable automatic ADK install.

.PARAMETER Label
    Passed to mkiso.ps1. ISO volume label.

.PARAMETER WimCompression
    Passed to mkiso.ps1. DISM compression for install.esd -> install.wim
    export ('fast' is much faster than 'max'; larger image). Defaults to 'max'.

.PARAMETER SkipIntegrityCheck
    Passed to mkiso.ps1. Skip DISM /CheckIntegrity during export for speed.

.PARAMETER WorkDir
    Scratch directory for all stages. Defaults to a temp folder.

.PARAMETER KeepWork
    Keep the work directory after a successful run.

.EXAMPLE
    .\buildall.ps1 -OutputIso D:\WinServer-virtio.iso

    Downloads the newest Windows Server amd64/en-us UUP set (all editions),
    converts it with the upstream native UUP Dump converter, slipstreams virtio,
    and writes the final ISO.

.EXAMPLE
    .\buildall.ps1 -OutputIso D:\out.iso -ConverterDir C:\uup-conv `
        -Edition SERVERDATACENTER -DryRun

    Dry run: only describes/resolves the UUP download and stops. No conversion
    or ISO is produced.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$OutputIso,

    [string]$UupDir,

    [string]$ConverterDir,
    [string]$ConverterUrl,
    [string]$ConverterScript = 'auto',
    [string]$ConverterBash,

    [ValidateSet('copy', 'move', 'direct')]
    [string]$ConverterUupMode = 'copy',

    [ValidateRange(1, 4)]
    [int]$ConverterAutoStart = 1,

    [switch]$ConverterBuildIso,

    [ValidateSet('amd64', 'arm64', 'x86', 'all')]
    [string]$Arch = 'amd64',
    [ValidateSet('windows-server', 'windows-11', 'auto')]
    [string]$OS = 'auto',
    [string]$ConfigDir,
    [string]$Search = 'Windows Server',
    [ValidatePattern('^(all|[a-z]{2,3}-[A-Za-z0-9]{2,4})$')]
    [string]$Language = 'en-us',
    [string[]]$Edition,
    [switch]$IncludeCumulativeUpdates,
    [string]$BuildId,
    [ValidateRange(1, 64)]
    [int]$ThrottleLimit = 8,
    [ValidateRange(1, 20)]
    [int]$MaxRetries = 5,
    [string]$ApiBase = 'https://api.uupdump.net',
    [switch]$SkipHashCheck,
    [switch]$DryRun,

    [string]$VirtioSource = 'auto',
    [string]$VirtioUrl,
    [string]$VirtioFlavor = 'auto',
    [int[]]$EditionIndex,
    [string]$InstallEdition,
    [int]$InstallIndex,
    [string]$ProductKey,
    [string]$AdkPath,
    [string]$OscdimgPath,
    [switch]$NoAdkInstall,
    [ValidateLength(1, 32)]
    [string]$Label = 'WIN_SERVER_VIRTIO',

    [ValidateSet('fast', 'max', 'none')]
    [string]$WimCompression = 'max',

    [switch]$SkipIntegrityCheck,

    [switch]$Bios,
    [string]$Unattend,
    [System.Security.SecureString]$AdminPassword,

    [string]$WorkDir,
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'

try {
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
} catch { }

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition

$resolvedOS = $OS
if (-not $resolvedOS -or $resolvedOS -eq 'auto') {
    if ($Search -match '(?i)Windows\s*11') {
        $resolvedOS = 'windows-11'
    }
    else {
        $resolvedOS = 'windows-server'
    }
}

if (-not $ConfigDir) {
    $targetFolder = if ($resolvedOS -eq 'windows-11') { 'w11' } else { 'ws22' }
    $candidateDir = Join-Path $scriptDir $targetFolder
    if (Test-Path -LiteralPath $candidateDir) {
        $ConfigDir = $candidateDir
    }
}

Write-Host "Target OS   : $resolvedOS" -ForegroundColor Cyan
if ($ConfigDir) {
    Write-Host "Settings dir: $ConfigDir" -ForegroundColor Cyan
}

if (-not $WorkDir) {
    $WorkDir = Join-Path $env:TEMP ('buildall-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
}
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
Write-Host "Work dir: $WorkDir"

# An empty file used as stdin for converter processes. Start-Process rejects
# the 'NUL' device name in PowerShell 7 (it resolves it as a relative path),
# and an empty file gives any read an immediate EOF instead of a blocking
# interactive prompt.
$emptyStdin = Join-Path $WorkDir 'empty-stdin.txt'
Set-Content -LiteralPath $emptyStdin -Value '' -NoNewline

# Convert a Windows path to the form a bash interpreter expects: /mnt/<drive>/...
# for WSL, or /<drive>/... for Git for Windows (MSYS) bash.
function ConvertTo-BashPath {
    param([string]$WindowsPath, [switch]$Wsl)
    $resolved = (Resolve-Path -LiteralPath $WindowsPath).Path
    $drive    = $resolved.Substring(0, 1).ToLower()
    $rest     = $resolved.Substring(3) -replace '\\', '/'
    if ($Wsl) { return "/mnt/$drive$rest" } else { return "/$drive$rest" }
}

# Join arguments into a single command line for Start-Process. -ArgumentList
# given an array joins elements with bare spaces and does not quote them, so a
# path containing a space would silently split into two arguments.
function Format-ArgLine {
    param([string[]]$Arguments)
    ($Arguments | Where-Object { $null -ne $_ } | ForEach-Object {
        if ($_ -match '\s') { '"' + $_ + '"' } else { $_ }
    }) -join ' '
}

#-------------------------------------------------------------------------------
# Converter helpers (shared by Step 2 and Step 3).
#-------------------------------------------------------------------------------
function Resolve-7zExe {
    param([string]$DownloadDir)

    $candidates = @(
        (Join-Path ${env:ProgramFiles} '7-Zip\7z.exe')
        (Join-Path ${env:ProgramW6432} '7-Zip\7z.exe')
        (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }

    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Path }

    $zr = Join-Path $DownloadDir '7zr.exe'
    Write-Host '7-Zip not found locally; downloading 7zr.exe from uupdump.net misc repo...' -ForegroundColor Cyan
    Invoke-WebRequest -Uri 'https://git.uupdump.net/uup-dump/misc/raw/branch/master/7zr.exe' -OutFile $zr -UseBasicParsing
    return $zr
}

function Set-ConvertConfigValue {
    param([string]$Path, [string]$Key, [string]$Value)

    $lines = if (Test-Path -LiteralPath $Path) { @(Get-Content -LiteralPath $Path) } else { @() }
    $hasSection = [bool]($lines | Where-Object { $_ -match '^\[convert-UUP\]' })
    $updated    = $false

    $newLines = foreach ($l in $lines) {
        if ($l -match "^$([regex]::Escape($Key))\s*=") {
            $updated = $true
            "$Key=$Value"
        }
        else { $l }
    }
    if (-not $updated) {
        if (-not $hasSection) { $newLines += '[convert-UUP]' }
        $newLines += "$Key=$Value"
    }

    Set-Content -LiteralPath $Path -Value $newLines -Encoding ASCII
}

function Find-ConverterEntry {
    param([string]$Root, [string]$Explicit)

    if ($Explicit -and ($Explicit -ne 'auto')) {
        $p = Join-Path $Root $Explicit
        if (Test-Path -LiteralPath $p) { return $p }
        throw "Converter script not found: $p. Verify -ConverterDir and -ConverterScript."
    }

    $candidates = @('convert-UUP.cmd', 'uup_download_windows.cmd', 'convert.sh')
    foreach ($c in $candidates) {
        $found = Get-ChildItem -LiteralPath $Root -Recurse -Filter $c -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    throw "Could not locate a converter entry point under $Root. Expected one of: $($candidates -join ', ')."
}

function Get-ConverterOutput {
    param(
        [string]$Root,
        [switch]$BuildIso
    )

    # With SkipISO=1 the converter renames ISOFOLDER to a DVDISO-named directory.
    # Look for any non-tool directory that contains a Windows Setup sources tree.
    $skipNames = @('bin', 'Drivers', 'UUPs', 'temp', 'CanonicalUUP', 'Original', 'Metadata')
    $staged = Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -notin $skipNames -and
            ((Test-Path (Join-Path $_.FullName 'sources\install.wim')) -or
             (Test-Path (Join-Path $_.FullName 'sources\install.esd')))
        } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1

    if ($staged) {
        Write-Host "Found staged sources tree: $($staged.FullName)"
        return $staged.FullName
    }

    $iso = Get-ChildItem -LiteralPath $Root -Filter *.iso -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($iso) {
        Write-Host "Found converter ISO: $($iso.FullName)"
        return $iso.FullName
    }

    throw "Converter produced no staged sources tree or .iso under $Root."
}

#-------------------------------------------------------------------------------
# Step 1 - obtain the UUP file set via dluup.ps1.
#-------------------------------------------------------------------------------
if (-not $UupDir) { $UupDir = Join-Path $WorkDir 'uup-files' }

$dluupArgs = @{
    OutputPath     = $UupDir
    Arch           = $Arch
    Search         = $Search
    Language       = $Language
    ApiBase        = $ApiBase
    ThrottleLimit  = $ThrottleLimit
    MaxRetries     = $MaxRetries
}
if ($BuildId)                   { $dluupArgs['BuildId']                = $BuildId }
if ($Edition)                   { $dluupArgs['Edition']                = $Edition -join ',' }
if ($IncludeCumulativeUpdates)  { $dluupArgs['IncludeCumulativeUpdates'] = $true }
if ($SkipHashCheck)             { $dluupArgs['SkipHashCheck']          = $true }
if ($DryRun)                    { $dluupArgs['DryRun']                 = $true }

Write-Host ''
Write-Host '=== Step 1: downloading UUP files (dluup.ps1) ===' -ForegroundColor Yellow
& (Join-Path $scriptDir 'dluup.ps1') @dluupArgs

if ($DryRun) {
    Write-Host ''
    Write-Host '-- Dry run complete: UUP file set described above was not converted. --' -ForegroundColor Yellow
    return
}

#-------------------------------------------------------------------------------
# Step 2 - resolve/obtain the UUP Dump converter.
#-------------------------------------------------------------------------------
$nativeDefaultUrl = 'https://git.uupdump.net/uup-dump/misc/raw/branch/master/uup-converter-wimlib-v130.7z'

if (-not $ConverterDir) {
    if (-not $ConverterUrl) {
        $ConverterUrl = $nativeDefaultUrl
        Write-Host "No -ConverterDir/-ConverterUrl given; downloading native UUP converter from $ConverterUrl" -ForegroundColor Cyan
    }

    $ext = [System.IO.Path]::GetExtension($ConverterUrl)
    if (-not $ext) { $ext = '.7z' }
    $convArchive = Join-Path $WorkDir ("uup-converter{0}" -f $ext)

    Write-Host "Downloading converter package from $ConverterUrl ..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $ConverterUrl -OutFile $convArchive -UseBasicParsing

    $ConverterDir = Join-Path $WorkDir 'uup-converter'
    New-Item -ItemType Directory -Force -Path $ConverterDir | Out-Null

    if ($convArchive -like '*.zip') {
        Expand-Archive -LiteralPath $convArchive -DestinationPath $ConverterDir -Force
    }
    else {
        $sevenZ = Resolve-7zExe -DownloadDir $WorkDir
        # Pass the arguments as an explicit array. Inline comma lists after a
        # variable command (& $exe 'a', 'b') can be collapsed by PowerShell's
        # native argument binder into a single literal token ('a',) that the
        # tool rejects as an unsupported command.
        $sevenZArgs = @('x', $convArchive, "-o$ConverterDir", '-y')
        & $sevenZ @sevenZArgs | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Extractor exited with code $LASTEXITCODE while unpacking $convArchive" }
    }
    Remove-Item -LiteralPath $convArchive -Force

    # Gitea/GitHub archive downloads unpack into a single named subfolder; step in.
    $topItems = @(Get-ChildItem -LiteralPath $ConverterDir)
    if (($topItems.Count -eq 1) -and $topItems[0].PSIsContainer) {
        $ConverterDir = $topItems[0].FullName
    }
}

$convScript = Find-ConverterEntry -Root $ConverterDir -Explicit $ConverterScript
$convDir    = Split-Path -Parent $convScript
Write-Host "Converter entry: $convScript"
Write-Host "Converter dir  : $convDir"

# The wimlib converter package ships its own oscdimg.exe (in bin\). Reusing it
# means mkiso.ps1 does not need the Windows ADK at all - which matters on CI
# runners where the ADK is absent and its installer is unreliable.
$converterOscdimg = $null
foreach ($root in @($convDir, $ConverterDir) | Select-Object -Unique) {
    $hit = Get-ChildItem -LiteralPath $root -Recurse -Filter 'oscdimg.exe' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($hit) { $converterOscdimg = $hit.FullName; break }
}
if ($converterOscdimg) {
    Write-Host "oscdimg        : $converterOscdimg (from converter package)" -ForegroundColor Cyan
}
else {
    Write-Host 'oscdimg        : not bundled with the converter; mkiso.ps1 will look for the ADK.' -ForegroundColor Yellow
}

#-------------------------------------------------------------------------------
# Step 3 - run the UUP Dump converter.
#-------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Step 3: running UUP Dump converter ===' -ForegroundColor Yellow

if ($ConfigDir -and (Test-Path -LiteralPath $ConfigDir)) {
    $srcCustomApps = Join-Path $ConfigDir 'CustomAppsList.txt'
    if (Test-Path -LiteralPath $srcCustomApps) {
        Write-Host "Applying CustomAppsList.txt from $ConfigDir" -ForegroundColor Cyan
        Copy-Item -LiteralPath $srcCustomApps -Destination (Join-Path $convDir 'CustomAppsList.txt') -Force
    }

    $srcConvertConfig = Join-Path $ConfigDir 'ConvertConfig.ini'
    if (Test-Path -LiteralPath $srcConvertConfig) {
        Write-Host "Applying ConvertConfig.ini from $ConfigDir" -ForegroundColor Cyan
        Copy-Item -LiteralPath $srcConvertConfig -Destination (Join-Path $convDir 'ConvertConfig.ini') -Force
    }
}

$uupStage = $UupDir

if ($convScript -match 'convert\.sh$') {
    # Multiplatform bash converter. Requires a bash interpreter on Windows.
    $bashExe = $null
    if ($ConverterBash) {
        $bashExe = $ConverterBash
    }
    else {
        $b = Get-Command 'bash.exe' -ErrorAction SilentlyContinue
        if ($b) { $bashExe = $b.Path }
        elseif (Test-Path -LiteralPath "$env:WINDIR\System32\bash.exe") { $bashExe = "$env:WINDIR\System32\bash.exe" }
    }
    if (-not $bashExe) {
        throw "convert.sh requires a bash interpreter (WSL or Git for Windows). Install one or pass -ConverterBash <path to bash.exe>."
    }
    $isWsl  = $bashExe -match 'System32\\bash\.exe'
    $shArg  = ConvertTo-BashPath $convScript -Wsl:$isWsl
    $uupArg = ConvertTo-BashPath $uupStage   -Wsl:$isWsl
    $bashArgLine = Format-ArgLine @($shArg, 'wim', $uupArg)
    $convProc = Start-Process -FilePath $bashExe `
        -ArgumentList $bashArgLine `
        -WorkingDirectory $convDir -Wait -PassThru -NoNewWindow
}
elseif ($convScript -match 'convert-UUP\.cmd$') {
    # Native Windows converter (modern upstream package).
    switch ($ConverterUupMode) {
        'copy' {
            $uupStage = Join-Path $convDir 'UUPs'
            Write-Host '=== Step 3a: copying UUP files into converter UUPs folder ===' -ForegroundColor Yellow
            Write-Host "From: $UupDir"
            Write-Host "To  : $uupStage"
            if (Test-Path -LiteralPath $uupStage) { Remove-Item -LiteralPath $uupStage -Recurse -Force }
            New-Item -ItemType Directory -Force -Path $uupStage | Out-Null
            # /R:/W: bound the retries: robocopy defaults to /R:1000000 /W:30,
            # which on a full disk retries forever with all output suppressed.
            & robocopy $UupDir $uupStage /E /NFL /NDL /NJH /NJS /NP /MT:8 /R:2 /W:5 | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy of UUP files failed (exit $LASTEXITCODE)." }
        }
        'move' {
            $uupStage = Join-Path $convDir 'UUPs'
            Write-Host '=== Step 3a: moving UUP files into converter UUPs folder ===' -ForegroundColor Yellow
            Write-Host "From: $UupDir"
            Write-Host "To  : $uupStage"
            if (Test-Path -LiteralPath $uupStage) { Remove-Item -LiteralPath $uupStage -Recurse -Force }
            New-Item -ItemType Directory -Force -Path $uupStage | Out-Null
            & robocopy $UupDir $uupStage /E /MOVE /NFL /NDL /NJH /NJS /NP /MT:8 /R:2 /W:5 | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy move of UUP files failed (exit $LASTEXITCODE)." }
        }
        default {
            Write-Host '=== Step 3a: using UUP files in place (direct mode) ===' -ForegroundColor Yellow
            Write-Host "Path: $uupStage"
        }
    }

    # Configure the converter for non-interactive operation.
    # AutoExit=1 is required: otherwise convert-UUP.cmd prompts
    # "Press 0 or q to exit" at the end and hangs the pipeline.
    $convIni = Join-Path $convDir 'ConvertConfig.ini'
    if ($PSBoundParameters.ContainsKey('ConverterAutoStart')) {
        Set-ConvertConfigValue -Path $convIni -Key 'AutoStart' -Value $ConverterAutoStart
    }
    Set-ConvertConfigValue -Path $convIni -Key 'AutoExit'  -Value '1'
    if ($PSBoundParameters.ContainsKey('ConverterBuildIso')) {
        $skipIsoValue = if ($ConverterBuildIso) { '0' } else { '1' }
        Set-ConvertConfigValue -Path $convIni -Key 'SkipISO'   -Value $skipIsoValue
    }
    if (Test-Path -LiteralPath (Join-Path $convDir 'CustomAppsList.txt')) {
        Set-ConvertConfigValue -Path $convIni -Key 'CustomList' -Value '1'
    }

    Write-Host '=== Step 3b: running convert-UUP.cmd ===' -ForegroundColor Yellow
    # Reference the script by leaf name (WorkingDirectory is its folder) so the
    # command token needs no quoting; cmd.exe mangles /c when the first token
    # is quoted and further arguments follow.
    $convArgs = @('/c', (Split-Path -Leaf $convScript))
    if ($uupStage -ne $convDir) { $convArgs += $uupStage }
    $convArgLine = Format-ArgLine $convArgs

    $convProc = Start-Process -FilePath 'cmd.exe' `
        -ArgumentList $convArgLine `
        -WorkingDirectory $convDir `
        -RedirectStandardInput $emptyStdin `
        -NoNewWindow -Wait -PassThru
}
else {
    # Legacy uup_download_windows.cmd path (rarely seen upstream now).
    Write-Host '=== Step 3a: merging UUP files into converter dir ===' -ForegroundColor Yellow
    Write-Host "From: $UupDir"
    Write-Host "To  : $convDir"
    & robocopy $UupDir $convDir /E /NFL /NDL /NJH /NJS /NP /MT:8 /R:2 /W:5 | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy of UUP files failed (exit $LASTEXITCODE)." }

    $convArgLine = Format-ArgLine @('/c', (Split-Path -Leaf $convScript))
    $convProc = Start-Process -FilePath 'cmd.exe' `
        -ArgumentList $convArgLine `
        -WorkingDirectory $convDir `
        -RedirectStandardInput $emptyStdin `
        -NoNewWindow -Wait -PassThru
}

if ($convProc.ExitCode -ne 0) {
    throw "UUP Dump converter exited with code $($convProc.ExitCode)."
}

#-------------------------------------------------------------------------------
# Step 4 - locate the converter output.
#-------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Step 4: locating converter output ===' -ForegroundColor Yellow
$convSource = Get-ConverterOutput -Root $convDir -BuildIso:$ConverterBuildIso
Write-Host "Converter output: $convSource"

#-------------------------------------------------------------------------------
# Step 5 - slipstream virtio and build the final ISO via mkiso.ps1.
#-------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Step 5: slipstreaming virtio and building ISO (mkiso.ps1) ===' -ForegroundColor Yellow
$mkArgs = @{
    SourcePath    = $convSource
    OutputIso     = $OutputIso
    VirtioSource  = $VirtioSource
    VirtioFlavor  = $VirtioFlavor
    Label         = $Label
    WorkDir       = $WorkDir
}
if ($VirtioUrl)          { $mkArgs['VirtioUrl']         = $VirtioUrl }
if ($EditionIndex)       { $mkArgs['EditionIndex']       = $EditionIndex }
if ($InstallEdition)     { $mkArgs['InstallEdition']     = $InstallEdition }
if ($InstallIndex)       { $mkArgs['InstallIndex']       = $InstallIndex }
if ($ProductKey)         { $mkArgs['ProductKey']         = $ProductKey }
if ($AdkPath)            { $mkArgs['AdkPath']            = $AdkPath }
$effectiveOscdimg = if ($OscdimgPath) { $OscdimgPath } else { $converterOscdimg }
if ($effectiveOscdimg)   { $mkArgs['OscdimgPath']        = $effectiveOscdimg }
if ($NoAdkInstall)       { $mkArgs['NoAdkInstall']       = $true }
if ($Bios)               { $mkArgs['Bios']               = $true }
if ($Unattend)           { $mkArgs['Unattend']           = $Unattend }
if ($AdminPassword)      { $mkArgs['AdminPassword']      = $AdminPassword }
if ($KeepWork)           { $mkArgs['KeepWork']           = $true }
if ($WimCompression)     { $mkArgs['WimCompression']     = $WimCompression }
if ($SkipIntegrityCheck) { $mkArgs['SkipIntegrityCheck'] = $true }

& (Join-Path $scriptDir 'mkiso.ps1') @mkArgs

Write-Host ''
Write-Host "DONE. Final ISO: $OutputIso" -ForegroundColor Green
