#Requires -Version 5.1
<#
.SYNOPSIS
    Unit test for the build-title filter in dluup.ps1.

.DESCRIPTION
    dluup.ps1 picks the target build from UUP Dump's date-sorted /listid.php
    results, which mix real installable builds with update packages:

      * "OOBE Update for Windows 11 - KB5130475 (26300.9792)"
      * "Preview Update for Windows 11 (26300.10075)"
      * "Cumulative Update for Windows Server 2025 (...)"
      * ".NET Framework Preview Update for Windows 11 - KB... (...)"

    Update packages are single-file payloads; /get.php rejects them with
    UNSUPPORTED_COMBINATION when asked for every edition, which is exactly how
    a Windows 11 CI build failed on 2026-12-02 (run 46893670954). Installable
    builds are titled "Windows ... Build/channel" and must pass the filter.

    The function under test is extracted from dluup.ps1 with the PowerShell
    AST, so this exercises the real shipped code.

.EXAMPLE
    .\ci\test-uup-build-filter.ps1
#>
[CmdletBinding()]
param(
    [string]$DluupPath
)

$ErrorActionPreference = 'Stop'

if (-not $DluupPath) {
    $DluupPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'dluup.ps1'
}

if (-not (Test-Path -LiteralPath $DluupPath)) {
    throw "dluup.ps1 not found: $DluupPath"
}

#--- extract the function under test from dluup.ps1 ---------------------------
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $DluupPath).Path, [ref]$tokens, [ref]$errors)
if ($errors.Count) {
    throw "Could not parse $DluupPath : $($errors[0].Message)"
}

$defs = $ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $n.Name -eq 'Test-InstallableBuildTitle'
}, $true)

if (-not $defs) {
    throw "Function 'Test-InstallableBuildTitle' not found in $DluupPath - the test is out of date."
}
Invoke-Expression ($defs | ForEach-Object { $_.Extent.Text } | Out-String)

#--- the cases ---------------------------------------------------------------
# First 12 titles of the live /listid.php?search=Windows+11&sortByDate=1
# response on 2026-12-02, plus Server and older shapes.
$failures = 0

$excluded = @(
    'OOBE Update for Windows 11 - KB5130475 (26300.9792)',
    'Preview Update for Windows 11 (26300.10075)',
    'Critical OOBE Update for Windows 11 - KB5135000 (26100.10073) (3)',
    '.NET Framework Preview Update for Windows 11 - KB5137005 (28000.9364) (2)',
    'Cumulative Update for Windows 11 (26100.2894)',
    'Cumulative Update for Windows Server 2025 (26100.1742)',
    'Delta Update for Windows Server 2022 (20348.1)',
    'Servicing Stack Update for Windows Server 2019 - KB5039895'
)

$included = @(
    'Windows 11 Insider Preview 29712.1000 (rs_prerelease)',
    'Windows 11 Insider Preview Build 27898 (Canary Channel)',
    'Windows 11 Insider Preview Feature Update (26320.10022)',
    'Feature update to Windows 11 24H2 Build 26100.1742 (2110.240905-1332)',
    'Windows Server 2028 Insider Preview Build 29706',
    'Windows Server 2025 Build 26100.1 (ge_release)',
    'Windows 11 24H2 Build 26100.1301'
)

foreach ($title in $excluded) {
    if (Test-InstallableBuildTitle $title) {
        Write-Host "  [FAIL] update package passed the filter: $title"
        $failures++
    }
    else {
        Write-Host "  [PASS] update package excluded: $title"
    }
}

foreach ($title in $included) {
    if (-not (Test-InstallableBuildTitle $title)) {
        Write-Host "  [FAIL] installable build rejected: $title"
        $failures++
    }
    else {
        Write-Host "  [PASS] installable build kept: $title"
    }
}

if ($failures) {
    throw "RESULT: FAIL - $failures filter case(s) misbehaved."
}
Write-Host ''
Write-Host 'RESULT: PASS - build title filter behaves correctly.'
