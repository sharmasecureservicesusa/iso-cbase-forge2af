<#
    Regression probe: does DISM /Export-Image APPEND to an existing
    destination WIM, or overwrite/fail?

    mkiso.ps1 exports every requested install image index into the SAME
    destination WIM (buildall/mkiso Step 7). That is only correct if the
    export appends. This script answers the question without needing a
    multi-index source WIM: it exports the same index twice into one
    destination and inspects the resulting index count.

    A second export of the same index either
      (a) appends  -> destination ends up with 2 indexes  => APPENDS, or
      (b) overwrites-> destination still has 1 index       => OVERWRITES, or
      (c) errors   -> non-zero exit code                 => ERRORS.

    Exit code 0 = appends, 1 = does not.

.EXAMPLE
    .\ci\test-dism-multi-export.ps1 -Wimlib C:\tools\wimlib-imagex.exe
#>
[CmdletBinding()]
param(
    [string]$WorkDir = "$env:TEMP\dism-multi-export-test",
    [string]$Wimlib
)

$ErrorActionPreference = 'Stop'

# wimlib is only used to synthesize a throwaway source WIM (one index).
function Resolve-Wimlib {
    param([string]$Explicit, [string]$DownloadDir)

    if ($Explicit) { return $Explicit }

    foreach ($c in @(
        "$PSScriptRoot\..\tools\wimlib-imagex.exe",
        'C:\Program Files\wimlib\wimlib-imagex.exe'
    )) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }

    $cmd = Get-Command wimlib-imagex.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Path }

    # Self-bootstrap from the upstream converter package (~1.7 MiB).
    Write-Host 'wimlib-imagex.exe not found locally; bootstrapping from uupdump.net...' -ForegroundColor Cyan
    New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
    $archive = Join-Path $DownloadDir 'uup-converter-wimlib-v129.7z'
    $binDir  = Join-Path $DownloadDir 'convbin'
    $wimlib  = Join-Path $binDir 'wimlib-imagex.exe'

    Invoke-WebRequest -Uri 'https://git.uupdump.net/uup-dump/misc/raw/branch/master/uup-converter-wimlib-v129.7z' -OutFile $archive -UseBasicParsing

    # Use 7-Zip if present, otherwise bootstrap the standalone 7zr.exe too.
    $sevenZ = $null
    foreach ($c in @(
        (Join-Path ${env:ProgramFiles} '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramW6432} '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')
    )) {
        if ($c -and (Test-Path -LiteralPath $c)) { $sevenZ = (Resolve-Path -LiteralPath $c).Path; break }
    }
    if (-not $sevenZ) {
        $cmd7 = Get-Command '7z.exe' -ErrorAction SilentlyContinue
        if ($cmd7) { $sevenZ = $cmd7.Path }
    }
    if (-not $sevenZ) {
        $sevenZ = Join-Path $DownloadDir '7zr.exe'
        Invoke-WebRequest -Uri 'https://git.uupdump.net/uup-dump/misc/raw/branch/master/7zr.exe' -OutFile $sevenZ -UseBasicParsing
    }

    # Explicit array + splat: an inline comma list after a variable command
    # (& $exe 'x', 'y') can collapse into one literal token in PowerShell 7.
    #
    # Extract the whole archive (not just the .exe) so any side-by-side DLL
    # such as libwim-15.dll comes along with wimlib-imagex.exe.
    $sevenZArgs = @('x', $archive, "-o$binDir", '-y')
    & $sevenZ @sevenZArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Failed to extract the converter archive (exit $LASTEXITCODE)." }
    Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue

    $found = if (Test-Path -LiteralPath $wimlib) {
        $wimlib
    }
    else {
        $hit = Get-ChildItem -LiteralPath $binDir -Recurse -Filter 'wimlib-imagex.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) { $hit.FullName } else { $null }
    }
    if (-not $found) { throw "wimlib-imagex.exe did not appear after extracting $archive." }
    return $found
}

$dism = Join-Path $env:WINDIR 'System32\dism.exe'

# Reset the work dir BEFORE resolving wimlib, because the bootstrap extracts
# into it. Cleaning afterwards would delete the freshly downloaded tool.
if (Test-Path -LiteralPath $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

$wimlib = Resolve-Wimlib -Explicit $Wimlib -DownloadDir $WorkDir

# Confirm the tool actually runs (catches a missing side-by-side DLL).
& $wimlib '--version' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "wimlib-imagex.exe at '$wimlib' is not runnable (exit $LASTEXITCODE)." }

$srcDir = Join-Path $WorkDir 'src'
New-Item -ItemType Directory -Force -Path $srcDir | Out-Null
Set-Content -LiteralPath (Join-Path $srcDir 'alpha.txt') -Value 'alpha'

$src = Join-Path $WorkDir 'src.wim'
$dst = Join-Path $WorkDir 'dst.wim'

Write-Host '== Building a throwaway 1-index source WIM =='
& $wimlib capture $srcDir $src 'ALPHA' 'ALPHA' --compress=LZX | Out-Null
if ($LASTEXITCODE -ne 0) { throw "wimlib capture failed ($LASTEXITCODE)" }

function Get-IndexCount {
    param([string]$ImageFile)
    $xml = & $dism /Get-ImageInfo "/ImageFile:$ImageFile" /English | Out-String
    return ([regex]::Matches($xml, 'Index\s*:\s*(\d+)')).Count
}

Write-Host ''
Write-Host '== Export #1 into a fresh destination =='
& $dism /Export-Image "/SourceImageFile:$src" /SourceIndex:1 "/DestinationImageFile:$dst" /Compress:LZX
if ($LASTEXITCODE -ne 0) { throw "Export #1 failed ($LASTEXITCODE)" }
$count1 = Get-IndexCount $dst
Write-Host "destination index count after export #1: $count1"

Write-Host ''
Write-Host '== Export #2 into the SAME destination (the append test) =='
$out = & $dism /Export-Image "/SourceImageFile:$src" /SourceIndex:1 "/DestinationImageFile:$dst" /Compress:LZX 2>&1
$out | ForEach-Object { Write-Host "   $_" }
$exit2 = $LASTEXITCODE
$count2 = Get-IndexCount $dst

Write-Host ''
Write-Host "RESULT: exit=$exit2 indexCountBefore=$count1 indexCountAfter=$count2"

if ($exit2 -eq 0 -and $count2 -eq ($count1 + 1)) {
    Write-Host 'VERDICT: DISM /Export-Image APPENDS to an existing destination WIM.' -ForegroundColor Green
    Write-Host '         mkiso.ps1 can export every index into one install.wim.' -ForegroundColor Green
    exit 0
}
if ($exit2 -ne 0) {
    Write-Host 'VERDICT: DISM /Export-Image ERRORS on an existing destination WIM.' -ForegroundColor Yellow
    Write-Host '         mkiso.ps1 must export each index to its own WIM and merge.' -ForegroundColor Yellow
    exit 1
}
Write-Host 'VERDICT: DISM /Export-Image OVERWRITES the destination WIM.' -ForegroundColor Yellow
Write-Host '         mkiso.ps1 must export each index to its own WIM and merge.' -ForegroundColor Yellow
exit 1
