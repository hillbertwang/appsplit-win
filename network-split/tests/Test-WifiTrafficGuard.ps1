$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $toolRoot 'WifiTrafficGuard.ps1') -LibraryOnly

function Assert($Condition, $Message) {
    if (-not $Condition) { throw $Message }
}

function New-MockConn {
    param(
        [string]$Id,
        [string[]]$Chains,
        [double]$DownloadMB,
        [string]$ProcessPath = 'C:\Windows\System32\curl.exe',
        [string]$HostName = 'objects.githubusercontent.com'
    )
    return [pscustomobject]@{
        id       = $Id
        chains   = $Chains
        upload   = 1024
        download = [long]($DownloadMB * 1MB)
        metadata = [pscustomobject]@{
            processPath = $ProcessPath
            host        = $HostName
        }
    }
}

$t0 = [datetime]'2026-12-26T10:00:00+08:00'

# 1. Wired connection with 500 MB -> 0 alerts (completely ignored).
$state1 = New-WifiGuardState
$wiredConn = New-MockConn -Id 'wired-1' -Chains @('wired') -DownloadMB 500 -HostName 'mirrors.example.org'
$alerts1 = Update-WifiTrafficGuardState -State $state1 -Connections @($wiredConn) -Now $t0 -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($alerts1.Count -eq 0) ("Expected 0 alerts for 500 MB wired connection, got $($alerts1.Count).")
Assert ($state1.processDeltas.Count -eq 0) 'Wired connection should not record processDeltas.'

# 2. Single Wi-Fi connection progression: 50 MB -> 0, 105 MB -> 1 connection alert, 150 MB -> 0, 205 MB -> 1 connection alert.
$state2 = New-WifiGuardState
$a50 = Update-WifiTrafficGuardState -State $state2 -Connections @(New-MockConn -Id 'wifi-1' -Chains @('wifi') -DownloadMB 50) -Now $t0 -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($a50.Count -eq 0) ("50 MB Wi-Fi connection should emit 0 alerts, got $($a50.Count).")

$a105 = Update-WifiTrafficGuardState -State $state2 -Connections @(New-MockConn -Id 'wifi-1' -Chains @('wifi') -DownloadMB 105) -Now $t0.AddSeconds(3) -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($a105.Count -eq 1) ("105 MB Wi-Fi connection should emit 1 alert, got $($a105.Count).")
Assert ($a105[0].type -eq 'connection') ("Expected type 'connection', got '$($a105[0].type)'.")
Assert ($a105[0].processName -eq 'curl.exe') ("Expected processName 'curl.exe', got '$($a105[0].processName)'.")
Assert ($a105[0].host -eq 'objects.githubusercontent.com') ("Unexpected host: '$($a105[0].host)'.")
Assert ($a105[0].connectionId -eq 'wifi-1') ("Unexpected connectionId: '$($a105[0].connectionId)'.")
Assert ($a105[0].downloadedMB -eq 105) ("Expected downloadedMB 105, got $($a105[0].downloadedMB).")
Assert ($a105[0].thresholdMB -eq 100) ("Expected thresholdMB 100, got $($a105[0].thresholdMB).")
Assert ($a105[0].message -match 'curl\.exe' -and $a105[0].message -match '105 MB') ("Unexpected alert message: $($a105[0].message)")

$a150 = Update-WifiTrafficGuardState -State $state2 -Connections @(New-MockConn -Id 'wifi-1' -Chains @('wifi') -DownloadMB 150) -Now $t0.AddSeconds(6) -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($a150.Count -eq 0) ("150 MB Wi-Fi connection (still level 1) should emit 0 new alerts, got $($a150.Count).")

$a205 = Update-WifiTrafficGuardState -State $state2 -Connections @(New-MockConn -Id 'wifi-1' -Chains @('wifi') -DownloadMB 205) -Now $t0.AddSeconds(9) -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($a205.Count -eq 1) ("205 MB Wi-Fi connection (level 2) should emit 1 new alert, got $($a205.Count).")
Assert ($a205[0].type -eq 'connection' -and $a205[0].downloadedMB -eq 205) ("Expected level-2 connection alert at 205 MB, got $($a205[0].type)/$($a205[0].downloadedMB).")

