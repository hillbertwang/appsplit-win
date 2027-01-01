# Plain-Chinese interactive progress reporter and watcher for manual split operations.
# Safe to dot-source without triggering any network or firewall changes.

$script:SplitProgressLastSeq = @{}
$script:SplitProgressEvents = @{}

function Initialize-SplitConsoleUtf8 {
    param([string]$Title)
    try {
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    } catch { }
    try {
        if ($Title) { $Host.UI.RawUI.WindowTitle = $Title }
    } catch { }
}

function Format-SplitFriendlyError {
    param([string]$RawMessage)
    if ([string]::IsNullOrWhiteSpace($RawMessage)) {
        return '发生未知错误，请稍后重试。'
    }
    $msg = $RawMessage.Trim()
    if ($msg -match 'Required wired adapter .+ is disconnected') {
        return '有线网络未连接，请先插好网线并确认已连上后再试。'
    }
    if ($msg -match 'Required wifi adapter .+ is disconnected') {
        return '手机热点（Wi-Fi）未连接，请先连上手机热点后再试。'
    }
    if ($msg -match 'Required wired adapter .+ has no usable IPv4') {
        return '有线网络暂未正常连网，请先确认有线宽带已登录认证后再试。'
    }
    if ($msg -match 'Required wifi adapter .+ has no usable IPv4') {
        return '手机热点暂未正常连网，请确认热点已开启且手机本身能上网后再试。'
    }
    if ($msg -match 'Network adapter .+ was not uniquely found') {
        return '未识别到预期的有线或手机热点连接，请检查网络设备是否被禁用。'
    }
    if ($msg -match 'resolved to the same adapter|must be different adapters') {
        return '有线网络和手机热点被识别成了同一个连接，为避免误操作已中止启动。'
    }
    if ($msg -match "Expected one '.+' (outbound|server)") {
        return '分流配置文件结构异常，请先检查配置后再试。'
    }
    if ($msg -match 'Engine hash mismatch') {
        return '分流核心程序校验未通过，请确认程序文件未被误改或拦截。'
    }
    if ($msg -match 'configuration check failed') {
        return '分流配置检查未通过，请先排查配置问题后再试。'
    }
    if ($msg -match 'Existing AppSplit adapter detected') {
        return '检测到上次残留的分流通道，请先双击桌面「停止分流」清理后再重新启动。'
    }
    if ($msg -match 'Another controller is still starting or stopping|controller is still stopping') {
        return '上一次启动或停止操作尚未结束，请稍等几秒后再试。'
    }
    if ($msg -match 'Engine exited during startup') {
        return '分流核心在启动中途意外退出，请稍后重试或查看运行日志。'
    }
    if ($msg -match 'not ready within 45 seconds') {
        return '等待分流通道就绪超时（45 秒），可能受到网络波动或安全软件拦截，请重试。'
    }
    if ($msg -match 'Routing is already active\. Preparation is not needed') {
        return '双网卡分流已经在运行中，无需再执行「接线准备」。'
    }
    if ($msg -match 'Connect your chosen Wi-Fi hotspot before preparing') {
        return '请先连接手机热点，再运行「接线准备」。'
    }
    if ($msg -match 'hotspot has no usable IPv4') {
        return '手机热点暂未正常连网，请确认热点可用后再运行「接线准备」。'
    }
    if ($msg -match 'Hotspot route verification failed') {
        return '热点优先路线校验未通过，为防止断线请暂时不要插网线。'
    }
    if ($msg -match 'This tool is already running') {
        return '双网卡分流已经在运行中，无需重复启动。'
    }
    if ($msg -match 'Automatic startup cancelled') {
        return '启动已被手动停止操作取消。'
    }
    if ($msg -match 'PID ownership mismatch') {
        return '检测到后台进程记录不一致，为避免误关其他软件已停止清理，请先双击桌面「查看分流状态」。'
    }
    if ($msg -match 'canceled by the user|cancelled by the user|已被用户取消') {
        return '未授予管理员权限，本次操作已取消。'
    }
    if ($msg -match 'Access is denied|拒绝访问|required privilege') {
        return '权限不足，未能完成系统网络设置，请确认已在系统权限弹窗中点击「是」。'
    }
    return $msg
}

