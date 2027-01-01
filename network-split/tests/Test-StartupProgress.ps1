$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'StartupProgress.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (!$Condition) { throw ('ASSERTION FAILED: ' + $Message) }
}

# 1. UTF-8 BOM check on Chinese .ps1 files
$bomFiles = @(
    (Join-Path $root 'StartupProgress.ps1'),
    (Join-Path $root 'Control.ps1'),
    (Join-Path $root 'Run-Elevated.ps1'),
    (Join-Path $PSScriptRoot 'Test-StartupProgress.ps1')
)
foreach ($f in $bomFiles) {
    Assert-True (Test-Path -LiteralPath $f -PathType Leaf) ('Missing script: ' + $f)
    $bytes = [IO.File]::ReadAllBytes($f)
    Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) ('Missing UTF-8 BOM (EF BB BF) on ' + $f)
}

# 2. Pure ASCII + CRLF check on all network-split\*.cmd files
$cmdFiles = @(Get-ChildItem -LiteralPath $root -Filter '*.cmd' -File)
Assert-True ($cmdFiles.Count -ge 3) 'Expected at least 3 .cmd files in network-split'
foreach ($cmd in $cmdFiles) {
    $bytes = [IO.File]::ReadAllBytes($cmd.FullName)
    $nonAscii = @($bytes | Where-Object { $_ -gt 127 }).Count
    Assert-True ($nonAscii -eq 0) ($cmd.Name + ' contains non-ASCII bytes: ' + $nonAscii)
    $bareLf = 0
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -eq 0x0A -and ($i -eq 0 -or $bytes[$i - 1] -ne 0x0D)) { $bareLf++ }
    }
    Assert-True ($bareLf -eq 0) ($cmd.Name + ' contains bare LF line endings: ' + $bareLf)
}

foreach ($interactiveCmd in @('Enable.cmd','Stop.cmd','PrepareConnection.cmd')) {
    $cmdText = Get-Content -LiteralPath (Join-Path $root $interactiveCmd) -Raw
    Assert-True ($cmdText -match '-Interactive') ($interactiveCmd + ' must pass -Interactive')
    Assert-True ($cmdText -notmatch '(?i)\bpause\b') ($interactiveCmd + ' must not contain redundant pause')
}

# 3. Syntax / AST parse integrity check
foreach ($scriptName in @('StartupProgress.ps1','Control.ps1','Run-Elevated.ps1')) {
    $tokens = $null
    $parseErrors = $null
    $scriptPath = Join-Path $root $scriptName
    $null = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
    Assert-True ($null -eq $parseErrors -or $parseErrors.Count -eq 0) ($scriptName + ' has parse errors: ' + (($parseErrors | ForEach-Object { $_.Message }) -join '; '))
}

