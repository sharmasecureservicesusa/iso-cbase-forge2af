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

# --- specialize pass: enable WinRM as SYSTEM before first logon -------------
# FirstLogonCommands only fire at the interactive first logon of the autologon
# user, which is too late (and can be skipped) for Packer's WinRM wait. Setup
# runs the specialize pass synchronously with SYSTEM privileges, so a WinRM
# listener is up before Packer starts polling.
# A long command with nested quotes/@{} is fragile in RunSynchronous/Path.
# Keep Path trivial and put the real logic in a .cmd on the same floppy.
$winrmCmd = 'cmd /c A:\winrm.cmd'

$specialize = $doc.SelectSingleNode("//u:settings[@pass='specialize']", $nsm)
if (-not $specialize) {
    $specialize = $doc.CreateElement('settings', $ns)
    $specialize.SetAttribute('pass', 'specialize')
    $doc.DocumentElement.AppendChild($specialize) | Out-Null
}
$deploy = $doc.CreateElement('component', $ns)
foreach ($a in @(
    @('name', 'Microsoft-Windows-Deployment'),
    @('processorArchitecture', 'amd64'),
    @('publicKeyToken', '31bf3856ad364e35'),
    @('language', 'neutral'),
    @('versionScope', 'nonSxS')
)) { $deploy.SetAttribute($a[0], $a[1]) }
$deploy.SetAttribute('xmlns:wcm', 'http://schemas.microsoft.com/WMIConfig/2002/State')
$runner = $doc.CreateElement('RunSynchronous', $ns)
$sync = $doc.CreateElement('RunSynchronousCommand', $ns)
$act = $doc.CreateAttribute('wcm', 'action', 'http://schemas.microsoft.com/WMIConfig/2002/State')
$act.Value = 'add'
$sync.Attributes.Append($act) | Out-Null
foreach ($pair in @(
    @('Order', '1'),
    @('Path', $winrmCmd),
    @('Description', 'Enable WinRM for Packer provisioning'),
    @('WillReboot', 'Never')
)) {
    $el = $doc.CreateElement($pair[0], $ns)
    $el.InnerText = $pair[1]
    $sync.AppendChild($el) | Out-Null
}
$runner.AppendChild($sync) | Out-Null
$deploy.AppendChild($runner) | Out-Null
$specialize.AppendChild($deploy) | Out-Null

$settings = New-Object System.Xml.XmlWriterSettings
$settings.Encoding = New-Object System.Text.UTF8Encoding($false)
$settings.Indent = $false
$w = [System.Xml.XmlWriter]::Create($OutputPath, $settings)
try { $doc.Save($w) } finally { $w.Dispose() }

# Re-parse to prove the injected command did not break the document.
$check = New-Object System.Xml.XmlDocument
$check.Load($OutputPath)
if (-not $check.SelectSingleNode('//u:RunSynchronousCommand', $nsm)) { throw 'output lost the WinRM RunSynchronousCommand' }
Write-Host "Wrote $OutputPath with a WinRM specialize command (cmd /c A:\winrm.cmd)."
