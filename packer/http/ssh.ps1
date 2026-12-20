#Runs as SYSTEM during the specialize pass via A:\ssh.cmd (see autounattend.xml).
# Installs and configures OpenSSH Server so HashiCorp Packer's SSH communicator
# can connect. Avoids WinRM's Negotiate/Basic auth entirely.
$ErrorActionPreference = 'Continue'

# OpenSSH Server capability (offline component is present in Windows images).
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue
if ($cap -and $cap.State -ne 'Installed') {
    Add-WindowsCapability -Online -Name $cap.Name | Out-Null
}
Set-Service sshd -StartupType Automatic -ErrorAction SilentlyContinue
Start-Service sshd -ErrorAction SilentlyContinue

# Allow password auth for Packer (it uses ssh_password).
$sshdConfig = "$env:ProgramData\ssh\sshd_config"
if (Test-Path $sshdConfig) {
    $lines = Get-Content $sshdConfig
    $lines = $lines -replace '^#?\s*PasswordAuthentication\s+.*', 'PasswordAuthentication yes'
    $lines = $lines -replace '^#?\s*PubkeyAuthentication\s+.*', 'PubkeyAuthentication yes'
    Set-Content -LiteralPath $sshdConfig -Value $lines -Encoding ASCII
}

# Firewall + default shell for the Packer file/powershell provisioners.
netsh advfirewall firewall add rule name=OpenSSH22 dir=in action=allow protocol=TCP localport=22
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell `
    -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -PropertyType String -Force | Out-Null

Restart-Service sshd -ErrorAction SilentlyContinue
Write-Host 'winuup OpenSSH Server setup complete'
Get-Service sshd | Select-Object Name, Status, StartType
