<#
.SYNOPSIS
    Displays live Wi-Fi hotspot vs wired connection usage, top Wi-Fi consumers, and recent alerts.
.DESCRIPTION
    Queries the local sing-box Clash API (127.0.0.1:37191/connections) using the secret in split.json
    (kept in memory only, never printed). Optionally closes a specific connection by ID.
#>
param(
    [int]$Top = 10,
    [string]$CloseConnectionId = ''
)

$ErrorActionPreference = 'Stop'

$rootDir = $PSScriptRoot
$configPath = Join-Path $rootDir 'split.json'
$alertLogPath = Join-Path $rootDir 'state\wifi-traffic-alerts.jsonl'
$statusPath = Join-Path $rootDir 'state\wifi-guard-status.json'
$apiBase = 'http://127.0.0.1:37191/connections'

function Get-SecretInMemory {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "未找到配置文件: $Path"
    }
    $cfg = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $cfg.experimental -or $null -eq $cfg.experimental.clash_api -or -not $cfg.experimental.clash_api.secret) {
        throw 'split.json 中缺少 clash_api 凭据配置。'
    }
    return [string]$cfg.experimental.clash_api.secret
}

function Get-OutboundBucket {
    param($Chains)
    if ($null -eq $Chains) { return 'other' }
    $arr = @($Chains)
    foreach ($ch in $arr) {
        if ([string]$ch -ieq 'wifi') { return 'wifi' }
    }
    foreach ($ch in $arr) {
        if ([string]$ch -ieq 'wired') { return 'wired' }
    }
    return 'other'
}

function Format-MB {
    param([double]$Bytes)
    return [Math]::Round($Bytes / 1MB, 2)
}

$secret = Get-SecretInMemory -Path $configPath
$headers = @{ Authorization = "Bearer $secret" }

if ($CloseConnectionId) {
    $trimmedId = $CloseConnectionId.Trim()
    $encodedId = [System.Uri]::EscapeDataString($trimmedId)
    $deleteUri = "$apiBase/$encodedId"
    try {
        $null = Invoke-RestMethod -Method Delete -Uri $deleteUri -Headers $headers -TimeoutSec 5
        Write-Output "已关闭连接: $trimmedId"
    } catch {
        Write-Error ("关闭连接失败 ($trimmedId): " + $_.Exception.Message)
        exit 1
    }
}

