<#
.SYNOPSIS
    Zero-Admin user-level lifecycle manager for the AppSplit 100 MB Wi-Fi traffic guard.
.DESCRIPTION
    Manages the per-user Startup shortcut, optional Desktop viewer shortcut, and background
    WifiTrafficGuard.ps1 process without requiring Administrator privileges or triggering UAC.
    Compatible with both PowerShell 7 (pwsh) and Windows PowerShell 5.1.
.PARAMETER Action
    Install : Creates Startup shortcut (and Desktop shortcut when -IncludeDesktopShortcut is set)
              with Medium integrity level so Windows does not display Zone 3 prompts.
    Start   : Launches Start-WifiTrafficGuard.vbs via wscript.exe (idempotent if lock is held).
    Stop    : Stops only a running WifiTrafficGuard.ps1 process verified via PID in state\wifi-guard-status.json.
    Remove  : Stops the guard (if running) and removes the Startup shortcut (and Desktop shortcut if present).
    Status  : Read-only check of lock, verified PID, status file, and shortcut presence.
.PARAMETER IncludeDesktopShortcut
    When used with -Action Install, also creates the Desktop shortcut for WifiTraffic.cmd.
#>
[CmdletBinding()]
param(
    [ValidateSet('Install', 'Remove', 'Start', 'Stop', 'Status')]
    [string]$Action = 'Status',
    [switch]$IncludeDesktopShortcut
)

$ErrorActionPreference = 'Stop'

function Get-WifiGuardPaths {
    $root = $PSScriptRoot
    $stateDir = Join-Path $root 'state'
    $startupDir = [Environment]::GetFolderPath('Startup')
    if ([string]::IsNullOrWhiteSpace($startupDir)) {
        $startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    }
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($desktopDir)) {
        $desktopDir = Join-Path $env:USERPROFILE 'Desktop'
    }
    # Pure-ASCII construction of the Chinese desktop shortcut name (U+70ED..U+63A7 + '.lnk')
    # so Windows PowerShell 5.1 and PowerShell 7 resolve the identical filename regardless of BOM.
    $desktopShortcutName = (-join [char[]]@(0x70ED, 0x70B9, 0x6D41, 0x91CF, 0x76D1, 0x63A7)) + '.lnk'

    return [pscustomobject]@{
        Root            = $root
        StateDir        = $stateDir
        LockPath        = Join-Path $stateDir 'wifi-guard.lock'
        StatusPath      = Join-Path $stateDir 'wifi-guard-status.json'
        VbsLauncher     = Join-Path $root 'Start-WifiTrafficGuard.vbs'
        GuardScript     = Join-Path $root 'WifiTrafficGuard.ps1'
        ViewerCmd       = Join-Path $root 'WifiTraffic.cmd'
        WscriptPath     = Join-Path $env:SystemRoot 'System32\wscript.exe'
        StartupDir      = $startupDir
        StartupShortcut = Join-Path $startupDir 'AppSplit-WifiGuard.lnk'
        DesktopDir      = $desktopDir
        DesktopShortcut = Join-Path $desktopDir $desktopShortcutName
    }
}

function Get-ObjectPropertyValue {
    param(
        [object]$InputObject,
        [string[]]$Names
    )
    if ($null -eq $InputObject) { return $null }
    foreach ($name in $Names) {
        $prop = $InputObject.PSObject.Properties[$name]
        if ($null -ne $prop -and $null -ne $prop.Value) {
            return $prop.Value
        }
    }
    return $null
}

function Test-WifiGuardLockHeld {
    param([string]$LockPath)
    if (!(Test-Path -LiteralPath $LockPath -PathType Leaf)) {
        return $false
    }
    $stream = $null
    try {
        $stream = [System.IO.File]::Open(
            $LockPath,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None
        )
        return $false
    } catch [System.IO.IOException] {
        return $true
    } finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
}

function Get-WifiGuardStatusData {
    param([string]$StatusPath)
    if (!(Test-Path -LiteralPath $StatusPath -PathType Leaf)) {
        return $null
    }
    try {
        $raw = Get-Content -LiteralPath $StatusPath -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        return $null
    }
}

