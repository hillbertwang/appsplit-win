<#
.SYNOPSIS
    Wi-Fi hotspot traffic guard (>=100 MB per connection or per process rolling window).
.DESCRIPTION
    Polls the local sing-box Clash API (127.0.0.1:37191/connections) to monitor active
    connections routed through the 'wifi' outbound. Emits desktop balloon warnings and
    JSONL alert records when a single wifi connection crosses multiples of
    ConnectionThresholdMB (100 MB, 200 MB, ...) or when a process accumulates
    ProcessWindowThresholdMB across wifi connections within WindowMinutes.
#>
param(
    [double]$ConnectionThresholdMB = 100,
    [double]$ProcessWindowThresholdMB = 100,
    [int]$WindowMinutes = 10,
    [int]$PollSeconds = 3,
    [int]$ProcessCooldownMinutes = 10,
    [switch]$Once,
    [switch]$NoPopup,
    [switch]$LibraryOnly
)

$ErrorActionPreference = 'Stop'

function New-WifiGuardState {
    return @{
        initialized          = $false
        connectionAlertLevel = @{}
        connectionLastBytes  = @{}
        processDeltas        = @{}
        processLastAlertAt   = @{}
    }
}

function Test-WifiOutboundConnection {
    param($Connection)
    if ($null -eq $Connection -or $null -eq $Connection.chains) { return $false }
    foreach ($chain in @($Connection.chains)) {
        if ([string]$chain -ieq 'wifi') { return $true }
    }
    return $false
}