# 3. Multi-connection same-process Wi-Fi downloads (3 x 40 MB = 120 MB within window) -> 1 process_window alert,
#    immediate next poll -> 0 (cooldown respected), after window/cooldown expires -> triggers again on new 105 MB burst.
$state3 = New-WifiGuardState
$multiConns = @(
    New-MockConn -Id 'm-1' -Chains @('wifi') -DownloadMB 40 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
    New-MockConn -Id 'm-2' -Chains @('wifi') -DownloadMB 40 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
    New-MockConn -Id 'm-3' -Chains @('wifi') -DownloadMB 40 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'cdn.npmjs.org'
)
$p1 = Update-WifiTrafficGuardState -State $state3 -Connections $multiConns -Now $t0 -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($p1.Count -eq 1) ("Expected 1 process_window alert for 3x40 MB, got $($p1.Count).")
Assert ($p1[0].type -eq 'process_window') ("Expected type 'process_window', got '$($p1[0].type)'.")
Assert ($p1[0].processName -eq 'node.exe') ("Expected processName 'node.exe', got '$($p1[0].processName)'.")
Assert ($p1[0].downloadedMB -eq 120) ("Expected downloadedMB 120, got $($p1[0].downloadedMB).")
Assert ($p1[0].thresholdMB -eq 100) ("Expected thresholdMB 100, got $($p1[0].thresholdMB).")

# Immediate next poll (even with additional +15 MB delta) must respect cooldown -> 0 alerts.
$multiConnsNext = @(
    New-MockConn -Id 'm-1' -Chains @('wifi') -DownloadMB 45 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
    New-MockConn -Id 'm-2' -Chains @('wifi') -DownloadMB 45 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
    New-MockConn -Id 'm-3' -Chains @('wifi') -DownloadMB 45 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'cdn.npmjs.org'
)
$p2 = Update-WifiTrafficGuardState -State $state3 -Connections $multiConnsNext -Now $t0.AddSeconds(3) -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($p2.Count -eq 0) ("Immediate next poll during cooldown should emit 0 alerts, got $($p2.Count).")

# After window and cooldown expire (+11 min): old entries expire, new 105 MB burst triggers again.
$tLater = $t0.AddMinutes(11)
$pIdle = Update-WifiTrafficGuardState -State $state3 -Connections @() -Now $tLater -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($pIdle.Count -eq 0) 'Expired window with no new traffic should emit 0 alerts.'

$burstConns = @(
    New-MockConn -Id 'm-4' -Chains @('wifi') -DownloadMB 35 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
    New-MockConn -Id 'm-5' -Chains @('wifi') -DownloadMB 35 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
    New-MockConn -Id 'm-6' -Chains @('wifi') -DownloadMB 35 -ProcessPath 'C:\Program Files\nodejs\node.exe' -HostName 'registry.npmjs.org'
)
$p3 = Update-WifiTrafficGuardState -State $state3 -Connections $burstConns -Now $tLater.AddSeconds(3) -ConnectionThresholdMB 100 -ProcessWindowThresholdMB 100 -WindowMinutes 10 -ProcessCooldownMinutes 10
Assert ($p3.Count -eq 1) ("New 105 MB burst after cooldown/window expiry should emit 1 alert, got $($p3.Count).")
Assert ($p3[0].type -eq 'process_window' -and $p3[0].downloadedMB -eq 105) ("Expected process_window alert at 105 MB, got $($p3[0].type)/$($p3[0].downloadedMB).")

# 4. Empty processPath falls back cleanly to 'unknown'.
$state4 = New-WifiGuardState
$unknownConn = New-MockConn -Id 'unk-1' -Chains @('wifi') -DownloadMB 110 -ProcessPath '' -HostName '1.1.1.1'
$u1 = Update-WifiTrafficGuardState -State $state4 -Connections @($unknownConn) -Now $t0
Assert ($u1.Count -eq 1 -and $u1[0].processName -eq 'unknown') ("Expected fallback processName 'unknown', got '$($u1[0].processName)'.")

