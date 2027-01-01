@echo off
chcp 65001 >nul
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0Download-ViaCable.ps1" -Interactive %*
echo.
pause
