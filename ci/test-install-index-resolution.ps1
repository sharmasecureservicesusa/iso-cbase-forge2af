#Requires -Version 5.1
<#
.SYNOPSIS
    Unit test for the install-image index resolution in mkiso.ps1.

.DESCRIPTION
    mkiso.ps1 can pick which edition an unattended install targets via
    -InstallEdition (e.g. 'ServerStandard'). That resolution has to be
    whole-word aware: 'ServerStandard' must NOT match 'ServerStandardCore',
    which is the classic trap because the two differ only by a suffix and
    'ServerStandard' is a literal substring of 'ServerStandardCore'.

    The functions under test are extracted from mkiso.ps1 with the PowerShell
    AST, so this test exercises the real shipped code rather than a copy.
    DISM is stubbed with canned /Get-ImageInfo output, so no image, no
    hypervisor and no download is required.

.EXAMPLE
    .\ci\test-install-index-resolution.ps1
#>
[CmdletBinding()]
param(
    [string]$MkIsoPath
)

$ErrorActionPreference = 'Stop'

if (-not $MkIsoPath) {
    $MkIsoPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'mkiso.ps1'
}

if (-not (Test-Path -LiteralPath $MkIsoPath)) {
    throw "mkiso.ps1 not found: $MkIsoPath"
}

#--- extract the three functions under test from mkiso.ps1 --------------------
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $MkIsoPath).Path, [ref]$tokens, [ref]$errors)
if ($errors.Count) {
    throw "Could not parse $MkIsoPath : $($errors[0].Message)"
}

$wanted = @('Get-ImageInfoTable', 'Format-ImageInfoTable', 'Resolve-InstallIndex')
$defs = $ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $wanted -contains $n.Name
}, $true)

foreach ($name in $wanted) {
    if (-not ($defs | Where-Object { $_.Name -eq $name })) {
        throw "Function '$name' not found in $MkIsoPath - the test is out of date."
    }
}
Invoke-Expression ($defs | ForEach-Object { $_.Extent.Text } | Out-String)

#--- stub DISM ---------------------------------------------------------------
# Real-world Server install.wim layout produced by the UUP converter: index 1
# is a Core edition, index 2 the matching Desktop Experience edition.
$script:dismStub = @'
Index : 1
Name : Windows Server 2025 ServerStandardCore
Description : Windows Server 2025 ServerStandardCore
Size : 12,345,678 bytes

Index : 2
Name : Windows Server 2025 ServerStandard
Description : Windows Server 2025 ServerStandard
Size : 12,345,678 bytes

Index : 3
Name : Windows Server 2025 ServerDatacenterCore
Description : Windows Server 2025 ServerDatacenterCore
Size : 12,345,678 bytes

The operation completed successfully.
'@

function dism {
    param([Parameter(ValueFromRemainingArguments = $true)]$Rest)
    $script:dismStub
}

# mkiso.ps1 calls DISM as '& $dism /Get-ImageInfo ...', so $dism must resolve
# to the stub above.
$script:dism = 'dism'

#--- test harness -----------------------------------------------------------
$failures = New-Object System.Collections.Generic.List[string]

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ("$Expected" -eq "$Actual") {
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] $Message (expected '$Expected', got '$Actual')" -ForegroundColor Red
        $script:failures.Add($Message)
    }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern, [string]$Message)
    try {
        & $Action
        Write-Host "  [FAIL] $Message (no error thrown)" -ForegroundColor Red
        $script:failures.Add($Message)
    }
    catch {
        if ($_.Exception.Message -match $Pattern) {
            Write-Host "  [PASS] $Message" -ForegroundColor Green
        }
        else {
            Write-Host "  [FAIL] $Message (message was: $($_.Exception.Message))" -ForegroundColor Red
            $script:failures.Add($Message)
        }
    }
}

Write-Host '--- table parsing ---'
$rows = @(Get-ImageInfoTable -ImageFile 'stub.wim')
Assert-Equal 3 $rows.Count 'three image indexes parsed'
Assert-Equal 1 $rows[0].Index 'index 1 parsed'
Assert-Equal 'Windows Server 2025 ServerStandardCore' $rows[0].Name 'index 1 name parsed'
Assert-Equal 2 $rows[1].Index 'index 2 parsed'
Assert-Equal 'Windows Server 2025 ServerStandard' $rows[1].Name 'index 2 name parsed'

Write-Host ''
Write-Host '--- edition resolution ---'
Assert-Equal 2 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'ServerStandard') `
    'ServerStandard resolves to index 2 (not ServerStandardCore)'
Assert-Equal 1 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'ServerStandardCore') `
    'ServerStandardCore resolves to index 1'
Assert-Equal 3 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'ServerDatacenterCore') `
    'ServerDatacenterCore resolves to index 3'
Assert-Equal 2 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'serverstandard') `
    'edition matching is case-insensitive'
Assert-Equal 2 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'Server Standard') `
    'spaces in the requested edition are ignored'

Write-Host ''
Write-Host '--- error handling ---'
Assert-Throws { Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'Enterprise' } `
    'was not found' 'unknown edition reports the failure'
Assert-Throws { Resolve-InstallIndex -ImageFile 'stub.wim' -Edition '' } `
    'normalises to an empty string' 'empty edition is rejected'

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host 'RESULT: PASS - install index resolution behaves correctly.' -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: FAIL - $($failures.Count) problem(s):" -ForegroundColor Red
foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
exit 1