function Get-SplitProgressFilePath {
    param([string]$StateDir)
    return (Join-Path $StateDir 'progress.json')
}

function Write-SplitProgress {
    param(
        [string]$StateDir,
        [string]$RunId,
        [string]$Action,
        [int]$Step = 0,
        [int]$TotalSteps = 0,
        [ValidateSet('running','done','already_running','failed','cancelled')][string]$State = 'running',
        [string]$Message,
        [string]$Detail = '',
        [switch]$EchoToConsole
    )
    if ($EchoToConsole) {
        if ($State -eq 'running') {
            if ($Step -gt 0 -and $TotalSteps -gt 0) {
                Write-Host ('[{0}/{1}] {2}' -f $Step, $TotalSteps, $Message)
            } else {
                Write-Host ('      {0}' -f $Message)
            }
            if (![string]::IsNullOrWhiteSpace($Detail)) {
                Write-Host ('      -> {0}' -f $Detail)
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($RunId) -or [string]::IsNullOrWhiteSpace($StateDir)) {
        return
    }
    if (![IO.Path]::IsPathRooted($StateDir)) {
        throw ('Write-SplitProgress requires an absolute StateDir path, got: ' + $StateDir)
    }
    if (!(Test-Path -LiteralPath $StateDir -PathType Container)) {
        New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    }
    $path = Get-SplitProgressFilePath -StateDir $StateDir
    $cacheKey = $StateDir + '|' + $RunId
    $cachedSeq = 0
    if ($script:SplitProgressLastSeq.ContainsKey($cacheKey)) {
        $cachedSeq = [int]$script:SplitProgressLastSeq[$cacheKey]
    }
    $bySeq = @{}
    if ($script:SplitProgressEvents.ContainsKey($cacheKey)) {
        foreach ($cachedEv in @($script:SplitProgressEvents[$cacheKey])) {
            $s = [int]$cachedEv.seq
            $bySeq[$s] = $cachedEv
            if ($s -gt $cachedSeq) { $cachedSeq = $s }
        }
    }
    $diskSeq = 0
    $existing = Read-SplitProgress -StateDir $StateDir
    if ($null -ne $existing -and [string]$existing.runId -eq $RunId) {
        try { $diskSeq = [int]$existing.seq } catch { $diskSeq = 0 }
        if ($null -ne $existing.PSObject.Properties['events'] -and $null -ne $existing.events) {
            foreach ($ev in @($existing.events)) {
                if ($null -eq $ev) { continue }
                $s = 0
                try { $s = [int]$ev.seq } catch { $s = 0 }
                if ($s -gt 0) {
                    if ($s -gt $diskSeq) { $diskSeq = $s }
                    if (!$bySeq.ContainsKey($s)) {
                        $bySeq[$s] = @{
                            seq        = $s
                            step       = [int]$ev.step
                            totalSteps = [int]$ev.totalSteps
                            state      = [string]$ev.state
                            message    = [string]$ev.message
                            detail     = [string]$ev.detail
                            at         = [string]$ev.at
                        }
                    }
                }
            }
        } elseif ($diskSeq -gt 0 -and !$bySeq.ContainsKey($diskSeq)) {
            $bySeq[$diskSeq] = @{
                seq        = $diskSeq
                step       = [int]$existing.step
                totalSteps = [int]$existing.totalSteps
                state      = [string]$existing.state
                message    = [string]$existing.message
                detail     = [string]$existing.detail
                at         = [string]$existing.at
            }
        }
    }
    $nextSeq = [Math]::Max($cachedSeq, $diskSeq) + 1
    $script:SplitProgressLastSeq[$cacheKey] = $nextSeq
    $nowIso = Get-Date -Format o
    $newEvent = @{
        seq        = $nextSeq
        step       = $Step
        totalSteps = $TotalSteps
        state      = $State
        message    = $Message
        detail     = $Detail
        at         = $nowIso
    }
    $bySeq[$nextSeq] = $newEvent
    $orderedEvents = @($bySeq.Keys | Sort-Object | ForEach-Object { $bySeq[$_] })
    $script:SplitProgressEvents[$cacheKey] = $orderedEvents

    $payload = @{
        runId      = $RunId
        action     = $Action
        seq        = $nextSeq
        step       = $Step
        totalSteps = $TotalSteps
        state      = $State
        message    = $Message
        detail     = $Detail
        at         = $nowIso
        events     = $orderedEvents
    }
    $json = $payload | ConvertTo-Json -Depth 8
    $utf8 = [Text.UTF8Encoding]::new($false)
    $tmpPath = $path + '.' + $PID + '.tmp'
    $written = $false
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        try {
            [IO.File]::WriteAllText($tmpPath, $json, $utf8)
            Move-Item -LiteralPath $tmpPath -Destination $path -Force
            $written = $true
            break
        } catch {
            Start-Sleep -Milliseconds 30
        }
    }
    if (!$written) {
        try {
            [IO.File]::WriteAllText($path, $json, $utf8)
        } catch { }
        try {
            if (Test-Path -LiteralPath $tmpPath -PathType Leaf) {
                Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
            }
        } catch { }
    }
}

function Read-SplitProgress {
    param([string]$StateDir)
    if ([string]::IsNullOrWhiteSpace($StateDir)) { return $null }
    if (![IO.Path]::IsPathRooted($StateDir)) {
        throw ('Read-SplitProgress requires an absolute StateDir path, got: ' + $StateDir)
    }
    $path = Get-SplitProgressFilePath -StateDir $StateDir
    $shareMode = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    for ($i = 0; $i -lt 6; $i++) {
        $fs = $null
        $sr = $null
        try {
            $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $shareMode)
            $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8, $true)
            $raw = $sr.ReadToEnd()
            if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
            return ($raw | ConvertFrom-Json)
        } catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
            return $null
        } catch {
            Start-Sleep -Milliseconds 35
        } finally {
            if ($null -ne $sr) { $sr.Dispose() }
            if ($null -ne $fs) { $fs.Dispose() }
        }
    }
    return $null
}

