#Requires -Version 5.1
<#
.SYNOPSIS
    Unit test for the install-image index resolution in mkiso.ps1.

.DESCRIPTION
    mkiso.ps1 picks which edition an unattended install targets via
    -InstallEdition (e.g. 'ServerStandard'). Two naming conventions have to be
    handled:

      * legacy WIM names, e.g. 'Windows Server 2025 ServerStandardCore' and
        'Windows Server 2025 ServerStandard', where the request is a literal
        substring of the Core name;
      * the names the UUP converter actually emits, e.g.
        'Windows Server 2028 Standard' and
        'Windows Server 2028 Standard (Desktop Experience)', where the request
        'SERVERSTANDARD' is not a substring of anything because a build number
        sits between SERVER and STANDARD.

    Without a CORE suffix the Desktop Experience image is preferred, because
    that is the one that reaches a desktop.

    The functions under test are extracted from mkiso.ps1 with the PowerShell
    AST, so this exercises the real shipped code. DISM is stubbed with canned
    /Get-ImageInfo output: no image, no hypervisor, no download.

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

#--- extract the functions under test from mkiso.ps1 -------------------------
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $MkIsoPath).Path, [ref]$tokens, [ref]$errors)
if ($errors.Count) {
    throw "Could not parse $MkIsoPath : $($errors[0].Message)"
}

$wanted = @(
    'Invoke-Checked',
    'Get-ImageInfoTable',
    'Format-ImageInfoTable',
    'Test-EditionSubsequence',
    'Get-EditionTokens',
    'Resolve-InstallIndex'
)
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
$script:dismStub = ''

function dism {
    param([Parameter(ValueFromRemainingArguments = $true)]$Rest)
    $script:dismStub
}

# mkiso.ps1 calls DISM as '& $dism /Get-ImageInfo ...', so $dism must resolve
# to the stub above.
$script:dism = 'dism'

$legacyStub = @'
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

# Exactly what the UUP converter emitted for the Server 29706 Insider build.
$converterStub = @'
Index : 1
Name : Windows Server 2028 Standard
Description : Windows Server 2028 Standard
Size : 12,345,678 bytes

Index : 2
Name : Windows Server 2028 Standard (Desktop Experience)
Description : Windows Server 2028 Standard (Desktop Experience)
Size : 12,345,678 bytes

Index : 3
Name : Windows Server 2028 Datacenter
Description : Windows Server 2028 Datacenter
Size : 12,345,678 bytes

Index : 4
Name : Windows Server 2028 Datacenter (Desktop Experience)
Description : Windows Server 2028 Datacenter (Desktop Experience)
Size : 12,345,678 bytes

Index : 5
Name : Windows Server 2028 Datacenter Azure Edition
Description : Windows Server 2028 Datacenter Azure Edition
Size : 12,345,678 bytes

Index : 6
Name : Windows Server 2028 Datacenter Azure Edition (Desktop Experience)
Description : Windows Server 2028 Datacenter Azure Edition (Desktop Experience)
Size : 12,345,678 bytes

The operation completed successfully.
'@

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

Write-Host '--- Invoke-Checked argument forwarding ---'
# Regression guard: Invoke-Checked must not name its list parameter '$Args'.
# $Args is a PowerShell automatic variable, and using it as a parameter name
# silently drops the list - DISM then runs with no arguments at all and prints
# its help text (which is exactly how driver injection broke once).
$script:recorded = $null
function recordexe {
    param([Parameter(ValueFromRemainingArguments = $true)]$Rest)
    $script:recorded = $Rest
}
$global:LASTEXITCODE = 0
Invoke-Checked 'recordexe' @('/Mount-Image', '/Index:2', '/MountDir:C:\mnt')
Assert-Equal '/Mount-Image /Index:2 /MountDir:C:\mnt' ($script:recorded -join ' ') `
    'Invoke-Checked forwards every argument to the tool'

Write-Host ''
Write-Host '--- table parsing ---'
$script:dismStub = $legacyStub
$rows = @(Get-ImageInfoTable -ImageFile 'stub.wim')
Assert-Equal 3 $rows.Count 'three image indexes parsed'
Assert-Equal 1 $rows[0].Index 'index 1 parsed'
Assert-Equal 'Windows Server 2025 ServerStandardCore' $rows[0].Name 'index 1 name parsed'
Assert-Equal 2 $rows[1].Index 'index 2 parsed'
Assert-Equal 'Windows Server 2025 ServerStandard' $rows[1].Name 'index 2 name parsed'

Write-Host ''
Write-Host '--- legacy naming (ServerStandard / ServerStandardCore) ---'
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
Write-Host '--- converter naming (Windows Server 2028 Standard (Desktop Experience)) ---'
$script:dismStub = $converterStub
Assert-Equal 2 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'SERVERSTANDARD') `
    'SERVERSTANDARD resolves to the Desktop Experience index'
Assert-Equal 1 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'SERVERSTANDARDCORE') `
    'SERVERSTANDARDCORE resolves to the Core index'
Assert-Equal 4 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'SERVERDATACENTER') `
    'SERVERDATACENTER resolves to the Datacenter Desktop Experience index'
Assert-Equal 6 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'SERVERDATACENTERAZUREEDITION') `
    'SERVERDATACENTERAZUREEDITION resolves to its Desktop Experience index'
Assert-Equal 5 (Resolve-InstallIndex -ImageFile 'stub.wim' -Edition 'Server Datacenter Azure Edition Core') `
    'Azure Edition Core resolves to the non-Desktop index'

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
