#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Structural "will this ISO autoboot to desktop?" check.

.DESCRIPTION
    Verifies the artifact properties that the runtime boot test depends on,
    without needing a hypervisor. This runs on the Blacksmith Windows runner
    after the ISO is built (or downloaded) and catches problems such as a
    missing/corrupt autounattend.xml or a broken UEFI boot layout long before
    the slow QEMU install test runs.

    Checks performed:
      1. autounattend.xml is present at the ISO root.
      2. It contains the settings that drive a hands-off install and
         auto-logon to the desktop:
           - AcceptEula            = true   (no EULA prompt)
           - WillWipeDisk          = true   (disk 0 wiped without prompt)
           - OSImage present               (an image index is selected)
           - AutoLogon/Enabled     = true   (THE "boot to desktop" signal)
         OOBE hides (SkipMachineOOBE / SkipUserOOBE / HideEULAPage) are
         reported as warnings rather than hard failures, since a custom
         answer file may legitimately differ.
      3. The ISO is UEFI bootable (efisys_noprompt.bin or efisys.bin).
      4. sources\boot.wim and sources\install.wim/.esd are present.

.PARAMETER IsoPath
    Path to the final ISO produced by buildall.ps1 / mkiso.ps1.

.EXAMPLE
    .\ci\verify-autoboot.ps1 -IsoPath D:\out\WinServer-virtio.iso
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$IsoPath
)

$ErrorActionPreference = 'Stop'

$failures = New-Object System.Collections.Generic.List[string]

function Assert {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        Write-Host "  [PASS] $Message" -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] $Message" -ForegroundColor Red
        $script:failures.Add($Message)
    }
}

function Get-LocalNode {
    param([System.Xml.XmlDocument]$Doc, [string]$LocalName)
    return $Doc.SelectSingleNode("//*[local-name()='$LocalName']")
}

function Get-LocalText {
    param([System.Xml.XmlDocument]$Doc, [string]$LocalName)
    $n = Get-LocalNode -Doc $Doc -LocalName $LocalName
    if ($null -eq $n) { return $null }
    return $n.InnerText
}

if (-not (Test-Path -LiteralPath $IsoPath)) {
    throw "ISO not found: $IsoPath"
}

$isoItem = Get-Item -LiteralPath $IsoPath
Write-Host "ISO : $IsoPath" -ForegroundColor Cyan
Write-Host ("Size: {0:N2} GiB" -f ($isoItem.Length / 1GB)) -ForegroundColor Cyan
Write-Host ''

$mounted = Mount-DiskImage -ImagePath (Resolve-Path -LiteralPath $IsoPath).Path -PassThru
try {
    $vol  = $mounted | Get-Volume
    $root = $vol.DriveLetter + ':\'
    if ($root -eq ':\') { throw "Could not resolve a drive letter for the mounted ISO." }
    Write-Host "Mounted ISO at $root" -ForegroundColor Cyan
    Write-Host ''

    Write-Host '--- autounattend.xml ---' -ForegroundColor Yellow
    $au = Join-Path $root 'autounattend.xml'
    Assert (Test-Path -LiteralPath $au) 'autounattend.xml present at ISO root'

    if (Test-Path -LiteralPath $au) {
        $xml = [xml](Get-Content -LiteralPath $au -Raw)

        $acceptEula = Get-LocalText -Doc $xml -LocalName 'AcceptEula'
        Assert ($acceptEula -eq 'true') "AcceptEula=true (got: '$acceptEula')"

        $wipe = Get-LocalText -Doc $xml -LocalName 'WillWipeDisk'
        Assert ($wipe -eq 'true') "WillWipeDisk=true (got: '$wipe')"

        $osImage = Get-LocalNode -Doc $xml -LocalName 'OSImage'
        Assert ($null -ne $osImage) 'OSImage/ImageInstall present (image index selected)'

        $autoLogon = Get-LocalNode -Doc $xml -LocalName 'AutoLogon'
        $enabled   = $null
        if ($null -ne $autoLogon) {
            $enabled = $autoLogon.SelectSingleNode("*[local-name()='Enabled']")
        }
        $enabledValue = if ($null -ne $enabled) { $enabled.InnerText } else { $null }
        Assert ($enabledValue -eq 'true') "AutoLogon/Enabled=true (got: '$enabledValue')"

        # The Linux boot test decides pass/fail from this marker on COM1.
        # sshd setup also lives in FirstLogonCommands, so scan every command.
        $flc = Get-LocalNode -Doc $xml -LocalName 'FirstLogonCommands'
        $markerText = if ($null -ne $flc) {
            ($flc.SelectNodes(".//*[local-name()='CommandLine']") | ForEach-Object { $_.InnerText }) -join ' '
        } else { '' }
        Assert ($markerText -match 'AUTOBOOT_OK') `
            'FirstLogonCommands writes the AUTOBOOT_OK marker'

        # Windows Server 2025 and newer show an interactive licensing-method
        # screen during unattended installs unless the answer file carries a
        # product key. Report it so a stalled boot test is easy to explain.
        # (XPath is explicit because /IMAGE/INDEX also sits in a <Key> element.)
        $keyNode = $xml.SelectSingleNode("//*[local-name()='UserData']/*[local-name()='ProductKey']/*[local-name()='Key']")
        if ($null -ne $keyNode -and $keyNode.InnerText) {
            Write-Host "  [PASS] Setup product key present (edition GVLK: $($keyNode.InnerText.Substring(0,5))...)" -ForegroundColor Green
        }
        else {
            Write-Host '  [WARN] No product key in the answer file. Windows Server 2025+ unattended installs stop at the licensing screen without one.' -ForegroundColor Yellow
        }

        # Informational OOBE checks (not hard failures).
        Write-Host '  [INFO] OOBE hands-off settings:' -ForegroundColor DarkGray
        foreach ($name in 'HideEULAPage', 'SkipMachineOOBE', 'SkipUserOOBE', 'HideOnlineAccountScreens') {
            $v = Get-LocalText -Doc $xml -LocalName $name
            Write-Host ("         {0,-26} = {1}" -f $name, $v) -ForegroundColor DarkGray
        }
    }

    Write-Host ''
    Write-Host '--- boot layout ---' -ForegroundColor Yellow
    $efiNoPrompt = Join-Path $root 'efi\microsoft\boot\efisys_noprompt.bin'
    $efisys      = Join-Path $root 'efi\microsoft\boot\efisys.bin'
    Assert ((Test-Path -LiteralPath $efiNoPrompt) -or (Test-Path -LiteralPath $efisys)) `
        'UEFI boot image present (efisys_noprompt.bin / efisys.bin)'

    $bootWim = Join-Path $root 'sources\boot.wim'
    Assert (Test-Path -LiteralPath $bootWim) 'sources\boot.wim present'

    $install = @(
        (Join-Path $root 'sources\install.wim'),
        (Join-Path $root 'sources\install.esd')
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    Assert ($null -ne $install) 'sources\install.wim or install.esd present'
}
finally {
    Dismount-DiskImage -ImagePath (Resolve-Path -LiteralPath $IsoPath).Path -ErrorAction SilentlyContinue | Out-Null
}

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host "RESULT: PASS - ISO is configured to autoboot to desktop." -ForegroundColor Green
    exit 0
}
else {
    Write-Host "RESULT: FAIL - $($failures.Count) problem(s) found:" -ForegroundColor Red
    foreach ($f in $failures) {
        Write-Host "  - $f" -ForegroundColor Red
    }
    exit 1
}