function Write-SplitBanner {
    param([string]$Title)
    Write-Host ''
    Write-Host '=================================================='
    Write-Host ('  ' + $Title)
    Write-Host '=================================================='
    Write-Host ''
}

function Write-SplitOutcomeBox {
    param(
        [ValidateSet('done','already_running','failed','cancelled','timeout')][string]$Kind,
        [string]$Headline,
        [string[]]$Lines = @()
    )
    Write-Host ''
    Write-Host '=================================================='
    $tag = switch ($Kind) {
        'done'            { '[完成]' }
        'already_running' { '[提示]' }
        'cancelled'       { '[已取消]' }
        'timeout'         { '[超时]' }
        default           { '[失败]' }
    }
    Write-Host ('  {0} {1}' -f $tag, $Headline)
    foreach ($line in $Lines) {
        if (![string]::IsNullOrWhiteSpace($line)) {
            Write-Host ('  · ' + $line)
        }
    }
    Write-Host '=================================================='
}

function Wait-SplitConsoleClose {
    Write-Host ''
    Write-Host '按任意键关闭此窗口...' -NoNewline
    $inputRedirected = $false
    try { $inputRedirected = [Console]::IsInputRedirected } catch { $inputRedirected = $false }
    if (!$inputRedirected) {
        try {
            if ($Host.UI -and $Host.UI.RawUI) {
                $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
                Write-Host ''
                return
            }
        } catch { }
    }
    try {
        $null = Read-Host
    } catch { }
    Write-Host ''
}