Write-Output '=== AppSplit 热点流量监控面板 ==='
Write-Output ("时间: " + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
Write-Output '口径: 活跃连接下载采样（每3秒轮询，不含已关闭短连接尾部及纯上传）；物理网卡总量见下方对账。'

if (Test-Path -LiteralPath $statusPath -PathType Leaf) {
    try {
        $st = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Output ("守护进程状态: {0} | PID={1} | 阈值={2}MB/{3}MB | 累计告警={4} | 更新={5}" -f `
            $st.state, $st.pid, $st.connectionThresholdMB, $st.processWindowThresholdMB, $st.totalAlerts, $st.at)
    } catch { }
}

try {
    $nicStats = @(Get-NetAdapterStatistics -Name 'WLAN','以太网' -ErrorAction SilentlyContinue)
    if ($nicStats.Count -gt 0) {
        Write-Output ''
        Write-Output '--- 物理网卡开机累计总量 (对账参考，含短连接与上传) ---'
        foreach ($ns in $nicStats) {
            Write-Output ("{0,-8}: 接收 {1} MB | 发送 {2} MB" -f $ns.Name, (Format-MB -Bytes ([double]$ns.ReceivedBytes)), (Format-MB -Bytes ([double]$ns.SentBytes)))
        }
    }
} catch { }

$connections = $null
try {
    $resp = Invoke-RestMethod -Method Get -Uri $apiBase -Headers $headers -TimeoutSec 5
    if ($null -ne $resp -and $null -ne $resp.connections) {
        $connections = @($resp.connections)
    } else {
        $connections = @()
    }
} catch {
    Write-Output ''
    Write-Output '[提示] 无法连接本地分流引擎 API (127.0.0.1:37191)，分流引擎可能未运行。'
}

if ($null -ne $connections) {
    $wifiCount = 0; $wifiDown = 0.0; $wifiUp = 0.0
    $wiredCount = 0; $wiredDown = 0.0; $wiredUp = 0.0
    $otherCount = 0; $otherDown = 0.0; $otherUp = 0.0
    $wifiRows = New-Object 'System.Collections.Generic.List[object]'

    foreach ($conn in $connections) {
        if ($null -eq $conn) { continue }
        $bucket = Get-OutboundBucket -Chains $conn.chains
        $down = if ($null -ne $conn.download) { [double]$conn.download } else { 0.0 }
        $up = if ($null -ne $conn.upload) { [double]$conn.upload } else { 0.0 }

        if ($bucket -eq 'wifi') {
            $wifiCount++
            $wifiDown += $down
            $wifiUp += $up

            $meta = $conn.metadata
            $procName = ''
            if ($null -ne $meta -and $meta.process) {
                $procName = ([string]$meta.process).Trim()
            }
            if (-not $procName -and $null -ne $meta -and $meta.processPath) {
                try { $procName = [System.IO.Path]::GetFileName([string]$meta.processPath) } catch { $procName = '' }
            }
            if (-not $procName) { $procName = 'unknown' }

            $hostName = ''
            if ($null -ne $meta -and $meta.host) {
                $hostName = ([string]$meta.host).Trim()
            } elseif ($null -ne $meta -and $meta.destinationIP) {
                $hostName = ([string]$meta.destinationIP).Trim()
            } else {
                $hostName = 'unknown'
            }

            $wifiRows.Add([pscustomobject]@{
                Process   = $procName
                Host      = $hostName
                DownMB    = (Format-MB -Bytes $down)
                UpMB      = (Format-MB -Bytes $up)
                Id        = [string]$conn.id
                _downRaw  = $down
            })
        } elseif ($bucket -eq 'wired') {
            $wiredCount++
            $wiredDown += $down
            $wiredUp += $up
        } else {
            $otherCount++
            $otherDown += $down
            $otherUp += $up
        }
    }

    Write-Output ''
    Write-Output '--- 活跃连接汇总 ---'
    Write-Output ("Wi-Fi 热点 (wifi)  : {0} 条连接 | 下载 {1} MB | 上传 {2} MB | 合计 {3} MB" -f `
        $wifiCount, (Format-MB -Bytes $wifiDown), (Format-MB -Bytes $wifiUp), (Format-MB -Bytes ($wifiDown + $wifiUp)))
    Write-Output ("有线网络  (wired) : {0} 条连接 | 下载 {1} MB | 上传 {2} MB | 合计 {3} MB" -f `
        $wiredCount, (Format-MB -Bytes $wiredDown), (Format-MB -Bytes $wiredUp), (Format-MB -Bytes ($wiredDown + $wiredUp)))
    if ($otherCount -gt 0) {
        Write-Output ("其他出口  (other) : {0} 条连接 | 下载 {1} MB | 上传 {2} MB | 合计 {3} MB" -f `
            $otherCount, (Format-MB -Bytes $otherDown), (Format-MB -Bytes $otherUp), (Format-MB -Bytes ($otherDown + $otherUp)))
    }

    Write-Output ''
    Write-Output ("--- Top {0} 热点连接 (按下载降序) ---" -f $Top)
    if ($wifiRows.Count -eq 0) {
        Write-Output '(当前无活跃热点连接)'
    } else {
        $topRows = $wifiRows | Sort-Object -Property _downRaw -Descending | Select-Object -First ([Math]::Max(1, $Top)) Process, Host, DownMB, UpMB, Id
        $tableText = ($topRows | Format-Table -AutoSize | Out-String).TrimEnd()
        Write-Output $tableText
    }
}

Write-Output ''
Write-Output '--- 最近 5 条热点大流量告警 ---'
if (Test-Path -LiteralPath $alertLogPath -PathType Leaf) {
    $lines = @(Get-Content -LiteralPath $alertLogPath -Encoding UTF8 | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -eq 0) {
        Write-Output '(暂无热点大流量告警记录)'
    } else {
        $recentLines = $lines | Select-Object -Last 5
        foreach ($line in $recentLines) {
            try {
                $a = $line | ConvertFrom-Json
                Write-Output ("[{0}] ({1}) {2} -> {3} | {4} MB / 阈值 {5} MB | {6}" -f `
                    $a.at, $a.type, $a.processName, $a.host, $a.downloadedMB, $a.thresholdMB, $a.message)
            } catch {
                Write-Output $line
            }
        }
    }
} else {
    Write-Output '(暂无热点大流量告警记录)'
}
