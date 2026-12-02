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
    $n.Name -eq 'New-AutounattendXml'
}, $true)
if (-not $defs) {
    throw "Function 'New-AutounattendXml' not found in $MkIsoPath - the test is out of date."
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

    $firstLogon = Get-LocalNode -Doc $doc -LocalName 'FirstLogonCommands'
    Assert ($null -ne $firstLogon) 'FirstLogonCommands present'

    $cmd = $firstLogon.SelectSingleNode(".//*[local-name()='CommandLine']")
    $cmdText = if ($cmd) { $cmd.InnerText } else { '' }
    Assert ($cmdText -like '*AUTOBOOT_OK*') "FirstLogonCommands writes the AUTOBOOT_OK marker (got: '$cmdText')"
    Assert ($cmdText -like '*COM1*') 'marker is written to COM1 (the boot test serial port)'

    # A different index must flow through unchanged.
    $doc3 = [xml](New-AutounattendXml -ImageIndex 6 -AdminPassword 'x')
    $idx3 = $doc3.SelectSingleNode("//*[local-name()='MetaData']/*[local-name()='Value']")
    Assert ($idx3.InnerText -eq '6') 'install index follows the requested index'
}

Write-Host ''
if ($failures.Count -eq 0) {
    Write-Host 'RESULT: PASS - autounattend.xml generation behaves correctly.' -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: FAIL - $($failures.Count) problem(s):" -ForegroundColor Red
foreach ($f in $failures) { Write-Host "  - $f" -ForegroundColor Red }
exit 1