function Get-WifiConnectionInfo {
    param($Connection)
    $meta = $Connection.metadata
    $processPath = ''
    if ($null -ne $meta -and $null -ne $meta.processPath -and [string]$meta.processPath) {
        $processPath = [string]$meta.processPath
    } elseif ($null -ne $Connection.processPath -and [string]$Connection.processPath) {
        $processPath = [string]$Connection.processPath
    }

    $processName = ''
    if ($null -ne $meta -and $null -ne $meta.process -and [string]$meta.process) {
        $processName = ([string]$meta.process).Trim()
    }
    if (-not $processName -and $processPath) {
        try {
            $processName = [System.IO.Path]::GetFileName($processPath)
        } catch {
            $processName = ''
        }
    }
    if (-not $processName) { $processName = 'unknown' }

    $hostName = ''
    if ($null -ne $meta -and $null -ne $meta.host -and [string]$meta.host) {
        $hostName = ([string]$meta.host).Trim()
    } elseif ($null -ne $meta -and $null -ne $meta.destinationIP -and [string]$meta.destinationIP) {
        $hostName = ([string]$meta.destinationIP).Trim()
    } elseif ($null -ne $Connection.host -and [string]$Connection.host) {
        $hostName = ([string]$Connection.host).Trim()
    }
    if (-not $hostName) { $hostName = 'unknown' }

    $connId = ''
    if ($null -ne $Connection.id -and [string]$Connection.id) {
        $connId = [string]$Connection.id
    } else {
        $connId = "$processName|$hostName"
    }

    $downloadBytes = 0.0
    if ($null -ne $Connection.download) {
        $downloadBytes = [double]$Connection.download
        if ($downloadBytes -lt 0) { $downloadBytes = 0.0 }
    }

    $uploadBytes = 0.0
    if ($null -ne $Connection.upload) {
        $uploadBytes = [double]$Connection.upload
        if ($uploadBytes -lt 0) { $uploadBytes = 0.0 }
    }

    $processKey = if ($processPath -and $processPath.Trim()) {
        $processPath.Trim().ToLowerInvariant()
    } else {
        $processName.ToLowerInvariant()
    }

    $connStart = $null
    if ($null -ne $Connection.PSObject.Properties['start'] -and $null -ne $Connection.start) {
        if ($Connection.start -is [datetime]) {
            $connStart = [datetime]$Connection.start
        } elseif ($Connection.start -is [datetimeoffset]) {
            $connStart = $Connection.start.LocalDateTime
        } else {
            try {
                $connStart = ([datetimeoffset]::Parse([string]$Connection.start, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).LocalDateTime
            } catch {
                $connStart = $null
            }
        }
    }

    return [pscustomobject]@{
        id          = $connId
        processKey  = $processKey
        processName = $processName
        processPath = $processPath
        host        = $hostName
        start       = $connStart
        download    = $downloadBytes
        upload      = $uploadBytes
    }
}

function Update-WifiTrafficGuardState {
    param(
        [Parameter(Mandatory = $true)][hashtable]$State,
        [AllowNull()]$Connections,
        [datetime]$Now = (Get-Date),
        [double]$ConnectionThresholdMB = 100,
        [double]$ProcessWindowThresholdMB = 100,
        [int]$WindowMinutes = 10,
        [int]$ProcessCooldownMinutes = 10,
        [switch]$SeedBaseline
    )

    if (-not $State.ContainsKey('initialized')) { $State.initialized = $false }
    if (-not $State.ContainsKey('connectionAlertLevel') -or $null -eq $State.connectionAlertLevel) { $State.connectionAlertLevel = @{} }
    if (-not $State.ContainsKey('connectionLastBytes') -or $null -eq $State.connectionLastBytes) { $State.connectionLastBytes = @{} }
    if (-not $State.ContainsKey('processDeltas') -or $null -eq $State.processDeltas) { $State.processDeltas = @{} }
    if (-not $State.ContainsKey('processLastAlertAt') -or $null -eq $State.processLastAlertAt) { $State.processLastAlertAt = @{} }

    $alerts = New-Object 'System.Collections.Generic.List[object]'
    $activeConnIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $connAlertedProcesses = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $connThresholdBytes = if ($ConnectionThresholdMB -gt 0) { [double]($ConnectionThresholdMB * 1MB) } else { 0.0 }
    $procThresholdBytes = if ($ProcessWindowThresholdMB -gt 0) { [double]($ProcessWindowThresholdMB * 1MB) } else { 0.0 }
    $windowCutoff = $Now.AddMinutes(-$WindowMinutes)
    $atIso = $Now.ToString('o')
    $isBaselinePass = $SeedBaseline -and (-not [bool]$State.initialized)

    if ($null -ne $Connections) {
    foreach ($conn in $Connections) {
        if ($null -eq $conn) { continue }
        if (-not (Test-WifiOutboundConnection -Connection $conn)) { continue }

        $info = Get-WifiConnectionInfo -Connection $conn
        $null = $activeConnIds.Add($info.id)

        # Track positive download byte deltas for rolling process-window calculation.
        # Establish baseline (skip delta) on daemon startup pass or when a newly seen connection
        # started before the current rolling window (historical bytes cannot be timed to recent minutes).
        $isKnownConn = $State.connectionLastBytes.ContainsKey($info.id)
        $isPreWindowConn = (-not $isKnownConn) -and ($null -ne $info.start) -and ($info.start -lt $windowCutoff)
        $prevBytes = if ($isKnownConn) { [double]$State.connectionLastBytes[$info.id] } else { 0.0 }
        $deltaBytes = if ($isBaselinePass -or $isPreWindowConn) { 0.0 } else { $info.download - $prevBytes }
        $State.connectionLastBytes[$info.id] = $info.download

        if ($deltaBytes -gt 0) {
            if (-not $State.processDeltas.ContainsKey($info.processKey)) {
                $State.processDeltas[$info.processKey] = New-Object 'System.Collections.Generic.List[object]'
            }
            $State.processDeltas[$info.processKey].Add([pscustomobject]@{
                at           = $Now
                bytes        = $deltaBytes
                host         = $info.host
                processName  = $info.processName
                processPath  = $info.processPath
                connectionId = $info.id
            })
        }

        # Per-connection stepped threshold alert (level 1 = 1x, level 2 = 2x, ...).
        if ($connThresholdBytes -gt 0 -and $info.download -ge $connThresholdBytes) {
            $newLevel = [int][Math]::Floor($info.download / $connThresholdBytes)
            $prevLevel = 0
            if ($State.connectionAlertLevel.ContainsKey($info.id)) {
                $prevLevel = [int]$State.connectionAlertLevel[$info.id]
            }
            if ($newLevel -gt $prevLevel) {
                $State.connectionAlertLevel[$info.id] = $newLevel
                if (-not $isBaselinePass) {
                    $null = $connAlertedProcesses.Add($info.processKey)
                    # Suppress immediate follow-up process_window duplicate within cooldown.
                    $State.processLastAlertAt[$info.processKey] = $Now

                    $mb = [Math]::Round($info.download / 1MB, 1)
                    $thresholdDisplay = [Math]::Round($ConnectionThresholdMB, 1)
                    $msg = "$($info.processName) 访问 $($info.host) 经热点已下载 $mb MB（阈值 $thresholdDisplay MB），建议暂停并改用有线或手动下载放本地。"
                    $alerts.Add([pscustomobject]@{
                        type         = 'connection'
                        at           = $atIso
                        processKey   = $info.processKey
                        processName  = $info.processName
                        processPath  = $info.processPath
                        host         = $info.host
                        connectionId = $info.id
                        downloadedMB = $mb
                        thresholdMB  = $ConnectionThresholdMB
                        message      = $msg
                    })
                }
            }
        }
    }
    }
    $State.initialized = $true

    # Prune closed connections from per-connection maps.
    foreach ($trackedId in @($State.connectionLastBytes.Keys)) {
        if (-not $activeConnIds.Contains([string]$trackedId)) {
            $State.connectionLastBytes.Remove($trackedId)
        }
    }
    foreach ($trackedId in @($State.connectionAlertLevel.Keys)) {
        if (-not $activeConnIds.Contains([string]$trackedId)) {
            $State.connectionAlertLevel.Remove($trackedId)
        }
    }

    # Evaluate rolling window per process identity (full process path when available).
    foreach ($procKey in @($State.processDeltas.Keys)) {
        $rawList = $State.processDeltas[$procKey]
        $kept = New-Object 'System.Collections.Generic.List[object]'
        $sumBytes = 0.0
        $topEntry = $null
        $topEntryBytes = -1.0

        if ($null -ne $rawList) {
            foreach ($entry in $rawList) {
                if ($null -eq $entry) { continue }
                if ([datetime]$entry.at -gt $windowCutoff) {
                    $kept.Add($entry)
                    $entryBytes = [double]$entry.bytes
                    $sumBytes += $entryBytes
                    if ($entryBytes -ge $topEntryBytes) {
                        $topEntryBytes = $entryBytes
                        $topEntry = $entry
                    }
                }
            }
        }

        if ($kept.Count -eq 0) {
            $State.processDeltas.Remove($procKey)
            continue
        }
        $State.processDeltas[$procKey] = $kept

        if ($connAlertedProcesses.Contains([string]$procKey)) {
            continue
        }

        if ($procThresholdBytes -gt 0 -and $sumBytes -ge $procThresholdBytes) {
            $cooldownOk = $true
            if ($State.processLastAlertAt.ContainsKey($procKey)) {
                $elapsedMinutes = ($Now - [datetime]$State.processLastAlertAt[$procKey]).TotalMinutes
                if ($elapsedMinutes -lt $ProcessCooldownMinutes) {
                    $cooldownOk = $false
                }
            }
            if ($cooldownOk) {
                $State.processLastAlertAt[$procKey] = $Now
                $mb = [Math]::Round($sumBytes / 1MB, 1)
                $thresholdDisplay = [Math]::Round($ProcessWindowThresholdMB, 1)
                $repHost = if ($null -ne $topEntry -and $topEntry.host) { [string]$topEntry.host } else { 'unknown' }
                $repName = if ($null -ne $topEntry -and $topEntry.processName) { [string]$topEntry.processName } else { [string]$procKey }
                $repPath = if ($null -ne $topEntry -and $topEntry.processPath) { [string]$topEntry.processPath } else { '' }
                $repConnId = if ($null -ne $topEntry -and $topEntry.connectionId) { [string]$topEntry.connectionId } else { '' }
                $msg = "$repName 在近 $WindowMinutes 分钟内访问 $repHost 等目标经热点累计下载 $mb MB（阈值 $thresholdDisplay MB），建议暂停并改用有线或手动下载放本地。"
                $alerts.Add([pscustomobject]@{
                    type         = 'process_window'
                    at           = $atIso
                    processKey   = [string]$procKey
                    processName  = $repName
                    processPath  = $repPath
                    host         = $repHost
                    connectionId = $repConnId
                    downloadedMB = $mb
                    thresholdMB  = $ProcessWindowThresholdMB
                    message      = $msg
                })
            }
        }
    }

    return ,([object[]]$alerts.ToArray())
}

function Send-WifiGuardNotification {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Title = '热点大流量提醒 (AppSplit)',
        [int]$TimeoutMs = 10000,
        [int]$KeepAliveMs = 1500
    )
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $icon = New-Object System.Windows.Forms.NotifyIcon
        try {
            $icon.Icon = [System.Drawing.SystemIcons]::Warning
            $icon.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::Warning
            $icon.BalloonTipTitle = $Title
            $body = if ($Message.Length -gt 240) { $Message.Substring(0, 237) + '...' } else { $Message }
            $icon.BalloonTipText = $body
            $icon.Visible = $true
            $icon.ShowBalloonTip($TimeoutMs)
            Start-Sleep -Milliseconds $KeepAliveMs
        } finally {
            $icon.Visible = $false
            $icon.Dispose()
        }
    } catch {
        # Best-effort notification; do not interrupt monitoring on headless/non-interactive sessions.
    }
}

