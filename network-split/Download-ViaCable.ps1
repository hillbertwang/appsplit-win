<#
.SYNOPSIS
    Cable-first downloader with >=100 MB hotspot guard and manual handoff prompt.
.DESCRIPTION
    Attempts download through the local forced-wired proxy (127.0.0.1:37182) first.
    If the wired channel cannot reach the target, performs a tiny header-only probe
    to inspect Content-Length. If size >= ThresholdMB (default 100 MB) or unknown and
    -AllowHotspot is not specified, refuses to consume mobile hotspot traffic, emits
    a clear manual-download handoff prompt (URL, estimated size, target local path),
    optionally pops a desktop notification, and exits with code 2.
#>
param(
    [string]$Url,
    [string]$OutFile,
    [double]$ThresholdMB = 100,
    [string]$WiredProxy = 'http://127.0.0.1:37182',
    [switch]$AllowHotspot,
    [switch]$Interactive,
    [switch]$NoPopup,
    [switch]$LibraryOnly
)

$ErrorActionPreference = 'Stop'

function Get-FinalHttpResponseBlock {
    param([string]$HeaderText)
    if (!$HeaderText) { return '' }
    $blocks = [regex]::Split($HeaderText, '(?m)(?=^HTTP/\S+\s+\d{3})') | Where-Object { $_ -match '(?m)^HTTP/\S+\s+\d{3}' }
    $blockList = @($blocks)
    if ($blockList.Count -eq 0) { return $HeaderText }
    return [string]$blockList[$blockList.Count - 1]
}

function Parse-ContentLengthFromHeaders {
    param([string]$HeaderText)
    if (!$HeaderText) { return $null }
    $finalBlock = Get-FinalHttpResponseBlock -HeaderText $HeaderText
    $matches = [regex]::Matches($finalBlock, '(?im)^content-length:\s*(\d+)\s*$')
    if ($matches.Count -eq 0) { return $null }
    return [long]$matches[$matches.Count - 1].Groups[1].Value
}