function Get-VerifiedWifiGuardProcess {
    param([object]$StatusData)
    $rawPid = Get-ObjectPropertyValue -InputObject $StatusData -Names @('pid', 'processId')
    if ($null -eq $rawPid) { return $null }

    $targetPid = 0
    if (![int]::TryParse([string]$rawPid, [ref]$targetPid) -or $targetPid -le 0) {
        return $null
    }

    $proc = Get-CimInstance -ClassName Win32_Process -Filter ("ProcessId = " + $targetPid) -ErrorAction SilentlyContinue
    if ($null -eq $proc) { return $null }

    $name = [string]$proc.Name
    $cmdLine = [string]$proc.CommandLine
    $isPowerShell = ($name -ieq 'pwsh.exe' -or $name -ieq 'powershell.exe')
    $isWifiGuard = (![string]::IsNullOrWhiteSpace($cmdLine)) -and ($cmdLine -like '*WifiTrafficGuard.ps1*')
    if (!$isPowerShell -or !$isWifiGuard) {
        return $null
    }

    return [pscustomobject]@{
        Pid          = [int]$proc.ProcessId
        Name         = $name
        CommandLine  = $cmdLine
        CreationDate = $proc.CreationDate
    }
}

function Set-FileMediumIntegrity {
    param([Parameter(Mandatory = $true)][string]$Path)
    $icaclsOutput = & icacls.exe $Path /setintegritylevel Medium 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("Failed to set Medium integrity level on '" + $Path + "': " + ($icaclsOutput -join ' '))
    }
}