function Watch-SplitProgress {
    param(
        [string]$StateDir,
        [string]$RunId,
        [string]$Action,
        [int]$TimeoutSeconds = 95,
        [int]$PollIntervalMs = 200,
        [int]$HeartbeatSeconds = 6,
        [int]$InitialSeq = 0,
        [object]$ElevatedProcess = $null
    )
    $startedAt = Get-Date
    $watchState = @{
        lastSeq         = $InitialSeq
        lastChangeAt    = $startedAt
        lastHeartbeatAt = $startedAt
    }
    $deadline = $startedAt.AddSeconds($TimeoutSeconds)

    $renderSnapshot = {
        param($Snapshot)
        if ($null -eq $Snapshot -or [string]$Snapshot.runId -ne $RunId) { return $null }
        $pending = @()
        if ($null -ne $Snapshot.PSObject.Properties['events'] -and $null -ne $Snapshot.events) {
            $pending = @($Snapshot.events | Where-Object { $null -ne $_ } | Sort-Object { try { [int]$_.seq } catch { 0 } })
        } else {
            $pending = @($Snapshot)
        }
        foreach ($ev in $pending) {
            $seq = 0
            try { $seq = [int]$ev.seq } catch { $seq = 0 }
            if ($seq -le $watchState.lastSeq) { continue }
            $watchState.lastSeq = $seq
            $watchState.lastChangeAt = Get-Date
            $watchState.lastHeartbeatAt = $watchState.lastChangeAt
            $state = [string]$ev.state

            if ($state -eq 'running') {
                $step = 0; $total = 0
                try { $step = [int]$ev.step; $total = [int]$ev.totalSteps } catch { }
                if ($step -gt 0 -and $total -gt 0) {
                    Write-Host ('[{0}/{1}] {2}' -f $step, $total, [string]$ev.message)
                } else {
                    Write-Host ('      {0}' -f [string]$ev.message)
                }
                if (![string]::IsNullOrWhiteSpace([string]$ev.detail)) {
                    Write-Host ('      -> {0}' -f [string]$ev.detail)
                }
            } else {
                $detailLines = @()
                if (![string]::IsNullOrWhiteSpace([string]$ev.detail)) {
                    $detailLines = @(([string]$ev.detail) -split "`r?`n")
                }
                $kind = switch ($state) {
                    'done'            { 'done' }
                    'already_running' { 'already_running' }
                    'cancelled'       { 'cancelled' }
                    default           { 'failed' }
                }
                Write-SplitOutcomeBox -Kind $kind -Headline ([string]$ev.message) -Lines $detailLines
                return [pscustomobject]@{ state = $state; message = [string]$ev.message; detail = [string]$ev.detail; seq = $seq }
            }
        }
        return $null
    }

    while ((Get-Date) -lt $deadline) {
        $p = Read-SplitProgress -StateDir $StateDir
        $terminal = & $renderSnapshot $p
        if ($null -ne $terminal) { return $terminal }

        if ($null -ne $ElevatedProcess) {
            $procExited = $false
            try { $procExited = [bool]$ElevatedProcess.HasExited } catch { $procExited = $false }
            if ($procExited) {
                Start-Sleep -Milliseconds 250
                $final = Read-SplitProgress -StateDir $StateDir
                $finalTerminal = & $renderSnapshot $final
                if ($null -ne $finalTerminal) { return $finalTerminal }
                $exitLines = @('可以双击桌面「查看分流状态」确认当前状态，或稍后重试。')
                Write-SplitOutcomeBox -Kind 'failed' -Headline '后台程序意外提前退出，操作未能完成。' -Lines $exitLines
                return [pscustomobject]@{ state = 'failed'; message = '后台程序意外提前退出，操作未能完成。'; detail = ($exitLines -join "`n"); seq = $watchState.lastSeq }
            }
        }

        $now = Get-Date
        if ($HeartbeatSeconds -gt 0 -and ($now - $watchState.lastHeartbeatAt).TotalSeconds -ge $HeartbeatSeconds) {
            $elapsed = [int][Math]::Floor(($now - $watchState.lastChangeAt).TotalSeconds)
            Write-Host ('      ...正在处理中，请稍候（已等待 {0} 秒）' -f $elapsed)
            $watchState.lastHeartbeatAt = $now
        }

        Start-Sleep -Milliseconds $PollIntervalMs
    }

    $timeoutHint = switch ($Action) {
        'Stop'    { '可以双击桌面「查看分流状态」确认当前是否已停止。' }
        'Prepare' { '可以双击桌面「查看分流状态」确认当前网络状态。' }
        default   { '可以双击桌面「查看分流状态」确认当前是否已启动成功。' }
    }
    Write-SplitOutcomeBox -Kind 'timeout' -Headline '等待后台响应超时，但后台操作可能仍在完成中。' -Lines @($timeoutHint)
    return [pscustomobject]@{ state = 'timeout'; message = '等待后台响应超时'; detail = $timeoutHint; seq = $watchState.lastSeq }
}
