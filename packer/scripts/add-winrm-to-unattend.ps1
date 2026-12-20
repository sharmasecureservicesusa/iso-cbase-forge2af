#Requires -Version 5.1
<#
.SYNOPSIS
    Injects WinRM-enabling specialize commands into an existing
    autounattend.xml (the one extracted from the source ISO).

.DESCRIPTION
    The result is written back into a rebuilt copy of the source ISO, so
    Windows Setup uses exactly one answer file and there is no ambiguity
    about removable-media / config-drive precedence.

    Each RunSynchronousCommand runs as SYSTEM during the specialize pass,
    before Packer's WinRM communicator starts polling. Paths are deliberately
    simple cmd.exe commands with no nested quoting or external script deps.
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
$wcmNs = 'http://schemas.microsoft.com/WMIConfig/2002/State'
$nsm = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
$nsm.AddNamespace('u', $ns)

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
$deploy.SetAttribute('xmlns:wcm', $wcmNs)
$runner = $doc.CreateElement('RunSynchronous', $ns)

$commands = @(
    'powershell -NoProfile -Command Enable-PSRemoting -Force -SkipNetworkProfileCheck',
    'cmd /c winrm quickconfig -q',
    'cmd /c winrm set winrm/config/service/auth @{Basic="true"}',
    'cmd /c winrm set winrm/config/service @{AllowUnencrypted="true"}',
    'cmd /c winrm set winrm/config/winrs @{MaxMemoryPerShellMB="1024"}',
    'cmd /c netsh advfirewall firewall add rule name=WinRM5985 dir=in action=allow protocol=TCP localport=5985',
    'cmd /c sc config WinRM start= auto'
)

for ($i = 0; $i -lt $commands.Count; $i++) {
    $sync = $doc.CreateElement('RunSynchronousCommand', $ns)
    $act = $doc.CreateAttribute('wcm', 'action', $wcmNs)
    $act.Value = 'add'
    $sync.Attributes.Append($act) | Out-Null
    foreach ($pair in @(
        @('Order', ($i + 1).ToString()),
        @('Path', $commands[$i]),
        @('Description', "Enable WinRM for Packer provisioning ($($i + 1))"),
        @('WillReboot', 'Never')
    )) {
        $el = $doc.CreateElement($pair[0], $ns)
        $el.InnerText = $pair[1]
        $sync.AppendChild($el) | Out-Null
    }
    $runner.AppendChild($sync) | Out-Null
}
$deploy.AppendChild($runner) | Out-Null
$specialize.AppendChild($deploy) | Out-Null

$settings = New-Object System.Xml.XmlWriterSettings
$settings.Encoding = New-Object System.Text.UTF8Encoding($false)
$settings.Indent = $false
$w = [System.Xml.XmlWriter]::Create($OutputPath, $settings)
try { $doc.Save($w) } finally { $w.Dispose() }

$check = New-Object System.Xml.XmlDocument
$check.Load($OutputPath)
$count = $check.SelectNodes('//u:RunSynchronousCommand', $nsm).Count
if ($count -ne $commands.Count) { throw "expected $($commands.Count) specialize commands, got $count" }
Write-Host "Wrote $OutputPath with $count WinRM specialize commands."