# 5. Alert log write + rotation check in temp dir.
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('wifi-guard-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
try {
    $logFile = Join-Path $tempDir 'wifi-traffic-alerts.jsonl'
    Write-WifiGuardAlertLog -Alert $a105[0] -LogPath $logFile -MaxBytes 150
    Assert (Test-Path -LiteralPath $logFile -PathType Leaf) 'Alert log file was not created.'
    Assert (-not (Test-Path -LiteralPath "$logFile.1" -PathType Leaf)) 'Backup .1 should not exist after first write.'

    $firstLines = @(Get-Content -LiteralPath $logFile -Encoding UTF8)
    Assert ($firstLines.Count -eq 1) ("Expected 1 line in alert log, got $($firstLines.Count).")
    $parsed1 = $firstLines[0] | ConvertFrom-Json
    Assert ($parsed1.type -eq 'connection' -and $parsed1.processName -eq 'curl.exe' -and $parsed1.downloadedMB -eq 105) 'Parsed first JSONL alert mismatch.'

    # Second write exceeds MaxBytes=150 -> rotates old file to .1 and writes new record to main log.
    Write-WifiGuardAlertLog -Alert $p1[0] -LogPath $logFile -MaxBytes 150
    Assert (Test-Path -LiteralPath "$logFile.1" -PathType Leaf) 'Alert log did not rotate to .1 when over MaxBytes.'
    $backupParsed = (Get-Content -LiteralPath "$logFile.1" -Encoding UTF8 | Select-Object -First 1) | ConvertFrom-Json
    $currentParsed = (Get-Content -LiteralPath $logFile -Encoding UTF8 | Select-Object -First 1) | ConvertFrom-Json
    Assert ($backupParsed.type -eq 'connection' -and $backupParsed.connectionId -eq 'wifi-1') 'Rotated .1 alert content mismatch.'
    Assert ($currentParsed.type -eq 'process_window' -and $currentParsed.processName -eq 'node.exe') 'Post-rotation main alert content mismatch.'

    # Third write replaces .1 cleanly without error.
    Write-WifiGuardAlertLog -Alert $a205[0] -LogPath $logFile -MaxBytes 150
    $backup2 = (Get-Content -LiteralPath "$logFile.1" -Encoding UTF8 | Select-Object -First 1) | ConvertFrom-Json
    $current2 = (Get-Content -LiteralPath $logFile -Encoding UTF8 | Select-Object -First 1) | ConvertFrom-Json
    Assert ($backup2.type -eq 'process_window') 'Second rotation did not replace .1 with previous current log.'
    Assert ($current2.downloadedMB -eq 205) 'Third alert not found in current log after second rotation.'
} finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force
    }
}

# 6. Process path isolation + pre-window historical baseline + daemon SeedBaseline.
$state5 = New-WifiGuardState
$diffPathA = New-MockConn -Id 'dp-a' -Chains @('wifi') -DownloadMB 60 -ProcessPath 'C:\App1\client.exe' -HostName 'cdn.example.com'
$diffPathB = New-MockConn -Id 'dp-b' -Chains @('wifi') -DownloadMB 60 -ProcessPath 'C:\App2\client.exe' -HostName 'cdn.example.com'
$dpRes = Update-WifiTrafficGuardState -State $state5 -Connections @($diffPathA, $diffPathB) -Now $t0
Assert ($dpRes.Count -eq 0) ("Distinct full-path client.exe instances must not merge into 120 MB alert, got $($dpRes.Count).")

$state6 = New-WifiGuardState
$oldConnA = New-MockConn -Id 'old-a' -Chains @('wifi') -DownloadMB 60 -ProcessPath 'C:\App1\client.exe' -HostName 'cdn.example.com'
$oldConnB = New-MockConn -Id 'old-b' -Chains @('wifi') -DownloadMB 60 -ProcessPath 'C:\App1\client.exe' -HostName 'cdn.example.com'
$oldConnA | Add-Member -NotePropertyName start -NotePropertyValue $t0.AddHours(-3)
$oldConnB | Add-Member -NotePropertyName start -NotePropertyValue $t0.AddHours(-3)
$oldRes = Update-WifiTrafficGuardState -State $state6 -Connections @($oldConnA, $oldConnB) -Now $t0
Assert ($oldRes.Count -eq 0) ("Pre-window 3-hour-old connections must seed baseline without false 10m alert, got $($oldRes.Count).")
# Subsequent +110 MB growth on oldConnA after baseline MUST alert.
$oldConnAGrown = New-MockConn -Id 'old-a' -Chains @('wifi') -DownloadMB 170 -ProcessPath 'C:\App1\client.exe' -HostName 'cdn.example.com'
$oldConnAGrown | Add-Member -NotePropertyName start -NotePropertyValue $t0.AddHours(-3)
$oldRes2 = Update-WifiTrafficGuardState -State $state6 -Connections @($oldConnAGrown) -Now ($t0.AddSeconds(5))
Assert ($oldRes2.Count -eq 1 -and $oldRes2[0].type -eq 'connection') 'Post-baseline growth past threshold should alert.'

$state7 = New-WifiGuardState
$seedA = New-MockConn -Id 'seed-a' -Chains @('wifi') -DownloadMB 60 -ProcessPath 'C:\App1\client.exe' -HostName 'cdn.example.com'
$seedB = New-MockConn -Id 'seed-b' -Chains @('wifi') -DownloadMB 60 -ProcessPath 'C:\App1\client.exe' -HostName 'cdn.example.com'
$seedRes = Update-WifiTrafficGuardState -State $state7 -Connections @($seedA, $seedB) -Now $t0 -SeedBaseline
Assert ($seedRes.Count -eq 0) ("Daemon startup -SeedBaseline must not alert on pre-existing connections, got $($seedRes.Count).")

Write-Output 'PASS: wired-ignore, single-connection stepped alerts (50/105/150/205 MB), multi-connection process rolling window + cooldown + expiry re-trigger, path isolation, pre-window/startup baseline, unknown fallback, JSONL write & rotation.'
