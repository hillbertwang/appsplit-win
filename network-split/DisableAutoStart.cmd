@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Configure-AutoStart.ps1" -Remove
if errorlevel 1 pause
