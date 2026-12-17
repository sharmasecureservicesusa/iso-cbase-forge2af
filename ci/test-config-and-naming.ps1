#Requires -Version 5.1
<#
.SYNOPSIS
    Unit test for Windows 11 (w11) and Windows Server (ws22) settings mapping
    and ISO object storage naming.

.DESCRIPTION
    Statically and dynamically verifies:
      * w11/ and ws22/ folders contain ConvertConfig.ini and CustomAppsList.txt
      * w11/ConvertConfig.ini has StartVirtual=1, vAutoEditions containing Enterprise, CustomList=1
      * ws22/ConvertConfig.ini has StartVirtual=0, CustomList=1
      * buildall.ps1 maps target OS to w11/ws22 settings folders
      * buildall.ps1 enforces AutoExit=1 and CustomList=1 for non-interactive conversion
      * the converter configs enable the full update/component set
        (AddUpdates, Cleanup, NetFx3) for the final images
      * buildall.ps1 bounds robocopy retries so a disk failure is visible
      * the build job runs on the larger 300 GB SSD GitHub-hosted runner
      * S4_KEY in verify-autoboot.yml and publish-iso.yml formats as
        winuup/win-${EDITION_SLUG}-${YEAR}-${TIMESTAMP}.iso (all ISOs in same folder)
      * publish-s4.sh enforces per-edition retention matching win-${EDITION_SLUG}-*.iso

.EXAMPLE
    .\ci\test-config-and-naming.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$failures = 0

function Assert([bool]$Condition, [string]$Message) {
    if ($Condition) {
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] $Message" -ForegroundColor Red
        $script:failures++
    }
}

Write-Host '--- 1. Settings files in w11 and ws22 ---'
$w11Ini  = Join-Path $root 'w11/ConvertConfig.ini'
$w11Txt  = Join-Path $root 'w11/CustomAppsList.txt'
$ws22Ini = Join-Path $root 'ws22/ConvertConfig.ini'
$ws22Txt = Join-Path $root 'ws22/CustomAppsList.txt'

Assert (Test-Path -LiteralPath $w11Ini) 'w11/ConvertConfig.ini exists'
Assert (Test-Path -LiteralPath $w11Txt) 'w11/CustomAppsList.txt exists'
Assert (Test-Path -LiteralPath $ws22Ini) 'ws22/ConvertConfig.ini exists'
Assert (Test-Path -LiteralPath $ws22Txt) 'ws22/CustomAppsList.txt exists'

$w11IniContent  = Get-Content -LiteralPath $w11Ini -Raw
$w11TxtContent  = Get-Content -LiteralPath $w11Txt -Raw
$ws22IniContent = Get-Content -LiteralPath $ws22Ini -Raw
$ws22TxtContent = Get-Content -LiteralPath $ws22Txt -Raw

Assert ($w11IniContent -match 'StartVirtual\s*=\s*1') 'w11 StartVirtual=1'
Assert ($w11IniContent -match 'vAutoEditions\s*=\s*.*Enterprise') 'w11 vAutoEditions includes Enterprise'
Assert ($w11IniContent -match 'CustomList\s*=\s*1') 'w11 CustomList=1'
Assert ($w11TxtContent -match 'Microsoft\.WindowsTerminal_8wekyb3d8bbwe') 'w11 CustomAppsList has Windows Terminal'

Assert ($ws22IniContent -match 'StartVirtual\s*=\s*0') 'ws22 StartVirtual=0'
Assert ($ws22IniContent -match 'CustomList\s*=\s*1') 'ws22 CustomList=1'
Assert ($ws22TxtContent -match 'Microsoft\.Windows\.DevHome_8wekyb3d8bbwe') 'ws22 CustomAppsList has DevHome'

Write-Host '--- 2. buildall.ps1 settings mapping ---'
$buildallPath = Join-Path $root 'buildall.ps1'
$buildallText = Get-Content -LiteralPath $buildallPath -Raw

Assert ($buildallText -match '\[string\]\$OS\s*=\s*''auto''') 'buildall.ps1 defines $OS parameter'
Assert ($buildallText -match '\[string\]\$ConfigDir') 'buildall.ps1 defines $ConfigDir parameter'
Assert ($buildallText -match 'targetFolder\s*=\s*if\s*\(\$resolvedOS\s*-eq\s*''windows-11''\)\s*\{\s*''w11''\s*\}\s*else\s*\{\s*''ws22''\s*\}') `
    'buildall.ps1 resolves w11 folder for windows-11 and ws22 for windows-server'
Assert ($buildallText -match 'Copy-Item.*CustomAppsList\.txt') 'buildall.ps1 copies CustomAppsList.txt to converter dir'
Assert ($buildallText -match 'Copy-Item.*ConvertConfig\.ini') 'buildall.ps1 copies ConvertConfig.ini to converter dir'
Assert ($buildallText -match 'Set-ConvertConfigValue -Path \$convIni -Key ''AutoExit''\s+-Value ''1''') `
    'buildall.ps1 enforces AutoExit=1'