function New-GuardShortcut {
    param(
        [Parameter(Mandatory = $true)][string]$ShortcutPath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [string]$Arguments = '',
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [string]$Description = '',
        [int]$WindowStyle = 1
    )
    $parentDir = [System.IO.Path]::GetDirectoryName($ShortcutPath)
    if ($parentDir -and !(Test-Path -LiteralPath $parentDir -PathType Container)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    $shell = New-Object -ComObject WScript.Shell
    try {
        $shortcut = $shell.CreateShortcut($ShortcutPath)
        $shortcut.TargetPath = $TargetPath
        $shortcut.Arguments = $Arguments
        $shortcut.WorkingDirectory = $WorkingDirectory
        $shortcut.Description = $Description
        $shortcut.WindowStyle = $WindowStyle
        $shortcut.Save()
    } finally {
        [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }

    Set-FileMediumIntegrity -Path $ShortcutPath
}

function Invoke-WifiGuardStop {
    param([pscustomobject]$Paths)
    $statusData = Get-WifiGuardStatusData -StatusPath $Paths.StatusPath
    $verifiedProc = Get-VerifiedWifiGuardProcess -StatusData $statusData

    if ($null -ne $verifiedProc) {
        Stop-Process -Id $verifiedProc.Pid -Force -ErrorAction Stop
        $deadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $deadline) {
            $stillAlive = Get-Process -Id $verifiedProc.Pid -ErrorAction SilentlyContinue
            $lockHeld = Test-WifiGuardLockHeld -LockPath $Paths.LockPath
            if ($null -eq $stillAlive -and !$lockHeld) {
                break
            }
            Start-Sleep -Milliseconds 200
        }
        return [pscustomobject]@{
            Action   = 'Stop'
            Stopped  = $true
            Pid      = $verifiedProc.Pid
            LockHeld = (Test-WifiGuardLockHeld -LockPath $Paths.LockPath)
            Message  = ("Stopped verified WifiTrafficGuard.ps1 process (PID=" + $verifiedProc.Pid + ").")
        }
    }

    $lockHeldAfter = Test-WifiGuardLockHeld -LockPath $Paths.LockPath
    if ($lockHeldAfter) {
        Write-Warning 'wifi-guard.lock is currently held, but no verified WifiTrafficGuard.ps1 PID matched state\wifi-guard-status.json; no process was terminated.'
        return [pscustomobject]@{
            Action   = 'Stop'
            Stopped  = $false
            Pid      = $null
            LockHeld = $true
            Message  = 'Lock is held but PID could not be verified from state\wifi-guard-status.json.'
        }
    }

    return [pscustomobject]@{
        Action   = 'Stop'
        Stopped  = $false
        Pid      = $null
        LockHeld = $false
        Message  = 'WifiTrafficGuard is not running.'
    }
}

$paths = Get-WifiGuardPaths

switch ($Action) {
    'Install' {
        if (!(Test-Path -LiteralPath $paths.VbsLauncher -PathType Leaf)) {
            throw ("Required launcher not found: " + $paths.VbsLauncher)
        }
        $vbsArgs = '//B //NoLogo "' + $paths.VbsLauncher + '"'
        $startupShortcutParams = @{
            ShortcutPath     = $paths.StartupShortcut
            TargetPath       = $paths.WscriptPath
            Arguments        = $vbsArgs
            WorkingDirectory = $paths.Root
            Description      = 'AppSplit 100 MB Wi-Fi traffic guard (user-level autostart)'
            WindowStyle      = 1
        }
        New-GuardShortcut @startupShortcutParams

        $installedDesktop = $null
        if ($IncludeDesktopShortcut) {
            if (!(Test-Path -LiteralPath $paths.ViewerCmd -PathType Leaf)) {
                throw ("Required viewer script not found: " + $paths.ViewerCmd)
            }
            $desktopShortcutParams = @{
                ShortcutPath     = $paths.DesktopShortcut
                TargetPath       = $paths.ViewerCmd
                Arguments        = ''
                WorkingDirectory = $paths.Root
                Description      = 'AppSplit Wi-Fi traffic monitor viewer'
                WindowStyle      = 1
            }
            New-GuardShortcut @desktopShortcutParams
            $installedDesktop = $paths.DesktopShortcut
        }

        Write-Output '=== Configure-WifiGuard: Install ==='
        Write-Output ('StartupShortcut : ' + $paths.StartupShortcut + ' (Medium IL)')
        if ($installedDesktop) {
            Write-Output ('DesktopShortcut : ' + $installedDesktop + ' (Medium IL)')
        } else {
            Write-Output 'DesktopShortcut : (not requested; pass -IncludeDesktopShortcut to create)'
        }
        Write-Output 'Note            : Autostart shortcut installed. Run -Action Start to launch immediately.'
    }

    'Start' {
        if (!(Test-Path -LiteralPath $paths.VbsLauncher -PathType Leaf)) {
            throw ("Required launcher not found: " + $paths.VbsLauncher)
        }
        $lockHeld = Test-WifiGuardLockHeld -LockPath $paths.LockPath
        $statusData = Get-WifiGuardStatusData -StatusPath $paths.StatusPath
        $verifiedProc = Get-VerifiedWifiGuardProcess -StatusData $statusData

        if ($lockHeld -or $null -ne $verifiedProc) {
            $pidText = if ($null -ne $verifiedProc) { [string]$verifiedProc.Pid } else { '<lock-held>' }
            Write-Output '=== Configure-WifiGuard: Start ==='
            Write-Output ('State : already_running (PID=' + $pidText + ')')
            return
        }

        $vbsArgs = '//B //NoLogo "' + $paths.VbsLauncher + '"'
        $null = Start-Process -FilePath $paths.WscriptPath -ArgumentList $vbsArgs -WorkingDirectory $paths.Root -PassThru

        $deadline = (Get-Date).AddSeconds(5)
        $startedLock = $false
        $startedProc = $null
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 250
            $startedLock = Test-WifiGuardLockHeld -LockPath $paths.LockPath
            $latestStatus = Get-WifiGuardStatusData -StatusPath $paths.StatusPath
            $startedProc = Get-VerifiedWifiGuardProcess -StatusData $latestStatus
            if ($startedLock -or $null -ne $startedProc) {
                break
            }
        }

        Write-Output '=== Configure-WifiGuard: Start ==='
        if ($startedLock -or $null -ne $startedProc) {
            $pidText = if ($null -ne $startedProc) { [string]$startedProc.Pid } else { '<initializing>' }
            Write-Output ('State : started (PID=' + $pidText + ', LockHeld=' + $startedLock + ')')
        } else {
            Write-Output 'State : launched (waiting for guard lock/status initialization)'
        }
    }

    'Stop' {
        $stopResult = Invoke-WifiGuardStop -Paths $paths
        Write-Output '=== Configure-WifiGuard: Stop ==='
        Write-Output ('Stopped  : ' + $stopResult.Stopped)
        Write-Output ('LockHeld : ' + $stopResult.LockHeld)
        Write-Output ('Detail   : ' + $stopResult.Message)
    }

    'Remove' {
        $stopResult = Invoke-WifiGuardStop -Paths $paths
        $removedStartup = $false
        $removedDesktop = $false

        if (Test-Path -LiteralPath $paths.StartupShortcut -PathType Leaf) {
            Remove-Item -LiteralPath $paths.StartupShortcut -Force
            $removedStartup = $true
        }
        if (Test-Path -LiteralPath $paths.DesktopShortcut -PathType Leaf) {
            Remove-Item -LiteralPath $paths.DesktopShortcut -Force
            $removedDesktop = $true
        }

        Write-Output '=== Configure-WifiGuard: Remove ==='
        Write-Output ('GuardStopped           : ' + $stopResult.Stopped + ' (' + $stopResult.Message + ')')
        Write-Output ('StartupShortcutRemoved : ' + $removedStartup + ' (' + $paths.StartupShortcut + ')')
        Write-Output ('DesktopShortcutRemoved : ' + $removedDesktop + ' (' + $paths.DesktopShortcut + ')')
    }

    'Status' {
        $lockExists = Test-Path -LiteralPath $paths.LockPath -PathType Leaf
        $lockHeld = Test-WifiGuardLockHeld -LockPath $paths.LockPath
        $statusExists = Test-Path -LiteralPath $paths.StatusPath -PathType Leaf
        $statusData = Get-WifiGuardStatusData -StatusPath $paths.StatusPath
        $verifiedProc = Get-VerifiedWifiGuardProcess -StatusData $statusData
        $running = ($lockHeld -or ($null -ne $verifiedProc))

        $statusPid = Get-ObjectPropertyValue -InputObject $statusData -Names @('pid', 'processId')
        $statusState = Get-ObjectPropertyValue -InputObject $statusData -Names @('state', 'status')
        $statusAt = Get-ObjectPropertyValue -InputObject $statusData -Names @('at', 'updatedAt', 'timestampUtc', 'lastCheckUtc')

        $startupExists = Test-Path -LiteralPath $paths.StartupShortcut -PathType Leaf
        $desktopExists = Test-Path -LiteralPath $paths.DesktopShortcut -PathType Leaf
        $launcherExists = Test-Path -LiteralPath $paths.VbsLauncher -PathType Leaf
        $viewerExists = Test-Path -LiteralPath $paths.ViewerCmd -PathType Leaf

        Write-Output '=== Configure-WifiGuard: Status ==='
        Write-Output ('Running         : ' + $running)
        Write-Output ('LockHeld        : ' + $lockHeld + ' (FileExists=' + $lockExists + ')')
        Write-Output ('VerifiedPid     : ' + $(if ($null -ne $verifiedProc) { [string]$verifiedProc.Pid } else { '<none>' }))
        Write-Output ('StatusFile      : ' + $(if ($statusExists) { 'present' } else { 'missing' }) + ' (' + $paths.StatusPath + ')')
        if ($statusExists) {
            Write-Output ('StatusRecord    : pid=' + $(if ($null -ne $statusPid) { [string]$statusPid } else { '<none>' }) + ', state=' + $(if ($null -ne $statusState) { [string]$statusState } else { '<unknown>' }) + ', at=' + $(if ($null -ne $statusAt) { [string]$statusAt } else { '<unknown>' }))
        }
        Write-Output ('StartupShortcut : ' + $(if ($startupExists) { 'installed' } else { 'not_installed' }) + ' (' + $paths.StartupShortcut + ')')
        Write-Output ('DesktopShortcut : ' + $(if ($desktopExists) { 'installed' } else { 'not_installed' }) + ' (' + $paths.DesktopShortcut + ')')
        Write-Output ('LauncherReady   : ' + $launcherExists + ' (' + $paths.VbsLauncher + ')')
        Write-Output ('ViewerReady     : ' + $viewerExists + ' (' + $paths.ViewerCmd + ')')
    }
}
