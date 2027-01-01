# Scheduled at user logon with highest privileges. Never opens ChatGPT or a browser.
$ErrorActionPreference='Stop'
$root=$PSScriptRoot
$state=Join-Path $root 'state'
New-Item -ItemType Directory -Path $state -Force | Out-Null
. (Join-Path $root 'NetworkConfig.ps1')
$stopFlag=Join-Path $state 'autostart-stop.flag'
function Set-AutoState($Phase,$Message) {
    if (!(Test-Path -LiteralPath $state -PathType Container)) {
        New-Item -ItemType Directory -Path $state -Force | Out-Null
    }
    @{at=(Get-Date -Format o);state=$Phase;message=$Message;pid=$PID} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $state 'autostart-status.json') -Encoding UTF8
}
function Test-ExistingSplit {
    $listener=Get-NetTCPConnection -LocalPort 37191 -State Listen -ErrorAction SilentlyContinue
    $adapter=Get-NetAdapter -Name 'AppSplit' -ErrorAction SilentlyContinue
    return ($null -ne $listener -and $adapter.Status -eq 'Up')
}
$guard=$null
try {
    $guard=[IO.File]::Open((Join-Path $state 'autostart.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    # A stop request is valid for this desktop login; an earlier login's request may expire.
    $session=(Get-Process -Id $PID).SessionId
    $shell=@(Get-Process -Name explorer -ErrorAction SilentlyContinue | Where-Object {$_.SessionId -eq $session} | Sort-Object StartTime)
    $loginStart=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    if ($shell.Count) { $loginStart=$shell[0].StartTime }
    if ((Test-Path -LiteralPath $stopFlag) -and (Get-Item -LiteralPath $stopFlag).LastWriteTime -lt $loginStart) {
        Remove-Item -LiteralPath $stopFlag
    }
    if (Test-Path -LiteralPath $stopFlag) { Set-AutoState 'cancelled' 'Stopped manually during this login.'; exit }
    if (Test-ExistingSplit) { Set-AutoState 'already-running' 'Existing split instance kept unchanged.'; exit }
    while (!(Test-Path -LiteralPath $stopFlag)) {
        if (Test-ExistingSplit) { Set-AutoState 'already-running' 'A manually started split instance is active.'; exit }
        $settings=Get-Content -LiteralPath (Join-Path $root 'settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        try { $null=Get-SplitNetworkBindings -Settings $settings }
        catch { Set-AutoState 'waiting-for-networks' $_.Exception.Message; Start-Sleep -Seconds 5; continue }
        Set-AutoState 'starting' 'Both adapters are ready; starting persistent routing.'
        try {
            & (Join-Path $root 'Control.ps1') -Action Start -TrialMinutes 0 -FromAutoStart
            if (Test-Path -LiteralPath $stopFlag) { break }
            if (Test-ExistingSplit) { Set-AutoState 'already-running' 'An active split instance is present.'; exit }
            Set-AutoState 'retrying' 'Routing ended; checking network readiness again.'
            Start-Sleep -Seconds 5
        } catch {
            if (Test-Path -LiteralPath $stopFlag) { break }
            Set-AutoState 'retrying' $_.Exception.Message
            Start-Sleep -Seconds 15
        }
    }
    Set-AutoState 'cancelled' 'Stopped manually during this login.'
} catch {
    Set-AutoState 'failed' $_.Exception.Message
    throw
} finally {
    if ($null -ne $guard) { $guard.Dispose() }
}
