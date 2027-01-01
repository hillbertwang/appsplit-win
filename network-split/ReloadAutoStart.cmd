@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Configure-AutoStart.ps1" -ReloadCurrent
if errorlevel 1 pause
