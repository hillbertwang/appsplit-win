@echo off
setlocal
set "ROOT=%~dp0"
set "APP_EXE=%ROOT%dist\TrafficWidget.App.exe"
if not exist "%APP_EXE%" (
    where pwsh >nul 2>nul
    if %errorlevel%==0 (
        pwsh -NoProfile -ExecutionPolicy Bypass -File "%ROOT%Build-TrafficWidget.ps1" -SkipTests
    ) else (
        powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%Build-TrafficWidget.ps1" -SkipTests
    )
    if errorlevel 1 (
        echo Failed to build TrafficWidget.App.
        pause
        exit /b 1
    )
)
start "" /D "%ROOT%" "%APP_EXE%"
exit /b 0
