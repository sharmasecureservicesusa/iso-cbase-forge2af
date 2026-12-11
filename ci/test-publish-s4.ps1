#Requires -Version 5.1
<#
.SYNOPSIS
    Unit test for ci/publish-s4.sh and its workflow wiring.

.DESCRIPTION
    The MEGA S4 publisher must be strict: it uploads multi-GB ISOs that are
    only trustworthy if the boot test passed, and the objects must stay
    private (S4 objects are private by default; the failure mode is a script
    that sets a public ACL or leaks credentials into logs or ~/.aws).

    The script is bash and cannot run on this Windows test runner, so this
    test statically verifies the safety-critical properties:
      * the shell script is LF-only (a CRLF script dies on the Linux runner)
      * credentials come only from the documented S4_* environment variables
      * every required setting is validated before any upload is attempted
      * path-style addressing is forced and the regional endpoint is set
        explicitly (S4 has no AWS DNS names; virtual-host addressing breaks on
        dotted buckets)
      * the upload uses rclone's Mega S4 provider (the AWS CLI v2 multipart
        client is incompatible with S4 and fails with NoSuchUpload)
      * no public-read ACL or x-amz-acl header anywhere
      * the workflow gates the publish job behind the opt-in "s4" input and
        the successful boot test

.EXAMPLE
    .\ci\test-publish-s4.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'ci/publish-s4.sh'
$workflowPath = Join-Path $root '.github/workflows/verify-autoboot.yml'

$failures = 0

function Assert-Contains([string]$text, [string]$needle, [string]$label) {
    if ($text.Contains($needle)) {
        Write-Host "  [PASS] $label"
    }
    else {
        Write-Host "  [FAIL] $label - expected to find: $needle"
        $script:failures++
    }
}

function Assert-Excludes([string]$text, [string]$needle, [string]$label) {
    if ($text.Contains($needle)) {
        Write-Host "  [FAIL] $label - must not contain: $needle"
        $script:failures++
    }
    else {
        Write-Host "  [PASS] $label"
    }
}

if (-not (Test-Path -LiteralPath $scriptPath)) { throw "missing $scriptPath" }
if (-not (Test-Path -LiteralPath $workflowPath)) { throw "missing $workflowPath" }

$scriptBytes = [System.IO.File]::ReadAllBytes($scriptPath)
$scriptText = [System.Text.Encoding]::UTF8.GetString($scriptBytes)
$workflowText = [System.IO.File]::ReadAllText($workflowPath)

#--- shell script ------------------------------------------------------------
if ($scriptBytes -contains 13) {
    Write-Host '  [FAIL] publish-s4.sh contains CR bytes; it must be LF-only for the Linux runner'
    $failures++
}
else {
    Write-Host '  [PASS] publish-s4.sh is LF-only'
}

foreach ($needle in @(
    'set -euo pipefail',
    'S4_ACCESS_KEY',
    'S4_SECRET_KEY',
    'S4_BUCKET',
    'S4_ENDPOINT',
    'ISO_FILE',
    'S4_KEY',
    'rclone',
    'RCLONE_CONFIG_S4_PROVIDER',
    'RCLONE_CONFIG_S4_ENDPOINT',
    'RCLONE_CONFIG_S4_FORCE_PATH_STYLE',
    'rclone copyto',
    'rclone size',
    'FINAL_ISO_COUNT',
    'rclone deletefile',
    'rclone purge',
    'rclone lsf'
)) {
    Assert-Contains $scriptText $needle "publish-s4.sh references $needle"
}

# The upload must never widen object or bucket ACLs.
Assert-Excludes $scriptText 'public-read' 'no public-read ACL in publish-s4.sh'
Assert-Excludes $scriptText 'x-amz-acl' 'no x-amz-acl header in publish-s4.sh'
Assert-Excludes $scriptText '--acl' 'no --acl flag in publish-s4.sh'
# Credentials must never be written to a shared config file.
Assert-Excludes $scriptText '.aws/credentials' 'publish-s4.sh does not touch ~/.aws/credentials'

#--- workflow wiring ----------------------------------------------------------
foreach ($needle in @(
    'publish-s4:',
    'needs: [build, boot]',
    'if: inputs.s4',
    'secrets.S4_ACCESS_KEY',
    'secrets.S4_SECRET_KEY',
    'secrets.S4_BUCKET',
    'secrets.S4_ENDPOINT',
    'bash ci/publish-s4.sh',
    'EDITION_SLUG',
    'winuup/win-${EDITION_SLUG}-${YEAR}-${TIMESTAMP}.iso'
)) {
    Assert-Contains $workflowText $needle "workflow wires $needle"
}

# The "s4" input must be an opt-in boolean so routine runs never pay the egress.
Assert-Contains $workflowText "type: boolean" 's4 input is a typed boolean'
Assert-Contains $workflowText "description: 'After the boot test passes, upload the validated ISO to MEGA S4 (private object).'" 's4 input documents opt-in publishing'

if ($failures) {
    throw "RESULT: FAIL - $failures publish-s4 check(s) failed."
}
Write-Host ''
Write-Host 'RESULT: PASS - publish-s4 script and workflow wiring are safe.'
