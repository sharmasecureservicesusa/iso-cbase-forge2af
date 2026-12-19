#Requires -Version 5.1
<#
.SYNOPSIS
    Injects a WinRM-enabling FirstLogonCommand into an existing
    autounattend.xml (the one extracted from the source ISO).

.DESCRIPTION
    Packer's WinRM communicator needs a listener inside the guest, but the
    ISO's answer file only auto-logs on and writes a COM1 marker. Windows Setup
    prefers \autounattend.xml on removable media, so we take the exact original
    document and add one synchronous command - preserving /IMAGE/INDEX, the
    ProductKey, the AdministratorPassword and AutoLogon verbatim.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InputPath,
    [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$doc = New-Object System.Xml.XmlDocument
$doc.PreserveWhitespace = $true
$doc.Load($InputPath)

$ns = 'urn:schemas-microsoft-com:unattend'
$nsm = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
$nsm.AddNamespace('u', $ns)

$flc = $doc.SelectSingleNode('//u:FirstLogonCommands', $nsm)
if (-not $flc) { throw 'No FirstLogonCommands element in the source autounattend.xml' }

# Highest order so it runs after any existing commands.
$maxOrder = 0
foreach ($n in $flc.SelectNodes('u:SynchronousCommand/u:Order', $nsm)) {
    $v = 0
    if ([int]::TryParse($n.InnerText, [ref]$v) -and $v -gt $maxOrder) { $maxOrder = $v }
}

$cmd = $doc.CreateElement('SynchronousCommand', $ns)
# Use the wcm prefix (SetAttribute with a namespace URI generates a random
# prefix like p5, which Windows Setup does not recognise for wcm:action).
$act = $doc.CreateAttribute('wcm', 'action', 'http://schemas.microsoft.com/WMIConfig/2002/State')
$act.Value = 'add'
$cmd.Attributes.Append($act) | Out-Null
foreach ($pair in @(
    @('Order', ($maxOrder + 1).ToString()),
    @('Description', 'Enable WinRM for Packer provisioning'),
    @('CommandLine', 'powershell -NoProfile -ExecutionPolicy Bypass -Command "Enable-PSRemoting -Force -SkipNetworkProfileCheck; winrm quickconfig -q; winrm set winrm/config/service/auth ''@{Basic=`"true`"}''; winrm set winrm/config/service ''@{AllowUnencrypted=`"true`"}''; winrm set winrm/config/winrs ''@{MaxMemoryPerShellMB=`"1024`"}''; Set-Item WSMan:\localhost\Service\AllowUnencrypted -Value true; New-NetFirewallRule -Name WinRM5985 -DisplayName WinRM5985 -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 5985 -ErrorAction SilentlyContinue; Set-Service WinRM -StartupType Automatic; Restart-Service WinRM"'),
    @('RequiresUserInput', 'false')
)) {
    $el = $doc.CreateElement($pair[0], $ns)
    $el.InnerText = $pair[1]
    $cmd.AppendChild($el) | Out-Null
}
$flc.AppendChild($cmd) | Out-Null

$settings = New-Object System.Xml.XmlWriterSettings
$settings.Encoding = New-Object System.Text.UTF8Encoding($false)
$settings.Indent = $false
$w = [System.Xml.XmlWriter]::Create($OutputPath, $settings)
try { $doc.Save($w) } finally { $w.Dispose() }

# Re-parse to prove the injected command did not break the document.
$check = New-Object System.Xml.XmlDocument
$check.Load($OutputPath)
if (-not $check.SelectSingleNode('//u:FirstLogonCommands', $nsm)) { throw 'output lost FirstLogonCommands' }
Write-Host "Wrote $OutputPath with a WinRM FirstLogonCommand (order $($maxOrder + 1))."
