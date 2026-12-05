#Requires -Version 5.1
<#
.SYNOPSIS
    Static guard for ci/boot-to-desktop.sh.

.DESCRIPTION
    The boot test boots the ISO with a no-prompt EFI boot image, so no keyboard
    input is needed to reach Windows Setup. Sending keys is actively harmful:
    once Setup's "Installing" screen appears (within ~15-20s) its Cancel button
    has focus, so a stray Enter cancels the install and Escape opens a modal
    "Are you sure you want to quit?" dialog that stalls the run until timeout.
    Two CI runs were lost to exactly this. This test makes re-introducing any
    key injection a hard failure.

    The script is bash and cannot run on this Windows test runner, so this test
    statically verifies the safety-critical properties:
      * the script is LF-only (a CRLF script dies on the Linux runner)
      * it never sends keys via the QEMU monitor (no "sendkey")
      * it still keys pass/fail off the deterministic COM1 marker
      * the boot deadline knob is still present

.EXAMPLE
    .\ci\test-boot-nokeys.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'ci/boot-to-desktop.sh'

$failures = 0

function Assert-Contains([string]$text, [string]$needle, [string]$label) {
    if ($text.Contains($needle)) { Write-Host "  [PASS] $label" }
    else { Write-Host "  [FAIL] $label - expected to find: $needle"; $script:failures++ }
}

function Assert-Excludes([string]$text, [string]$needle, [string]$label) {
    if ($text.Contains($needle)) { Write-Host "  [FAIL] $label - must not contain: $needle"; $script:failures++ }
    else { Write-Host "  [PASS] $label" }
}

if (-not (Test-Path -LiteralPath $scriptPath)) { throw "missing $scriptPath" }

$scriptBytes = [System.IO.File]::ReadAllBytes($scriptPath)
$scriptText = [System.Text.Encoding]::UTF8.GetString($scriptBytes)

if ($scriptBytes -contains 13) {
    Write-Host '  [FAIL] boot-to-desktop.sh contains CR bytes; it must be LF-only for the Linux runner'
    $failures++
}
else {
    Write-Host '  [PASS] boot-to-desktop.sh is LF-only'
}

# No key injection: neither "sendkey <k>" piped to the monitor nor a helper.
Assert-Excludes $scriptText 'sendkey' 'boot-to-desktop.sh sends no keypresses'

# Pass/fail must remain keyed off the deterministic COM1 marker, not pixels.
foreach ($needle in @('AUTOBOOT_OK', 'MARKER_TOKEN', 'serial.log', 'BOOT_TIMEOUT_MINUTES')) {
    Assert-Contains $scriptText $needle "boot-to-desktop.sh references $needle"
}

# Document the reason (guards against someone deleting the comment and re-adding keys blindly).
Assert-Contains $scriptText 'efisys_noprompt' 'boot-to-desktop.sh documents the no-prompt boot image'

if ($failures) {
    throw "RESULT: FAIL - $failures boot-script check(s) failed."
}
Write-Host ''
Write-Host 'RESULT: PASS - boot script sends no keypresses and keeps the COM1 marker contract.'