function Write-WifiGuardAlertLog {
    param(
        [Parameter(Mandatory = $true)]$Alert,
        [string]$LogPath = (Join-Path $PSScriptRoot 'state\wifi-traffic-alerts.jsonl'),
        [long]$MaxBytes = 2097152
    )
    $parent = [System.IO.Path]::GetDirectoryName($LogPath)
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
        $item = Get-Item -LiteralPath $LogPath
        if ($item.Length -gt $MaxBytes) {
            $backupPath = "$LogPath.1"
            if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
                Remove-Item -LiteralPath $backupPath -Force
            }
            Move-Item -LiteralPath $LogPath -Destination $backupPath -Force
        }
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $jsonLine = ($Alert | ConvertTo-Json -Compress -Depth 5) + [Environment]::NewLine
    [System.IO.File]::AppendAllText($LogPath, $jsonLine, $utf8NoBom)
}

function Get-WifiGuardApiSecret {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][hashtable]$SecretCache
    )
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return $null
    }
    $mtimeUtc = (Get-Item -LiteralPath $ConfigPath).LastWriteTimeUtc
    if ($SecretCache.secret -and $SecretCache.mtimeUtc -eq $mtimeUtc) {
        return $SecretCache.secret
    }
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $secret = $null
    if ($null -ne $cfg.experimental -and $null -ne $cfg.experimental.clash_api -and $cfg.experimental.clash_api.secret) {
        $secret = [string]$cfg.experimental.clash_api.secret
    }
    $SecretCache.mtimeUtc = $mtimeUtc
    $SecretCache.secret = $secret
    return $secret
}

