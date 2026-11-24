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
                       Server build (parallel, via Start-ThreadJob) into
                       -UupDir, along with uupset.json.
      2. <UUP Dump converter> -> turns the UUP files into an installable
                       image (an .iso or a staged 'sources' tree). This is the
                       "Windows download script" package you get from
                       uupdump.net for the SAME build/language/edition you
                       requested in dluup. The downloaded UUP files are merged
                       into the converter directory so it skips re-downloading.
      3. mkiso.ps1  -> reads that image, injects virtio-win drivers into
                       boot.wim and install.wim/esd, and rebuilds a bootable
                       ISO at -OutputIso.

    Only the UUP Dump converter is an external prerequisite. Point -ConverterDir
    at an extracted package, or supply -ConverterUrl to fetch a .zip.

.PARAMETER OutputIso
    Final ISO to produce (after virtio slipstreaming). Required.

.PARAMETER UupDir
    Folder holding the dluup.ps1 output (UUP files + uupset.json). If omitted or
    missing, dluup.ps1 is run to create it.

.PARAMETER ConverterDir
    Path to an extracted UUP Dump "Windows download script" package containing
    uup_download_windows.cmd and its tools. The package must be for the same
    build/language/edition requested in dluup. Either this or -ConverterUrl is
    required.

.PARAMETER ConverterUrl
    URL of a .zip containing the UUP Dump Windows download script package, used
    only when -ConverterDir is not supplied. Downloaded and extracted to the
    work directory.

.PARAMETER ConverterScript
    Converter entry-point script name inside -ConverterDir. Defaults to
    uup_download_windows.cmd.

.PARAMETER Arch
    Passed to dluup.ps1. Architecture: amd64 (default), arm64, x86, all.

.PARAMETER Search
    Passed to dluup.ps1. Defaults to 'Windows Server'.

.PARAMETER Language
    Passed to dluup.ps1. Defaults to 'en-us' (UUP-only sets must be en-us to
    match this workflow).

.PARAMETER Edition
    Passed to dluup.ps1. Specific edition(s) to download.

.PARAMETER IncludeCumulativeUpdates
    Passed to dluup.ps1. Include 'Cumulative Update' builds.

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

.PARAMETER VirtioFlavor
    Passed to mkiso.ps1. virtio-win OS subfolder; 'auto' detects from build.

.PARAMETER EditionIndex
    Passed to mkiso.ps1. Install image indexes to keep.

.PARAMETER AdkPath
    Passed to mkiso.ps1. ADK root override.

.PARAMETER NoAdkInstall
    Passed to mkiso.ps1. Disable automatic ADK install.

.PARAMETER Label
    Passed to mkiso.ps1. ISO volume label.

.PARAMETER WorkDir
    Scratch directory for all stages. Defaults to a temp folder.

.PARAMETER KeepWork
    Keep the work directory after a successful run.

