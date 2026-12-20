#Runs as SYSTEM during the specialize pass via A:\winrm.cmd (see autounattend.xml).
$ErrorActionPreference = 'Continue'

Enable-PSRemoting -Force -SkipNetworkProfileCheck
winrm quickconfig -q

# WinRM only advertised "Negotiate" by default, which made go-winrm's
# Basic-only client fail with "401 - invalid content type". Enable Basic and
# unencrypted HTTP (QEMU user-net port forward, isolated build VM).
winrm set winrm/config/service/auth '@{Basic="true"}'
winrm set winrm/config/service '@{AllowUnencrypted="true"}'
winrm set winrm/config/client/auth '@{Basic="true"}'
Set-Item WSMan:\localhost\Service\AllowUnencrypted -Value true
winrm set winrm/config/winrs '@{MaxMemoryPerShellMB="1024"}'
netsh advfirewall firewall add rule name=WinRM5985 dir=in action=allow protocol=TCP localport=5985
reg add 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' /v LocalAccountTokenFilterPolicy /t REG_DWORD /d 1 /f
sc config WinRM start= auto

Write-Host 'winuup WinRM setup complete'
winrm get winrm/config/service/auth