function Get-WifiGuardConnections {
    param(
        [Parameter(Mandatory = $true)][string]$Secret,
        [string]$Uri = 'http://127.0.0.1:37191/connections',
        [int]$TimeoutSec = 5
    )
    $headers = @{ Authorization = "Bearer $Secret" }
    $resp = Invoke-RestMethod -Method Get -Uri $Uri -Headers $headers -TimeoutSec $TimeoutSec
    if ($null -eq $resp -or $null -eq $resp.connections) {
        return ,([object[]]@())
    }
    return ,([object[]]@($resp.connections))
}

function Write-WifiGuardStatus {
    param(
        [Parameter(Mandatory = $true)][string]$StatusPath,
        [Parameter(Mandatory = $true)][string]$StateLabel,
        [double]$ConnectionThresholdMB,
        [double]$ProcessWindowThresholdMB,
        [int]$LastWifiConnections,
        [int]$TotalAlerts
    )
    $parent = [System.IO.Path]::GetDirectoryName($StatusPath)
    if ($parent -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $payload = [ordered]@{
        state                    = $StateLabel
        pid                      = $PID
        at                       = (Get-Date -Format o)
        connectionThresholdMB    = $ConnectionThresholdMB
        processWindowThresholdMB = $ProcessWindowThresholdMB
        lastWifiConnections      = $LastWifiConnections
        totalAlerts              = $TotalAlerts
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $json = ($payload | ConvertTo-Json -Depth 4) + [Environment]::NewLine
    [System.IO.File]::WriteAllText($StatusPath, $json, $utf8NoBom)
}

if ($LibraryOnly) {
    return
}

$rootDir = $PSScriptRoot
$stateDir = Join-Path $rootDir 'state'
$configPath = Join-Path $rootDir 'split.json'
$lockPath = Join-Path $stateDir 'wifi-guard.lock'
$statusPath = Join-Path $stateDir 'wifi-guard-status.json'
$alertLogPath = Join-Path $stateDir 'wifi-traffic-alerts.jsonl'

if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) {
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
}

$lockStream = $null
if (-not $Once) {
    try {
        $lockStream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    } catch [System.IO.IOException] {
        # Another guard instance is already active; exit cleanly.
        exit 0
    }
}

$guardState = New-WifiGuardState
$secretCache = @{ mtimeUtc = [datetime]::MinValue; secret = $null }
$totalAlerts = 0
$lastWifiCount = 0

try {
    while ($true) {
        $now = Get-Date
        $stateLabel = if ($Once) { 'once' } else { 'running' }
        $connections = $null

        try {
            $secret = Get-WifiGuardApiSecret -ConfigPath $configPath -SecretCache $secretCache
            if (-not $secret) {
                $stateLabel = 'config-missing'
            } else {
                $connections = Get-WifiGuardConnections -Secret $secret
            }
        } catch {
            $stateLabel = 'engine-offline'
        }

        if ($null -ne $connections) {
            $wifiCount = 0
            foreach ($c in $connections) {
                if (Test-WifiOutboundConnection -Connection $c) { $wifiCount++ }
            }
            $lastWifiCount = $wifiCount

            $alerts = Update-WifiTrafficGuardState `
                -State $guardState `
                -Connections $connections `
                -Now $now `
                -ConnectionThresholdMB $ConnectionThresholdMB `
                -ProcessWindowThresholdMB $ProcessWindowThresholdMB `
                -WindowMinutes $WindowMinutes `
                -ProcessCooldownMinutes $ProcessCooldownMinutes `
                -SeedBaseline:(-not $Once)

            foreach ($alert in $alerts) {
                $totalAlerts++
                Write-WifiGuardAlertLog -Alert $alert -LogPath $alertLogPath
                if (-not $NoPopup) {
                    Send-WifiGuardNotification -Message $alert.message
                }
            }
        }

        $shouldWriteStatus = (-not $Once) -or (-not (Test-Path -LiteralPath $lockPath -PathType Leaf))
        if (-not $shouldWriteStatus -and $Once) {
            # Also update status in -Once mode if no daemon currently holds the lock.
            try {
                $probe = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                $probe.Dispose()
                $shouldWriteStatus = $true
            } catch {
                $shouldWriteStatus = $false
            }
        }

        if ($shouldWriteStatus) {
            Write-WifiGuardStatus `
                -StatusPath $statusPath `
                -StateLabel $stateLabel `
                -ConnectionThresholdMB $ConnectionThresholdMB `
                -ProcessWindowThresholdMB $ProcessWindowThresholdMB `
                -LastWifiConnections $lastWifiCount `
                -TotalAlerts $totalAlerts
        }

        if ($Once) {
            Write-Output ("WifiTrafficGuard (-Once): state={0}, wifiConnections={1}, alerts={2}, threshold={3}MB/{4}MB({5}m)" -f `
                $stateLabel, $lastWifiCount, $totalAlerts, $ConnectionThresholdMB, $ProcessWindowThresholdMB, $WindowMinutes)
            break
        }

        Start-Sleep -Seconds ([Math]::Max(1, $PollSeconds))
    }
} finally {
    if ($null -ne $lockStream) {
        try {
            Write-WifiGuardStatus `
                -StatusPath $statusPath `
                -StateLabel 'stopped' `
                -ConnectionThresholdMB $ConnectionThresholdMB `
                -ProcessWindowThresholdMB $ProcessWindowThresholdMB `
                -LastWifiConnections $lastWifiCount `
                -TotalAlerts $totalAlerts
        } catch { }
        $lockStream.Dispose()
    }
}
