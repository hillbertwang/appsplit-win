param([switch]$Remove,[switch]$ReloadCurrent,[switch]$UpdateActionOnly)
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$state=Join-Path $root 'state'
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$admin=([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (!$admin) {
    $arguments='-NoProfile -ExecutionPolicy Bypass -File "'+$PSCommandPath+'"'
    if ($Remove) { $arguments+=' -Remove' }
    if ($ReloadCurrent) { $arguments+=' -ReloadCurrent' }
    if ($UpdateActionOnly) { $arguments+=' -UpdateActionOnly' }
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments | Out-Null
    Write-Output 'Windows elevation requested to configure automatic startup.'
    exit
}
New-Item -ItemType Directory -Path $state -Force | Out-Null
$taskName='AppSplit-AutoStart'
$autoScript=Join-Path $root 'AutoStart.ps1'
$launcher=Join-Path $root 'AutoStartHidden.vbs'
$scriptHost=Join-Path $env:SystemRoot 'System32\wscript.exe'
try {
    $existing=Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing -and (@($existing.Actions).Count -ne 1 -or @($existing.Actions | Where-Object {
        ((Split-Path $_.Execute -Leaf) -eq 'powershell.exe' -and $_.Arguments.Contains('"' + $autoScript + '"')) -or
        ($_.Execute -eq $scriptHost -and $_.Arguments.Contains('"' + $launcher + '"'))
    }).Count -ne 1)) {
        throw 'A task with this name belongs to another command; left unchanged.'
    }
    if ($Remove) {
        Set-Content -LiteralPath (Join-Path $state 'autostart-stop.flag') -Value (Get-Date -Format o) -Encoding UTF8
        if ($existing) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
        @{at=(Get-Date -Format o);enabled=$false;task=$taskName} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $state 'autostart-install.json') -Encoding UTF8
        exit
    }
    if (!(Test-Path -LiteralPath $launcher -PathType Leaf)) { throw 'Hidden startup launcher is missing.' }
    $action=New-ScheduledTaskAction -Execute $scriptHost -Argument ('//B //NoLogo "'+$launcher+'"') -WorkingDirectory $root
    if ($UpdateActionOnly) {
        if (!$existing) { throw 'The existing startup task was not found.' }
        Set-ScheduledTask -TaskName $existing.TaskName -TaskPath $existing.TaskPath -Action $action | Out-Null
        Remove-Item -LiteralPath (Join-Path $state 'autostart-install-error.txt') -ErrorAction SilentlyContinue
        return
    }
    $trigger=New-ScheduledTaskTrigger -AtLogOn -User $identity.Name
    $principal=New-ScheduledTaskPrincipal -UserId $identity.User.Value -LogonType Interactive -RunLevel Highest
    $options=New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    if (!$ReloadCurrent -or !$existing) {
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $options -Description 'Wait for Ethernet and Wi-Fi hotspot after this user logs on, then start local per-application routing. Stop.cmd cancels it for the current login.' -Force | Out-Null
    }
    @{at=(Get-Date -Format o);enabled=$true;task=$taskName;user=$identity.Name;script=$autoScript} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $state 'autostart-install.json') -Encoding UTF8
    if ($ReloadCurrent) {
        # Used once to retire the pre-update controller while only the hotspot is connected.
        $settings=Get-Content -LiteralPath (Join-Path $root 'settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $adapters=@(Get-NetAdapter)
        . (Join-Path $root 'NetworkConfig.ps1')
        $wired=Resolve-SplitAdapter -Adapters $adapters -Alias $settings.wiredAlias -Guid $settings.wiredGuid
        $wifi=Resolve-SplitAdapter -Adapters $adapters -Alias $settings.wifiAlias -Guid $settings.wifiGuid
        if ($wired.Status -eq 'Up' -or $wifi.Status -ne 'Up') { throw 'Reload requires the Ethernet cable unplugged and hotspot connected.' }
        try { & (Join-Path $root 'Control.ps1') -Action Stop }
        catch {
            # Recover a scheduled legacy controller stuck in teardown only after its engine has exited.
            if ($_.Exception.Message -notlike 'The controller is still stopping*' -or
                (Get-ScheduledTask -TaskName $taskName).State -ne 'Running' -or
                (Get-NetAdapter -Name 'AppSplit' -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up') -or
                (Get-NetTCPConnection -LocalPort 37191 -State Listen -ErrorAction SilentlyContinue)) { throw }
            $pidRecord=Join-Path $state 'engine-pid.json'
            if (Test-Path -LiteralPath $pidRecord) {
                $previous=Get-Content -LiteralPath $pidRecord -Raw -Encoding UTF8 | ConvertFrom-Json
                $process=Get-Process -Id $previous.pid -ErrorAction SilentlyContinue
                $prevUtc = if ($previous.startedUtc -is [datetime]) {
                    $previous.startedUtc.ToUniversalTime().ToString('o')
                } else {
                    ([datetimeoffset]::Parse([string]$previous.startedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).UtcDateTime.ToString('o')
                }
                if ($process -and $process.StartTime.ToUniversalTime().ToString('o') -eq $prevUtc) { throw }
            }
            Stop-ScheduledTask -TaskName $taskName
            & (Join-Path $root 'Control.ps1') -Action Stop
        }
        & (Join-Path $root 'Control.ps1') -Action Prepare
        $taskDeadline=(Get-Date).AddSeconds(20)
        while ((Get-ScheduledTask -TaskName $taskName).State -eq 'Running' -and (Get-Date) -lt $taskDeadline) {
            Start-Sleep -Milliseconds 500
        }
        if ((Get-ScheduledTask -TaskName $taskName).State -eq 'Running') { throw 'Previous scheduled task is still exiting.' }
        Remove-Item -LiteralPath (Join-Path $state 'autostart-stop.flag') -ErrorAction SilentlyContinue
    }
    Start-ScheduledTask -TaskName $taskName
} catch {
    New-Item -ItemType Directory -Path $state -Force | Out-Null
    ($_ | Out-String) | Set-Content -LiteralPath (Join-Path $state 'autostart-install-error.txt') -Encoding UTF8
    throw
}
