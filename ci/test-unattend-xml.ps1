#Requires -Version 5.1
<#
.SYNOPSIS
    Validates the built-in autounattend.xml that mkiso.ps1 generates.

.DESCRIPTION
    New-AutounattendXml is extracted from mkiso.ps1 with the PowerShell AST, so
    this exercises the real shipped code. The generated document must be
    well-formed XML and must contain the settings the hands-off install and the
    boot test depend on:

      * AcceptEula / WillWipeDisk              (no prompts, disk 0 wiped)
      * /IMAGE/INDEX                            (the resolved edition)
      * AutoLogon Enabled                      (auto-logon to the desktop)
      * AdministratorPassword / AutoLogon Password both carry the supplied
        password, XML-escaped so real secrets survive (all editions)
      * FirstLogonCommands writing AUTOBOOT_OK  (the boot test's COM1 signal)

    No image, hypervisor or download required.

.EXAMPLE
    .\ci\test-unattend-xml.ps1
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

$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $MkIsoPath).Path, [ref]$tokens, [ref]$errors)
if ($errors.Count) {
    throw "Could not parse $MkIsoPath : $($errors[0].Message)"
}

$defs = $ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    ($n.Name -eq 'New-AutounattendXml' -or $n.Name -eq 'Get-SetupKeyForImage')
}, $true)
if (-not ($defs | Where-Object { $_.Name -eq 'New-AutounattendXml' })) {
    throw "Function 'New-AutounattendXml' not found in $MkIsoPath - the test is out of date."
}
if (-not ($defs | Where-Object { $_.Name -eq 'Get-SetupKeyForImage' })) {
    throw "Function 'Get-SetupKeyForImage' not found in $MkIsoPath - the test is out of date."
}
Invoke-Expression ($defs | ForEach-Object { $_.Extent.Text } | Out-String)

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

Write-Host '--- generating autounattend.xml for index 2 ---'
$xmlText = New-AutounattendXml -ImageIndex 2 -AdminPassword 'Passw0rd!'

$doc = $null
try {
    $doc = [xml]$xmlText
    Assert $true 'generated document is well-formed XML'
}
catch {
    Assert $false "generated document is well-formed XML ($($_.Exception.Message))"
}