function Invoke-CableHeadProbe {
    param([string]$TargetUrl, [string]$ProxyUrl = '')
    if ($TargetUrl -notmatch '^https?://') {
        throw "Unsupported URL scheme (only http:// and https:// are allowed): $TargetUrl"
    }
    $curlArgs = @('--silent', '--show-error', '--location', '--head', '--connect-timeout', '6', '--max-time', '12', '--dump-header', '-', '--output', 'NUL')
    if ($ProxyUrl) {
        $curlArgs += @('--proxy', $ProxyUrl)
    } else {
        $curlArgs += @('--noproxy', '*')
    }
    $curlArgs += @('--', $TargetUrl)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = @(& curl.exe @curlArgs 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    $lines = @(foreach ($entry in $raw) {
        if ($entry -is [System.Management.Automation.ErrorRecord]) {
            $entry.ToString()
        } else {
            [string]$entry
        }
    })
    $text = ($lines -join [Environment]::NewLine)
    $finalBlock = Get-FinalHttpResponseBlock -HeaderText $text
    $httpMatches = [regex]::Matches($finalBlock, '(?m)^HTTP/\S+\s+(\d{3})')
    $status = if ($httpMatches.Count -gt 0) { [int]$httpMatches[$httpMatches.Count - 1].Groups[1].Value } else { 0 }
    # Only trust Content-Length from a successful final 2xx response.
    $ok = ($exitCode -eq 0 -and $status -ge 200 -and $status -lt 300)
    $length = if ($ok) { Parse-ContentLengthFromHeaders -HeaderText $finalBlock } else { $null }
    return [pscustomobject]@{
        ok            = $ok
        exitCode      = $exitCode
        httpStatus    = $status
        contentLength = $length
        raw           = $text
    }
}

function Invoke-CableTransfer {
    param(
        [string]$TargetUrl,
        [string]$Destination,
        [string]$ProxyUrl = '',
        [long]$MaxFileSizeBytes = 0
    )
    $parent = [System.IO.Path]::GetDirectoryName($Destination)
    if ($parent -and !(Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    if ($TargetUrl -notmatch '^https?://') {
        throw "Unsupported URL scheme (only http:// and https:// are allowed): $TargetUrl"
    }
    $args = @('--fail', '--location', '--connect-timeout', '10', '--output', $Destination)
    if ($MaxFileSizeBytes -gt 0) {
        $args += @('--max-filesize', [string]$MaxFileSizeBytes)
    }
    if ($ProxyUrl) {
        $args += @('--proxy', $ProxyUrl)
    } else {
        $args += @('--noproxy', '*')
    }
    $args += @('--', $TargetUrl)
    & curl.exe @args
    return ($LASTEXITCODE -eq 0)
}

function Test-WiredProxyListening {
    param([string]$ProxyUrl = 'http://127.0.0.1:37182')
    try {
        $uri = [uri]$ProxyUrl
        $conn = Get-NetTCPConnection -LocalAddress $uri.Host -LocalPort $uri.Port -State Listen -ErrorAction SilentlyContinue
        return ($null -ne $conn)
    } catch {
        return $false
    }
}

function Show-ManualDownloadNotification {
    param([string]$TargetUrl, [string]$Destination, [string]$SizeLabel)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        $icon = New-Object System.Windows.Forms.NotifyIcon
        $icon.Icon = [System.Drawing.SystemIcons]::Warning
        $icon.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::Warning
        $icon.BalloonTipTitle = '大文件需确认：有线不可达，已阻止走热点'
        $icon.BalloonTipText = "大小: $SizeLabel`n请手动下载放到: $Destination`n链接: $TargetUrl"
        $icon.Visible = $true
        $icon.ShowBalloonTip(10000)
        Start-Sleep -Milliseconds 1200
        $icon.Dispose()
    } catch { }
}

function Invoke-CableFirstDownload {
    param(
        [Parameter(Mandatory = $true)][string]$TargetUrl,
        [Parameter(Mandatory = $true)][string]$Destination,
        [double]$ThresholdMB = 100,
        [string]$WiredProxy = 'http://127.0.0.1:37182',
        [switch]$AllowHotspot,
        [switch]$NoPopup
    )
    $thresholdBytes = [long]($ThresholdMB * 1MB)
    $wiredAvailable = Test-WiredProxyListening -ProxyUrl $WiredProxy

    if ($wiredAvailable) {
        $wiredProbe = Invoke-CableHeadProbe -TargetUrl $TargetUrl -ProxyUrl $WiredProxy
        if ($wiredProbe.ok) {
            $ok = Invoke-CableTransfer -TargetUrl $TargetUrl -Destination $Destination -ProxyUrl $WiredProxy
            if (!$ok) { throw "Wired transfer failed for $TargetUrl." }
            return [pscustomobject]@{
                outcome       = 'downloaded_wired'
                exitCode      = 0
                url           = $TargetUrl
                destination   = $Destination
                contentLength = $wiredProbe.contentLength
                message       = "Downloaded via forced wired proxy ($WiredProxy)."
            }
        }
    }

    # Wired proxy unavailable or could not reach the target; probe header via default route ONLY to inspect size.
    $probe = Invoke-CableHeadProbe -TargetUrl $TargetUrl -ProxyUrl ''
    $sizeBytes = if ($probe.ok) { $probe.contentLength } else { $null }
    $sizeMB = if ($null -ne $sizeBytes) { [math]::Round($sizeBytes / 1MB, 2) } else { $null }
    $sizeLabel = if ($null -ne $sizeMB) { "$sizeMB MB" } else { '未知（按大文件拦截）' }
    $exceedsThreshold = (!$probe.ok) -or ($null -eq $sizeBytes) -or ($sizeBytes -ge $thresholdBytes)

    if ($exceedsThreshold -and !$AllowHotspot) {
        $reason = if ($wiredAvailable) {
            "有线宽带通道 ($WiredProxy) 无法直连该地址"
        } else {
            "强制有线端口 ($WiredProxy) 未监听（请重启分流以启用 37182 有线通道）"
        }
        $prompt = @(
            '=== 大流量热点拦截：建议手动下载并放至本地 ===',
            "原因        : $reason",
            "下载地址    : $TargetUrl",
            "预估大小    : $sizeLabel (阈值: $ThresholdMB MB)",
            "目标本地路径: $Destination",
            '操作建议    : 请手动下载该文件并放到上述目标路径；若确认允许走热点下载，可追加 -AllowHotspot 参数重试。'
        ) -join [Environment]::NewLine
        if (!$NoPopup) {
            Show-ManualDownloadNotification -TargetUrl $TargetUrl -Destination $Destination -SizeLabel $sizeLabel
        }
        return [pscustomobject]@{
            outcome       = 'needs_manual_download'
            exitCode      = 2
            url           = $TargetUrl
            destination   = $Destination
            contentLength = $sizeBytes
            sizeMB        = $sizeMB
            message       = $prompt
        }
    }

    # Enforce a hard curl max-filesize cap on default route when -AllowHotspot is not set.
    $capBytes = if ($AllowHotspot) { 0 } else { [long]([Math]::Max(1, $thresholdBytes - 1)) }
    $ok = Invoke-CableTransfer -TargetUrl $TargetUrl -Destination $Destination -ProxyUrl '' -MaxFileSizeBytes $capBytes
    if (!$ok) { throw "Download failed via default route for $TargetUrl." }
    return [pscustomobject]@{
        outcome       = 'downloaded_default'
        exitCode      = 0
        url           = $TargetUrl
        destination   = $Destination
        contentLength = $sizeBytes
        sizeMB        = $sizeMB
        message       = "Downloaded via system route (size=$sizeLabel, AllowHotspot=$AllowHotspot)."
    }
}

if ($LibraryOnly) { return }
if ($Interactive -and !$Url) {
    Write-Output '=== AppSplit 有线优先下载器（Cable-First，>=100 MB 自动拦截热点） ==='
    Write-Output ''
    $Url = (Read-Host '请粘贴下载链接 (URL)').Trim()
    if (!$Url) {
        Write-Output '未输入链接，已取消。'
        exit 1
    }
    $OutFile = (Read-Host ("保存路径（直接回车默认存到 " + (Join-Path $env:USERPROFILE 'Downloads') + "）")).Trim()
    if (!$OutFile) {
        $leaf = ''
        try { $leaf = [IO.Path]::GetFileName(([uri]$Url).AbsolutePath) } catch { }
        if (!$leaf -or $leaf -eq '/' -or $leaf -match '[\\/:*?"<>|]') {
            $leaf = 'download-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.bin'
        }
        $OutFile = Join-Path (Join-Path $env:USERPROFILE 'Downloads') $leaf
    }
    Write-Output ("目标路径: " + $OutFile)
    Write-Output ''
}
if (!$Url -or !$OutFile) {
    throw 'Usage: Download-ViaCable.ps1 -Url <URL> -OutFile <PATH> [-ThresholdMB 100] [-AllowHotspot] [-Interactive]'
}

$result = Invoke-CableFirstDownload -TargetUrl $Url -Destination $OutFile -ThresholdMB $ThresholdMB -WiredProxy $WiredProxy -AllowHotspot:$AllowHotspot -NoPopup:$NoPopup
Write-Output $result.message
exit $result.exitCode
