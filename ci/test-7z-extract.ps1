<#
    Regression probe: extracting a file from a .7z by an explicit member path
    must work through PowerShell's native argument binder.

    Why this exists: the UUP converter package is a .7z that buildall.ps1 (and
    this test suite) extracts with 7-Zip. Written as an inline comma list -

        & $sevenZ 'e', $archive, 'bin\wimlib-imagex.exe', "-o$out", '-y'

    - PowerShell 7 can collapse the list into a single literal token ('e',)
    that 7-Zip rejects with "Unsupported command". Passing an explicit array
    and splatting it (& $sevenZ @args) is the portable form.

    This test builds a throwaway .7z, extracts bin\wimlib-imagex.exe with the
    production pattern, and asserts the file lands in the output directory.
    No network access is required.

    Exit code 0 = extraction works, 1 = broken.
#>
[CmdletBinding()]
param(
    [string]$WorkDir,
    [string]$SevenZip
)

$ErrorActionPreference = 'Stop'

function Resolve-SevenZip {
    param([string]$Explicit)

    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit)) { throw "7-Zip not found at '$Explicit'." }
        return (Resolve-Path -LiteralPath $Explicit).Path
    }

    foreach ($c in @(
        (Join-Path ${env:ProgramFiles} '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramW6432} '7-Zip\7z.exe'),
        (Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')
    )) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }

    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    throw '7-Zip (7z.exe) is required to run this test. Install 7-Zip or pass -SevenZip <path>.'
}

$sevenZ = Resolve-SevenZip -Explicit $SevenZip
Write-Host "Using 7-Zip: $sevenZ"

if (-not $WorkDir) {
    $WorkDir = Join-Path $env:TEMP ('test-7z-extract-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
}
if (Test-Path -LiteralPath $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $WorkDir 'bin') | Out-Null

try {
    Set-Content -LiteralPath (Join-Path $WorkDir 'bin\wimlib-imagex.exe') -Value 'dummy-wimlib'
    $archive = Join-Path $WorkDir 'converter.7z'

    # Store the member as bin\wimlib-imagex.exe relative to the archive root,
    # matching the real uup-converter package layout.
    Push-Location -LiteralPath $WorkDir
    try {
        $createArgs = @('a', $archive, 'bin\wimlib-imagex.exe')
        & $sevenZ @createArgs | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "archive creation failed (exit $LASTEXITCODE)" }
    }
    finally { Pop-Location }

    $outDir = Join-Path $WorkDir 'out'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null

    # The production pattern: explicit array + splat, extracting with paths.
    $sevenZArgs = @('x', $archive, "-o$outDir", '-y')
    & $sevenZ @sevenZArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "extraction failed (exit $LASTEXITCODE)" }

    $extracted = Join-Path $outDir 'bin\wimlib-imagex.exe'
    if (-not (Test-Path -LiteralPath $extracted)) {
        throw "extracted file missing at $extracted (7-Zip accepted the command but matched no member)"
    }

    Write-Host 'RESULT: PASS - 7-Zip extract via explicit array works.' -ForegroundColor Green
    exit 0
}
catch {
    Write-Host "RESULT: FAIL - $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