if ($doc) {
    Assert ((Get-LocalText -Doc $doc -LocalName 'AcceptEula') -eq 'true') 'AcceptEula=true'
    Assert ((Get-LocalText -Doc $doc -LocalName 'WillWipeDisk') -eq 'true') 'WillWipeDisk=true'

    $indexNode = $doc.SelectSingleNode("//*[local-name()='MetaData']/*[local-name()='Value']")
    Assert ($null -ne $indexNode -and $indexNode.InnerText -eq '2') `
        "install index written as 2 (got: '$($indexNode.InnerText)')"

    $autoLogon = Get-LocalNode -Doc $doc -LocalName 'AutoLogon'
    $enabled = if ($autoLogon) { $autoLogon.SelectSingleNode("*[local-name()='Enabled']") } else { $null }
    Assert ($null -ne $enabled -and $enabled.InnerText -eq 'true') 'AutoLogon/Enabled=true'

    # The password must reach BOTH the Administrator account and the auto-logon
    # credentials, otherwise the install succeeds but nobody reaches a desktop.
    $adminPwNode = $doc.SelectSingleNode("//*[local-name()='AdministratorPassword']/*[local-name()='Value']")
    $autoPwNode  = $doc.SelectSingleNode("//*[local-name()='AutoLogon']/*[local-name()='Password']/*[local-name()='Value']")
    $usernameNode = if ($autoLogon) { $autoLogon.SelectSingleNode("*[local-name()='Username']") } else { $null }
    Assert ($null -ne $usernameNode -and $usernameNode.InnerText -eq 'Administrator') `
        'AutoLogon logs on as the built-in Administrator account'
    Assert ($null -ne $adminPwNode -and $adminPwNode.InnerText -eq 'Passw0rd!') `
        'AdministratorPassword/Value carries the supplied password'
    Assert ($null -ne $autoPwNode -and $autoPwNode.InnerText -eq 'Passw0rd!') `
        'AutoLogon/Password/Value carries the same password'

    # A real secret can contain XML metacharacters. It must be escaped on the
    # way in and decode back to the identical plaintext in both places.
    $special = 'P&ss<w0>rd"Q'
    $docSpecial = $null
    try {
        $docSpecial = [xml](New-AutounattendXml -ImageIndex 2 -AdminPassword $special)
        Assert $true 'special-character password produces well-formed XML'
    }
    catch {
        Assert $false "special-character password produces well-formed XML ($($_.Exception.Message))"
    }
    if ($docSpecial) {
        $specialAdmin = $docSpecial.SelectSingleNode("//*[local-name()='AdministratorPassword']/*[local-name()='Value']")
        $specialAuto  = $docSpecial.SelectSingleNode("//*[local-name()='AutoLogon']/*[local-name()='Password']/*[local-name()='Value']")
        Assert ($null -ne $specialAdmin -and $specialAdmin.InnerText -eq $special) `
            'AdministratorPassword preserves special characters'
        Assert ($null -ne $specialAuto -and $specialAuto.InnerText -eq $special) `
            'AutoLogon/Password preserves special characters'
    }

    $firstLogon = Get-LocalNode -Doc $doc -LocalName 'FirstLogonCommands'
    Assert ($null -ne $firstLogon) 'FirstLogonCommands present'

    # sshd setup also runs in FirstLogonCommands, so check all commands rather
    # than assuming the COM1 marker is the first one.
    $cmdText = ($firstLogon.SelectNodes(".//*[local-name()='CommandLine']") |
        ForEach-Object { $_.InnerText }) -join ' '
    Assert ($cmdText -like '*AUTOBOOT_OK*') 'FirstLogonCommands writes the AUTOBOOT_OK marker'
    Assert ($cmdText -like '*COM1*') 'marker is written to COM1 (the boot test serial port)'

    # A different index must flow through unchanged.
    $doc3 = [xml](New-AutounattendXml -ImageIndex 6 -AdminPassword 'x')
    $idx3 = $doc3.SelectSingleNode("//*[local-name()='MetaData']/*[local-name()='Value']")
    Assert ($idx3.InnerText -eq '6') 'install index follows the requested index'

    # Without a key the answer file keeps the keyless shape (for client/older
    # images): no ProductKey/Key element (the /IMAGE/INDEX MetaData has its own
    # <Key>, so the XPath is explicit), WillShowUI still present.
    $docNoKey = [xml](New-AutounattendXml -ImageIndex 2 -AdminPassword 'x')
    $pkKey = $docNoKey.SelectSingleNode("//*[local-name()='UserData']/*[local-name()='ProductKey']/*[local-name()='Key']")
    Assert ($null -eq $pkKey) 'no ProductKey/Key element when no product key is given'
    Assert ($null -ne (Get-LocalNode -Doc $docNoKey -LocalName 'WillShowUI')) 'WillShowUI still present without a key'

    # With a key the UserData/ProductKey/Key element carries it.
    $docKey = [xml](New-AutounattendXml -ImageIndex 2 -AdminPassword 'x' -ProductKey 'AAAAA-BBBBB-CCCCC-DDDDD-EEEEE')
    $keyNode = $docKey.SelectSingleNode("//*[local-name()='UserData']/*[local-name()='ProductKey']/*[local-name()='Key']")
    Assert ($null -ne $keyNode -and $keyNode.InnerText -eq 'AAAAA-BBBBB-CCCCC-DDDDD-EEEEE') `
        'product key is written to UserData/ProductKey/Key'
    $userData = Get-LocalNode -Doc $docKey -LocalName 'UserData'
    $pkParent = if ($keyNode) { $keyNode.ParentNode } else { $null }
    Assert ($null -ne $pkParent -and $pkParent.LocalName -eq 'ProductKey' -and $pkParent.ParentNode -eq $userData) `
        'Key sits inside UserData/ProductKey'
}

Write-Host '--- GVLK resolution (Get-SetupKeyForImage) ---'
& {
    $cases = @(
        @{ Name = 'Windows Server 2028 Standard (Desktop Experience)'; Key = 'TVRH6-WHNXV-R9WG3-9XRFY-MY832' },
        @{ Name = 'Windows Server 2025 Standard';                          Key = 'TVRH6-WHNXV-R9WG3-9XRFY-MY832' },
        @{ Name = 'Windows Server 2022 Standard';                          Key = 'VDYBN-27WPP-V4HQT-9VMD4-VMK7H' },
        @{ Name = 'Windows Server 2028 Datacenter (Desktop Experience)';  Key = 'D764K-2NDRG-47T6Q-P8T8W-YP6DF' },
        @{ Name = 'Windows Server 2022 Datacenter';                       Key = 'WX4NM-KYWYW-QJJR4-XV3QB-6VM33' },
        @{ Name = 'Windows Server 2028 Datacenter Azure Edition (Desktop Experience)'; Key = 'XGN3F-F394H-FD2MY-PP6FD-8MCRC' },
        @{ Name = 'Windows 11 Pro';                                       Key = 'W269N-WFGWX-YVC9B-4J6C9-T83GX' },
        @{ Name = 'Windows 11 Enterprise';                                Key = 'NPPR9-FWDCX-D2C8J-H872K-2YT43' },
        @{ Name = 'Windows 11 Education';                                  Key = 'NW6C2-QMPVW-D7KKK-3GKT6-VCFB2' },
        @{ Name = 'Something Unknown';                                    Key = $null }
    )
    foreach ($c in $cases) {
        $got = Get-SetupKeyForImage -ImageName $c.Name
        $label = if ($c.Key) { $c.Key.Substring(0, 5) } else { '(none)' }
        $gotLabel = if ($got) { $got.Substring(0, 5) } else { '(none)' }
        Assert ($got -eq $c.Key) "GVLK for '$($c.Name)' -> $label (got: $gotLabel)"
    }
}

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host 'RESULT: PASS - autounattend.xml generation behaves correctly.' -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: FAIL - $($failures.Count) problem(s):" -ForegroundColor Red
foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
exit 1
