<#
.SYNOPSIS
    Zero-Admin user-level autostart and lifecycle manager for the AppSplit dual-NIC TrafficWidget.
.DESCRIPTION
    Manages the per-user Startup shortcut (AppSplit-TrafficWidget.lnk), optional Desktop shortcut,
    and TrafficWidget.App.exe process without Administrator privileges or UAC.
    Compatible with both PowerShell 7 (pwsh) and Windows PowerShell 5.1 (powershell.exe).
#>
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Remove', 'Start', 'Stop', 'Status')]
    [string]$Action = 'Status',
    [switch]$IncludeDesktopShortcut
)

$ErrorActionPreference = 'Stop'

function Get-TrafficWidgetPaths {
    $root = $PSScriptRoot
    $distExe = Join-Path $root 'dist\TrafficWidget.App.exe'
    $startupDir = [Environment]::GetFolderPath('Startup')
    if ([string]::IsNullOrWhiteSpace($startupDir)) {
        $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    }
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($desktopDir)) {
        $desktopDir = Join-Path $env:USERPROFILE 'Desktop'
    }

    # Pure-ASCII construction of Chinese desktop shortcut name: 双网卡流量悬浮窗.lnk
    $desktopShortcutName = (-join [char[]]@(0x53CC, 0x7F51, 0x5361, 0x6D41, 0x91CF, 0x60AC, 0x6D6E, 0x7A97)) + '.lnk'

    return [pscustomobject]@{
        Root            = $root
        AppExe          = $distExe
        StartupDir      = $startupDir
        StartupShortcut = Join-Path $startupDir 'AppSplit-TrafficWidget.lnk'
        DesktopDir      = $desktopDir
        DesktopShortcut = Join-Path $desktopDir $desktopShortcutName
    }
}

function Set-FileMediumIntegrity {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $out = & icacls.exe $Path /setintegritylevel Medium 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw ("Failed to set Medium integrity level on '" + $Path + "': " + ($out -join ' '))
        }
    }
}

function New-WidgetShortcut {
    param(
        [Parameter(Mandatory = $true)][string]$ShortcutPath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [string]$Description = ''
    )
    $parentDir = [System.IO.Path]::GetDirectoryName($ShortcutPath)
    if ($parentDir -and !(Test-Path -LiteralPath $parentDir -PathType Container)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    $shell = New-Object -ComObject WScript.Shell
    try {
        $shortcut = $shell.CreateShortcut($ShortcutPath)
        $shortcut.TargetPath = $TargetPath
        $shortcut.Arguments = ''
        $shortcut.WorkingDirectory = $WorkingDirectory
        $shortcut.Description = $Description
        $shortcut.WindowStyle = 1
        $shortcut.Save()
    } finally {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }

    Set-FileMediumIntegrity -Path $ShortcutPath
}

function Get-RunningWidgetProcesses {
    return @(Get-Process -Name 'TrafficWidget.App' -ErrorAction SilentlyContinue)
}

$paths = Get-TrafficWidgetPaths

switch ($Action) {
    'Install' {
        if (!(Test-Path -LiteralPath $paths.AppExe -PathType Leaf)) {
            throw ("TrafficWidget executable not found: " + $paths.AppExe + ". Run Build-TrafficWidget.ps1 first.")
        }

        Set-FileMediumIntegrity -Path $paths.AppExe
        New-WidgetShortcut `
            -ShortcutPath $paths.StartupShortcut `
            -TargetPath $paths.AppExe `
            -WorkingDirectory $paths.Root `
            -Description 'AppSplit Dual-NIC Traffic Floating Widget (user-level autostart)'

        Write-Output ("Startup shortcut installed: " + $paths.StartupShortcut)

        if ($IncludeDesktopShortcut) {
            New-WidgetShortcut `
                -ShortcutPath $paths.DesktopShortcut `
                -TargetPath $paths.AppExe `
                -WorkingDirectory $paths.Root `
                -Description 'AppSplit Dual-NIC Traffic Floating Widget'
            Write-Output ("Desktop shortcut installed: " + $paths.DesktopShortcut)
        }
    }

    'Start' {
        if (!(Test-Path -LiteralPath $paths.AppExe -PathType Leaf)) {
            throw ("TrafficWidget executable not found: " + $paths.AppExe)
        }

        $running = Get-RunningWidgetProcesses
        if ($running.Count -gt 0) {
            Write-Output ("TrafficWidget.App is already running (PID=" + (($running | ForEach-Object { $_.Id }) -join ',') + ").")
        } else {
            Set-FileMediumIntegrity -Path $paths.AppExe
            $proc = Start-Process -FilePath $paths.AppExe -WorkingDirectory $paths.Root -PassThru
            Start-Sleep -Milliseconds 600
            $alive = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
            if ($null -eq $alive) {
                throw ("TrafficWidget.App exited prematurely after launch (PID=" + $proc.Id + ").")
            }
            Write-Output ("TrafficWidget.App started (PID=" + $proc.Id + ").")
        }
    }

    'Stop' {
        $running = Get-RunningWidgetProcesses
        if ($running.Count -eq 0) {
            Write-Output 'TrafficWidget.App is not running.'
        } else {
            foreach ($p in $running) {
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            }
            Write-Output ("Stopped TrafficWidget.App (PID=" + (($running | ForEach-Object { $_.Id }) -join ',') + ").")
        }
    }

    'Remove' {
        $running = Get-RunningWidgetProcesses
        foreach ($p in $running) {
            Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $paths.StartupShortcut -PathType Leaf) {
            Remove-Item -LiteralPath $paths.StartupShortcut -Force
            Write-Output ("Removed startup shortcut: " + $paths.StartupShortcut)
        }
        if (Test-Path -LiteralPath $paths.DesktopShortcut -PathType Leaf) {
            Remove-Item -LiteralPath $paths.DesktopShortcut -Force
            Write-Output ("Removed desktop shortcut: " + $paths.DesktopShortcut)
        }
        Write-Output 'TrafficWidget autostart removed.'
    }

    'Status' {
        $running = Get-RunningWidgetProcesses
        $pids = if ($running.Count -gt 0) { ($running | ForEach-Object { $_.Id }) -join ',' } else { 'none' }
        $startupPresent = Test-Path -LiteralPath $paths.StartupShortcut -PathType Leaf
        $desktopPresent = Test-Path -LiteralPath $paths.DesktopShortcut -PathType Leaf
        $exePresent = Test-Path -LiteralPath $paths.AppExe -PathType Leaf

        Write-Output '=== Configure-TrafficWidget: Status ==='
        Write-Output ("Running         : " + ($running.Count -gt 0))
        Write-Output ("Pid             : " + $pids)
        Write-Output ("ExecutableReady : " + $exePresent + " (" + $paths.AppExe + ")")
        Write-Output ("StartupShortcut : " + $(if ($startupPresent) { "installed (" + $paths.StartupShortcut + ")" } else { "not installed" }))
        Write-Output ("DesktopShortcut : " + $(if ($desktopPresent) { "installed (" + $paths.DesktopShortcut + ")" } else { "not installed" }))
    }
}