# 4. Format-SplitFriendlyError mappings & zero-jargon check
$errorCases = @(
    @{ Raw = ''; Expected = '未知错误' },
    @{ Raw = "Required wired adapter '以太网' is disconnected. Connect Ethernet..."; Expected = '有线网络未连接' },
    @{ Raw = "Required wifi adapter 'WLAN' is disconnected. Connect..."; Expected = '手机热点（Wi-Fi）未连接' },
    @{ Raw = "Required wired adapter '以太网' has no usable IPv4 address or gateway."; Expected = '有线网络暂未正常连网' },
    @{ Raw = "Required wifi adapter 'WLAN' has no usable IPv4 address or gateway."; Expected = '手机热点暂未正常连网' },
    @{ Raw = "Network adapter 'WLAN' was not uniquely found."; Expected = '未识别到预期' },
    @{ Raw = 'Wired and Wi-Fi resolved to the same adapter; refusing to start.'; Expected = '同一个连接' },
    @{ Raw = 'Wi-Fi and Ethernet must be different adapters.'; Expected = '同一个连接' },
    @{ Raw = "Expected one 'wifi' outbound."; Expected = '配置文件结构异常' },
    @{ Raw = 'Engine hash mismatch.'; Expected = '校验未通过' },
    @{ Raw = 'sing-box configuration check failed.'; Expected = '配置检查未通过' },
    @{ Raw = 'Existing AppSplit adapter detected.'; Expected = '残留的分流通道' },
    @{ Raw = 'The controller is still stopping. Check status before retrying.'; Expected = '尚未结束' },
    @{ Raw = 'Another controller is still starting or stopping. Check Status.cmd.'; Expected = '尚未结束' },
    @{ Raw = 'Engine exited during startup. See state/stderr.log. Code: 1'; Expected = '启动中途意外退出' },
    @{ Raw = 'The virtual adapter and local listener were not ready within 45 seconds.'; Expected = '超时（45 秒）' },
    @{ Raw = 'Routing is already active. Preparation is not needed.'; Expected = '无需再执行「接线准备」' },
    @{ Raw = 'Connect your chosen Wi-Fi hotspot before preparing Ethernet.'; Expected = '请先连接手机热点' },
    @{ Raw = 'The hotspot has no usable IPv4 configuration.'; Expected = '手机热点暂未正常连网' },
    @{ Raw = 'Hotspot route verification failed; do not attach Ethernet yet.'; Expected = '暂时不要插网线' },
    @{ Raw = 'This tool is already running.'; Expected = '已经在运行中' },
    @{ Raw = 'Automatic startup cancelled by Stop.cmd.'; Expected = '已' },
    @{ Raw = 'PID ownership mismatch; refusing to stop an unrelated process.'; Expected = '后台进程记录不一致' },
    @{ Raw = 'The operation was canceled by the user.'; Expected = '未授予管理员权限' },
    @{ Raw = 'Access is denied.'; Expected = '权限不足' }
)
$bannedJargon = '(?i)\b(ifIndex|CIM|TUN|MIC|DHCP|DNS|IPv4|controller\.lock|sing-box|PID)\b'
foreach ($case in $errorCases) {
    $friendly = Format-SplitFriendlyError -RawMessage $case.Raw
    Assert-True ($friendly -match $case.Expected) ("Friendly error mismatch for '$($case.Raw)': got '$friendly'")
    Assert-True ($friendly -notmatch $bannedJargon) ("Friendly error leaked jargon for '$($case.Raw)': got '$friendly'")
}
Assert-True ((Format-SplitFriendlyError -RawMessage 'Custom unexpected error') -eq 'Custom unexpected error') 'Unknown error should pass through'

