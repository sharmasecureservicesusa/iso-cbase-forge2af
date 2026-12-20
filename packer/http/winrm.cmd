@echo off
rem Runs as SYSTEM during specialize; invoked by autounattend.xml RunSynchronous.
powershell -NoProfile -ExecutionPolicy Bypass -File A:\winrm.ps1 > C:\Windows\Temp\winuup-winrm.log 2>&1