Assert ($buildallText -match 'Set-ConvertConfigValue -Path \$convIni -Key ''CustomList''\s+-Value ''1''') `
    'buildall.ps1 enforces CustomList=1 when CustomAppsList.txt exists'

Write-Host '--- 2b. Full update/component set and a runner with enough disk ---'
foreach ($pair in @(@{ Name = 'w11'; Text = $w11IniContent }, @{ Name = 'ws22'; Text = $ws22IniContent })) {
    Assert ($pair.Text -match 'AddUpdates\s*=\s*1') "$($pair.Name) AddUpdates=1"
    Assert ($pair.Text -match 'Cleanup\s*=\s*1') "$($pair.Name) Cleanup=1"
    Assert ($pair.Text -match 'NetFx3\s*=\s*1') "$($pair.Name) NetFx3=1"
    Assert ($pair.Text -match 'SkipISO\s*=\s*0') "$($pair.Name) SkipISO=0"
}
$autobootYmlForConfig = Get-Content -LiteralPath (Join-Path $root '.github/workflows/verify-autoboot.yml') -Raw
# Standard windows-2025 only has 14 GB SSD; UUP + converter + mkiso need far more.
Assert ($autobootYmlForConfig -match 'runs-on:\s*win8c32gb300ssd') 'build job uses the 8-core/300 GB SSD larger runner'
# Moving the UUP set instead of duplicating ~16 GiB saves disk and copy time.
Assert ($autobootYmlForConfig -match "ConverterUupMode\s*=\s*'move'") 'workflow uses ConverterUupMode move'
$robocopyRetries = [regex]::Matches($buildallText, '/R:2 /W:5').Count
Assert ($robocopyRetries -ge 3) "all three robocopy calls bound retries (got $robocopyRetries)"

Write-Host '--- 3. S4 object storage naming: win-edition-year-timestamp.iso in same folder ---'
$autobootYml = Get-Content -LiteralPath (Join-Path $root '.github/workflows/verify-autoboot.yml') -Raw
$publishYml  = Get-Content -LiteralPath (Join-Path $root '.github/workflows/publish-iso.yml') -Raw

Assert ($autobootYml -match 'S4_KEY="winuup/win-\$\{EDITION_SLUG\}-\$\{YEAR\}-\$\{TIMESTAMP\}\.iso"') `
    'verify-autoboot.yml formats S4_KEY as winuup/win-${EDITION_SLUG}-${YEAR}-${TIMESTAMP}.iso'
Assert ($publishYml -match 'S4_KEY="winuup/win-\$\{EDITION_SLUG\}-\$\{YEAR\}-\$\{TIMESTAMP\}\.iso"') `
    'publish-iso.yml formats S4_KEY as winuup/win-${EDITION_SLUG}-${YEAR}-${TIMESTAMP}.iso'

Assert ($autobootYml -notmatch 'winuup/\$\{OS\}/\$\{EDITION_SLUG\}/final\.iso') `
    'verify-autoboot.yml does not split ISOs into separate edition subfolders'
Assert ($publishYml -notmatch 'winuup/\$\{OS\}/\$\{EDITION_SLUG\}/final\.iso') `
    'publish-iso.yml does not split ISOs into separate edition subfolders'

Write-Host '--- 4. publish-s4.sh per-edition retention in shared folder ---'
$publishSh = Get-Content -LiteralPath (Join-Path $root 'ci/publish-s4.sh') -Raw

Assert ($publishSh -match 'EDITION_PATTERN="win-\$\{EDITION_SLUG\}-\*\.iso"') `
    'publish-s4.sh sets EDITION_PATTERN to win-${EDITION_SLUG}-*.iso'
Assert ($publishSh -match 'rclone lsf "(?:S4:)?\$S4_BUCKET/\$KEY_DIR" --include "\$EDITION_PATTERN"') `
    'publish-s4.sh checks and prunes only ISOs matching the edition pattern'
Assert ($publishSh -match 'FINAL_ISO_COUNT=.*--include "\$EDITION_PATTERN"') `
    'publish-s4.sh verifies retention per edition pattern'

Write-Host ''
if ($failures -gt 0) {
    throw "RESULT: FAIL - $failures check(s) failed."
}
Write-Host 'RESULT: PASS - settings mapping and ISO naming behave as expected.' -ForegroundColor Green
