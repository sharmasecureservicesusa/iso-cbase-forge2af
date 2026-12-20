@echo off
rem Runs as SYSTEM during specialize; invoked by autounattend.xml RunSynchronous.
powershell -NoProfile -ExecutionPolicy Bypass -File A:\ssh.ps1 > C:\Windows\Temp\winuup-ssh.log 2>&1
