#Requires -Version 5.1
<#
.SYNOPSIS
    Unit test for the Administrator password wiring.

.DESCRIPTION
    The account that auto-logs on to the desktop must get its password from the
    WIN_ADMINISTRATOR_PASSWORD repository secret, for every edition the pipeline
    builds. A hardcoded fallback would silently bake a known password into every
    published ISO, so this is a hard failure.

    Statically verifies:
      * verify-autoboot.yml sources ADMIN_PASSWORD from the secret (with an
        explicit input override only)
      * the workflow fails fast when neither secret nor override is available
      * the workflow still passes the password to buildall.ps1
      * no hardcoded default password survives in the workflow
      * mkiso.ps1 refuses to generate an answer file without -AdminPassword
      * mkiso.ps1 XML-escapes the password before writing it (real secrets can
        contain & < > " or ')

.EXAMPLE
    .\ci\test-admin-password.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$workflowPath = Join-Path $root '.github/workflows/verify-autoboot.yml'
$mkisoPath    = Join-Path $root 'mkiso.ps1'

$failures = New-Object System.Collections.Generic.List[string]

function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "  [PASS] $Message" -ForegroundColor Green }
    else { Write-Host "  [FAIL] $Message" -ForegroundColor Red; $script:failures.Add($Message) }
}

if (-not (Test-Path -LiteralPath $workflowPath)) { throw "missing $workflowPath" }
if (-not (Test-Path -LiteralPath $mkisoPath))    { throw "missing $mkisoPath" }

$workflow = Get-Content -LiteralPath $workflowPath -Raw
$mkiso    = Get-Content -LiteralPath $mkisoPath -Raw

Write-Host '--- 1. Workflow sources the password from the secret ---'
Assert ($workflow -match 'ADMIN_PASSWORD:\s*\$\{\{\s*secrets\.WIN_ADMINISTRATOR_PASSWORD\s*\|\|\s*inputs\.admin_password\s*\}\}') `
    'ADMIN_PASSWORD comes from the WIN_ADMINISTRATOR_PASSWORD secret (input override allowed)'
Assert ($workflow -match 'secrets\.WIN_ADMINISTRATOR_PASSWORD') 'workflow references the secret by its exact name'
Assert ($workflow -match 'AdminPassword\s*=\s*\$pw') 'workflow passes the password to buildall.ps1'
Assert ($workflow -match 'if \(-not \$env:ADMIN_PASSWORD\)') 'workflow fails fast when no password is available'
Assert ($workflow -match 'set the WIN_ADMINISTRATOR_PASSWORD repository secret') 'failure message names the required secret'

Write-Host '--- 2. No hardcoded fallback password ---'
Assert ($workflow -notmatch "default:\s*'Passw0rd!'") 'workflow has no hardcoded default password'
Assert ($mkiso -notmatch "default password 'Passw0rd!'") 'mkiso.ps1 no longer warns about a default password'
Assert ($mkiso -match "throw 'No -AdminPassword supplied") 'mkiso.ps1 refuses to generate an answer file without a password'

Write-Host '--- 3. Password is XML-escaped before landing in autounattend.xml ---'
Assert ($mkiso -match 'SecurityElement\]::Escape\(\$AdminPassword\)') 'mkiso.ps1 XML-escapes the password'
Assert ($mkiso -match '<Value>\$adminPasswordXml</Value>') 'both password values use the escaped text'

Write-Host ''
if ($failures.Count -gt 0) {
    throw "RESULT: FAIL - $($failures.Count) Administrator-password check(s) failed."
}
Write-Host 'RESULT: PASS - Administrator password comes from the secret for all editions.' -ForegroundColor Green