# 5. Isolated temp directory tests for Write/Read/Watch-SplitProgress
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('appsplit-progress-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

# Capture Write-Host output locally so tests stay clean and can assert exact lines
$script:capturedHostLines = [System.Collections.Generic.List[string]]::new()
function Write-Host {
    param(
        [Parameter(Position = 0)]$Object,
        [switch]$NoNewline,
        $ForegroundColor,
        $BackgroundColor
    )
    $script:capturedHostLines.Add([string]$Object)
}

function Start-BgWriter {
    param([scriptblock]$ScriptBlock, [object[]]$ArgumentList)
    $ps = [powershell]::Create()
    $null = $ps.AddScript($ScriptBlock)
    foreach ($arg in $ArgumentList) { $null = $ps.AddArgument($arg) }
    $async = $ps.BeginInvoke()
    return [pscustomobject]@{ PowerShell = $ps; Async = $async }
}

function Stop-BgWriter {
    param($Handle)
    try { $null = $Handle.PowerShell.EndInvoke($Handle.Async) } finally { $Handle.PowerShell.Dispose() }
}

$modulePath = Join-Path $root 'StartupProgress.ps1'

try {
    # 5a. Basic Write & Read + monotonic seq
    $runBasic = 'run-basic-01'
    Write-SplitProgress -StateDir $tempDir -RunId $runBasic -Action 'Start' -Step 3 -TotalSteps 7 -State 'running' -Message '步骤三测试' -Detail '明细'
    $r1 = Read-SplitProgress -StateDir $tempDir
    Assert-True ($null -ne $r1 -and $r1.runId -eq $runBasic -and $r1.seq -eq 1 -and $r1.step -eq 3 -and $r1.state -eq 'running') 'Read-SplitProgress failed for seq 1'
    Write-SplitProgress -StateDir $tempDir -RunId $runBasic -Action 'Start' -Step 4 -TotalSteps 7 -State 'running' -Message '步骤四测试'
    $r2 = Read-SplitProgress -StateDir $tempDir
    Assert-True ($r2.seq -eq 2 -and $r2.step -eq 4) 'Monotonic seq increment failed'

    # 5b. Full 7-step -> done flow (steps 3..7 + done) via background runspace
    $script:capturedHostLines.Clear()
    $runDone = 'run-done-02'
    $bgDone = Start-BgWriter -ArgumentList @($modulePath, $tempDir, $runDone) -ScriptBlock {
        param($mod, $dir, $rid)
        . $mod
        Start-Sleep -Milliseconds 80
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Restart' -Step 3 -TotalSteps 7 -State 'running' -Message '正在识别当前有线网络与手机热点，并同步分流配置...'
        Start-Sleep -Milliseconds 120
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Restart' -Step 4 -TotalSteps 7 -State 'running' -Message '正在清理旧状态并备份当前网络设置...'
        Start-Sleep -Milliseconds 120
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Restart' -Step 5 -TotalSteps 7 -State 'running' -Message '正在设置应用保护，防止常用海外软件误走有线宽带...'
        Start-Sleep -Milliseconds 120
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Restart' -Step 6 -TotalSteps 7 -State 'running' -Message '正在启动分流核心并建立专属网络通道...' -Detail '已为 23 个软件开启防误走保护'
        Start-Sleep -Milliseconds 120
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Restart' -Step 7 -TotalSteps 7 -State 'running' -Message '专属网络通道已连通，正在刷新网络缓存并完成切换...'
        Start-Sleep -Milliseconds 120
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Restart' -Step 7 -TotalSteps 7 -State 'done' -Message '双网卡分流已成功启动！' -Detail ("有线网络：以太网  |  手机热点：WLAN`n分流已在后台持续运行，关闭此窗口不会影响上网。")
    }
    $outDone = Watch-SplitProgress -StateDir $tempDir -RunId $runDone -Action 'Restart' -TimeoutSeconds 10 -PollIntervalMs 50 -HeartbeatSeconds 0
    Stop-BgWriter -Handle $bgDone
    Assert-True ($outDone.state -eq 'done') ('Expected done, got ' + $outDone.state)
    Assert-True ($outDone.seq -eq 6) ('Expected seq 6 on done, got ' + $outDone.seq)
    $doneJoined = $script:capturedHostLines -join "`n"
    Assert-True ($doneJoined -match '\[3/7\]' -and $doneJoined -match '\[7/7\]' -and $doneJoined -match '\[完成\] 双网卡分流已成功启动！') 'Missing step or completion lines in 7-step flow'
    $step3Count = @($script:capturedHostLines | Where-Object { $_.StartsWith('[3/7]') }).Count
    Assert-True ($step3Count -eq 1) ('Step [3/7] should be printed exactly once across multiple poll ticks, got ' + $step3Count)

    # 5c. already_running flow
    $script:capturedHostLines.Clear()
    $runAlready = 'run-already-03'
    Write-SplitProgress -StateDir $tempDir -RunId $runAlready -Action 'Restart' -State 'already_running' -Message '双网卡分流已经在运行中，无需重复启动。' -Detail '现有分流保持不变。'
    $outAlready = Watch-SplitProgress -StateDir $tempDir -RunId $runAlready -Action 'Restart' -TimeoutSeconds 5 -PollIntervalMs 50 -HeartbeatSeconds 0
    Assert-True ($outAlready.state -eq 'already_running') ('Expected already_running, got ' + $outAlready.state)
    Assert-True (($script:capturedHostLines -join "`n") -match '\[提示\] 双网卡分流已经在运行中') 'Missing already_running banner'

    # 5d. failed flow
    $script:capturedHostLines.Clear()
    $runFailed = 'run-failed-04'
    Write-SplitProgress -StateDir $tempDir -RunId $runFailed -Action 'Restart' -State 'failed' -Message '分流启动未能完成。' -Detail '有线网络未连接。'
    $outFailed = Watch-SplitProgress -StateDir $tempDir -RunId $runFailed -Action 'Restart' -TimeoutSeconds 5 -PollIntervalMs 50 -HeartbeatSeconds 0
    Assert-True ($outFailed.state -eq 'failed') ('Expected failed, got ' + $outFailed.state)
    Assert-True (($script:capturedHostLines -join "`n") -match '\[失败\] 分流启动未能完成') 'Missing failed banner'

    # 5e. cancelled flow
    $script:capturedHostLines.Clear()
    $runCancel = 'run-cancel-05'
    Write-SplitProgress -StateDir $tempDir -RunId $runCancel -Action 'Restart' -State 'cancelled' -Message '启动已被手动停止操作取消。'
    $outCancel = Watch-SplitProgress -StateDir $tempDir -RunId $runCancel -Action 'Restart' -TimeoutSeconds 5 -PollIntervalMs 50 -HeartbeatSeconds 0
    Assert-True ($outCancel.state -eq 'cancelled') ('Expected cancelled, got ' + $outCancel.state)
    Assert-True (($script:capturedHostLines -join "`n") -match '\[已取消\] 启动已被手动停止操作取消') 'Missing cancelled banner'

    # 5f. Heartbeat emission while waiting, followed by done
    $script:capturedHostLines.Clear()
    $runHb = 'run-hb-06'
    $bgHb = Start-BgWriter -ArgumentList @($modulePath, $tempDir, $runHb) -ScriptBlock {
        param($mod, $dir, $rid)
        . $mod
        Start-Sleep -Milliseconds 1300
        Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Stop' -Step 4 -TotalSteps 4 -State 'done' -Message '双网卡分流已停止，网络已恢复默认状态。'
    }
    $outHb = Watch-SplitProgress -StateDir $tempDir -RunId $runHb -Action 'Stop' -TimeoutSeconds 6 -PollIntervalMs 100 -HeartbeatSeconds 1
    Stop-BgWriter -Handle $bgHb
    Assert-True ($outHb.state -eq 'done') ('Expected done after heartbeat, got ' + $outHb.state)
    Assert-True (($script:capturedHostLines -join "`n") -match '\.\.\.正在处理中，请稍候（已等待 \d+ 秒）') 'Heartbeat line was not emitted'

    # 5g. Timeout flow
    $script:capturedHostLines.Clear()
    $runTimeout = 'run-timeout-07'
    $outTimeout = Watch-SplitProgress -StateDir $tempDir -RunId $runTimeout -Action 'Stop' -TimeoutSeconds 1 -PollIntervalMs 80 -HeartbeatSeconds 0
    Assert-True ($outTimeout.state -eq 'timeout') ('Expected timeout, got ' + $outTimeout.state)
    Assert-True (($script:capturedHostLines -join "`n") -match '\[超时\] 等待后台响应超时' -and ($script:capturedHostLines -join "`n") -match '是否已停止') 'Timeout banner or Stop hint missing'

    # 5h. Early elevated process exit detection
    $script:capturedHostLines.Clear()
    $runExited = 'run-exited-08'
    $fakeExitedProc = [pscustomobject]@{ HasExited = $true }
    $outExited = Watch-SplitProgress -StateDir $tempDir -RunId $runExited -Action 'Restart' -TimeoutSeconds 10 -PollIntervalMs 50 -HeartbeatSeconds 0 -ElevatedProcess $fakeExitedProc
    Assert-True ($outExited.state -eq 'failed') ('Expected failed on early elevated exit, got ' + $outExited.state)
    Assert-True (($script:capturedHostLines -join "`n") -match '后台程序意外提前退出') 'Early exit message missing'

    # 5i. Concurrent write/read race stress test (40 rapid writes)
    $runRace = 'run-race-09'
    $bgRace = Start-BgWriter -ArgumentList @($modulePath, $tempDir, $runRace) -ScriptBlock {
        param($mod, $dir, $rid)
        . $mod
        for ($n = 1; $n -le 40; $n++) {
            $st = if ($n -eq 40) { 'done' } else { 'running' }
            Write-SplitProgress -StateDir $dir -RunId $rid -Action 'Start' -Step $n -TotalSteps 40 -State $st -Message ('并发写入 ' + $n)
            Start-Sleep -Milliseconds 12
        }
    }
    $sawRead = $false
    $raceDeadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $raceDeadline) {
        $snap = Read-SplitProgress -StateDir $tempDir
        if ($null -ne $snap -and $snap.runId -eq $runRace) {
            $sawRead = $true
            if ($snap.state -eq 'done') { break }
        }
        Start-Sleep -Milliseconds 5
    }
    Stop-BgWriter -Handle $bgRace
    $finalSnap = Read-SplitProgress -StateDir $tempDir
    Assert-True ($sawRead -and $null -ne $finalSnap -and $finalSnap.state -eq 'done' -and $finalSnap.seq -eq 40) 'Concurrent read/write failed to reach seq 40 done'

    # 5j. Reject non-rooted relative StateDir (guards against $state/$State shadowing regression)
    $relativeWriteThrown = $false
    try {
        Write-SplitProgress -StateDir 'running' -RunId 'run-rel-10' -Action 'Start' -Step 1 -TotalSteps 7 -State 'running' -Message 'should fail'
    } catch {
        $relativeWriteThrown = $true
    }
    Assert-True $relativeWriteThrown 'Write-SplitProgress must reject non-rooted relative StateDir'
    $relativeReadThrown = $false
    try {
        $null = Read-SplitProgress -StateDir 'running'
    } catch {
        $relativeReadThrown = $true
    }
    Assert-True $relativeReadThrown 'Read-SplitProgress must reject non-rooted relative StateDir'

    # 5k. AST-extracted Control.ps1 Report-Progress regression test (no $state/$State shadowing)
    $cwdTemp = Join-Path ([IO.Path]::GetTempPath()) ('appsplit-progress-cwd-' + [guid]::NewGuid().ToString('N'))
    $rpStateDir = Join-Path $tempDir 'rp-state'
    New-Item -ItemType Directory -Path $cwdTemp -Force | Out-Null
    New-Item -ItemType Directory -Path $rpStateDir -Force | Out-Null
    try {
        $ctrlTokens = $null; $ctrlErrors = $null
        $ctrlAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Control.ps1'), [ref]$ctrlTokens, [ref]$ctrlErrors)
        $rpAst = $ctrlAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Report-Progress' }, $true)
        Assert-True ($null -ne $rpAst) 'Report-Progress function not found in Control.ps1'
        . ([scriptblock]::Create($rpAst.Extent.Text))
        $script:progressStateDir = $rpStateDir
        $script:state = $rpStateDir
        $script:RunId = 'run-rp-11'
        $script:Action = 'Restart'
        $script:echoProgress = $false
        Push-Location -LiteralPath $cwdTemp
        try {
            Report-Progress -Step 3 -TotalSteps 7 -State 'running' -Message '步骤三回归'
            Report-Progress -Step 7 -TotalSteps 7 -State 'done' -Message '完成回归' -Detail '明细'
        } finally {
            Pop-Location
        }
        $rpSnap = Read-SplitProgress -StateDir $rpStateDir
        Assert-True ($null -ne $rpSnap -and $rpSnap.runId -eq 'run-rp-11' -and $rpSnap.seq -eq 2 -and $rpSnap.state -eq 'done') 'Report-Progress failed to write monotonically to $script:progressStateDir'
        Assert-True (!(Test-Path -LiteralPath (Join-Path $cwdTemp 'running'))) 'Stray relative running/ directory was created!'
        Assert-True (!(Test-Path -LiteralPath (Join-Path $cwdTemp 'done'))) 'Stray relative done/ directory was created!'
    } finally {
        Remove-Item -LiteralPath $cwdTemp -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 5l. Zero-delay burst replay (all [3/7]..[7/7] + done written before first poll tick; zero skipped steps)
    $script:capturedHostLines.Clear()
    $runBurst = 'run-burst-12'
    Write-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -Step 3 -TotalSteps 7 -State 'running' -Message '步骤三'
    Write-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -Step 4 -TotalSteps 7 -State 'running' -Message '步骤四'
    Write-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -Step 5 -TotalSteps 7 -State 'running' -Message '步骤五'
    Write-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -Step 6 -TotalSteps 7 -State 'running' -Message '步骤六' -Detail '保护细节'
    Write-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -Step 7 -TotalSteps 7 -State 'running' -Message '步骤七'
    Write-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -Step 7 -TotalSteps 7 -State 'done' -Message '双网卡分流已成功启动！' -Detail '后台持续运行'
    $outBurst = Watch-SplitProgress -StateDir $tempDir -RunId $runBurst -Action 'Restart' -TimeoutSeconds 5 -PollIntervalMs 100 -HeartbeatSeconds 0
    Assert-True ($outBurst.state -eq 'done' -and $outBurst.seq -eq 6) ('Expected burst done seq 6, got state=' + $outBurst.state + ' seq=' + $outBurst.seq)
    $burstText = $script:capturedHostLines -join "`n"
    $i3 = $burstText.IndexOf('[3/7] 步骤三')
    $i4 = $burstText.IndexOf('[4/7] 步骤四')
    $i5 = $burstText.IndexOf('[5/7] 步骤五')
    $i6 = $burstText.IndexOf('[6/7] 步骤六')
    $i7 = $burstText.IndexOf('[7/7] 步骤七')
    $iDone = $burstText.IndexOf('[完成] 双网卡分流已成功启动！')
    Assert-True ($i3 -ge 0 -and $i4 -gt $i3 -and $i5 -gt $i4 -and $i6 -gt $i5 -and $i7 -gt $i6 -and $iDone -gt $i7) ('Zero-delay burst skipped or reordered steps: ' + $burstText)

    # 5m. Stop burst + already-exited elevated process replays final [4/4] before [完成]
    $script:capturedHostLines.Clear()
    $runStopBurst = 'run-stop-burst-13'
    Write-SplitProgress -StateDir $tempDir -RunId $runStopBurst -Action 'Stop' -Step 2 -TotalSteps 4 -State 'running' -Message '通知停止'
    Write-SplitProgress -StateDir $tempDir -RunId $runStopBurst -Action 'Stop' -Step 3 -TotalSteps 4 -State 'running' -Message '关闭核心'
    Write-SplitProgress -StateDir $tempDir -RunId $runStopBurst -Action 'Stop' -Step 4 -TotalSteps 4 -State 'running' -Message '清理缓存'
    Write-SplitProgress -StateDir $tempDir -RunId $runStopBurst -Action 'Stop' -Step 4 -TotalSteps 4 -State 'done' -Message '双网卡分流已停止，网络已恢复默认状态。'
    $outStopBurst = Watch-SplitProgress -StateDir $tempDir -RunId $runStopBurst -Action 'Stop' -TimeoutSeconds 5 -PollIntervalMs 100 -HeartbeatSeconds 0 -ElevatedProcess ([pscustomobject]@{ HasExited = $true })
    Assert-True ($outStopBurst.state -eq 'done' -and $outStopBurst.seq -eq 4) 'Stop burst replay failed'
    $stopText = $script:capturedHostLines -join "`n"
    $s2 = $stopText.IndexOf('[2/4] 通知停止')
    $s3 = $stopText.IndexOf('[3/4] 关闭核心')
    $s4 = $stopText.IndexOf('[4/4] 清理缓存')
    $sDone = $stopText.IndexOf('[完成] 双网卡分流已停止')
    Assert-True ($s2 -ge 0 -and $s3 -gt $s2 -and $s4 -gt $s3 -and $sDone -gt $s4) ('Stop burst skipped or reordered steps: ' + $stopText)
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output 'PASS: UTF-8 BOM, pure-ASCII CRLF cmd wrappers, AST parse, friendly error mappings, and isolated progress watcher flows.'