.EXAMPLE
    .\buildall.ps1 -OutputIso D:\WinServer-virtio.iso `
        -ConverterDir 'C:\tools\uup-converter'

    Downloads the newest Windows Server amd64/en-us UUP set (all editions),
    converts it with the provided UUP Dump converter, slipstreams virtio, and
    writes the final ISO.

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
    [string]$ConverterScript = 'uup_download_windows.cmd',

    [ValidateSet('amd64', 'arm64', 'x86', 'all')]
    [string]$Arch = 'amd64',
    [string]$Search = 'Windows Server',
    [ValidatePattern('^(all|[a-z]{2,3}-[A-Za-z0-9]{2,4})$')]
    [string]$Language = 'en-us',
    [string[]]$Edition,
    [switch]$IncludeCumulativeUpdates,
    [ValidateRange(1, 64)]
    [int]$ThrottleLimit = 8,
    [ValidateRange(1, 20)]
    [int]$MaxRetries = 5,
    [string]$ApiBase = 'https://api.uupdump.net',
    [switch]$SkipHashCheck,
    [switch]$DryRun,

    [string]$VirtioSource = 'auto',
    [string]$VirtioFlavor = 'auto',
    [int[]]$EditionIndex,
    [string]$AdkPath,
    [switch]$NoAdkInstall,
    [ValidateLength(1, 32)]
    [string]$Label = 'WIN_SERVER_VIRTIO',

    [string]$WorkDir,
    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'

try {
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
} catch { }

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition

if (-not $WorkDir) {
    $WorkDir = Join-Path $env:TEMP ('buildall-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
}
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
Write-Host "Work dir: $WorkDir"

#-------------------------------------------------------------------------------
# Step 1 - obtain the UUP file set via dluup.ps1.
#-------------------------------------------------------------------------------
if (-not $UupDir) { $UupDir = Join-Path $WorkDir 'uup-files' }

$dluupArgs = @(
    '-OutputPath', $UupDir,
    '-Arch', $Arch,
    '-Search', $Search,
    '-Language', $Language,
    '-ApiBase', $ApiBase,
    '-ThrottleLimit', $ThrottleLimit,
    '-MaxRetries', $MaxRetries
)
if ($Edition)                   { $dluupArgs += @('-Edition', ($Edition -join ',')) }
if ($IncludeCumulativeUpdates)  { $dluupArgs += '-IncludeCumulativeUpdates' }
if ($SkipHashCheck)             { $dluupArgs += '-SkipHashCheck' }
if ($DryRun)                    { $dluupArgs += '-DryRun' }

Write-Host ''
Write-Host '=== Step 1: downloading UUP files (dluup.ps1) ===' -ForegroundColor Yellow
& (Join-Path $scriptDir 'dluup.ps1') @dluupArgs

if ($DryRun) {
    Write-Host ''
    Write-Host '-- Dry run complete: UUP file set described above was not converted. --' -ForegroundColor Yellow
    return
}

#-------------------------------------------------------------------------------
# Step 2 - resolve the UUP Dump converter.
#-------------------------------------------------------------------------------
if (-not $ConverterDir) {
    if (-not $ConverterUrl) {
        throw "Provide -ConverterDir (extracted UUP Dump Windows download script package) or -ConverterUrl. Get the package for your build from https://uupdump.net (choose 'Download using the Windows download script')."
    }
    $convZip = Join-Path $WorkDir 'uup-converter.zip'
    Write-Host "Downloading converter package from $ConverterUrl ..." -ForegroundColor Cyan
    Invoke-WebRequest -Uri $ConverterUrl -OutFile $convZip -UseBasicParsing
    $ConverterDir = Join-Path $WorkDir 'uup-converter'
    New-Item -ItemType Directory -Force -Path $ConverterDir | Out-Null
    Expand-Archive -LiteralPath $convZip -DestinationPath $ConverterDir -Force
    Remove-Item -LiteralPath $convZip -Force
}

$convScript = Join-Path $ConverterDir $ConverterScript
if (-not (Test-Path -LiteralPath $convScript)) {
    throw "Converter script not found: $convScript. Verify -ConverterDir and -ConverterScript."
}

#-------------------------------------------------------------------------------
# Step 3 - fold the parallel-downloaded UUP files into the converter dir so it
# skips the download phase and goes straight to conversion.
#-------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Step 2: merging UUP files into converter dir ===' -ForegroundColor Yellow
Write-Host "From: $UupDir"
Write-Host "To  : $ConverterDir"
& robocopy $UupDir $ConverterDir /E /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy of UUP files failed (exit $LASTEXITCODE)." }

#-------------------------------------------------------------------------------
# Step 4 - run the UUP Dump converter (produces an .iso or a staged tree).
#-------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Step 3: running UUP Dump converter ===' -ForegroundColor Yellow
$convProc = Start-Process -FilePath 'cmd.exe' `
    -ArgumentList @('/c', $convScript) `
    -WorkingDirectory $ConverterDir `
    -RedirectStandardInput 'NUL' `
    -NoNewWindow -Wait -PassThru
if ($convProc.ExitCode -ne 0) {
    throw "UUP Dump converter exited with code $($convProc.ExitCode)."
}

# Locate converter output: prefer a produced .iso, else a staged sources tree.
$convIso = Get-ChildItem -LiteralPath $ConverterDir -Filter *.iso -Recurse -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
$convSource = $null
if ($convIso) {
    $convSource = $convIso.FullName
}
elseif (Test-Path -LiteralPath (Join-Path $ConverterDir 'sources\install.wim')) {
    $convSource = $ConverterDir
}
elseif (Test-Path -LiteralPath (Join-Path $ConverterDir 'sources\install.esd')) {
    $convSource = $ConverterDir
}
if (-not $convSource) {
    throw "Converter produced no .iso or staged 'sources' tree under $ConverterDir."
}
Write-Host "Converter output: $convSource"

#-------------------------------------------------------------------------------
# Step 5 - slipstream virtio and build the final ISO via mkiso.ps1.
#-------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Step 4: slipstreaming virtio and building ISO (mkiso.ps1) ===' -ForegroundColor Yellow
$mkArgs = @(
    '-SourcePath', $convSource,
    '-OutputIso', $OutputIso,
    '-VirtioSource', $VirtioSource,
    '-VirtioFlavor', $VirtioFlavor,
    '-Label', $Label,
    '-WorkDir', $WorkDir
)
if ($EditionIndex) { $mkArgs += @('-EditionIndex', $EditionIndex) }
if ($AdkPath)      { $mkArgs += @('-AdkPath', $AdkPath) }
if ($NoAdkInstall) { $mkArgs += '-NoAdkInstall' }
if ($KeepWork)     { $mkArgs += '-KeepWork' }

& (Join-Path $scriptDir 'mkiso.ps1') @mkArgs

Write-Host ''
Write-Host "DONE. Final ISO: $OutputIso" -ForegroundColor Green
