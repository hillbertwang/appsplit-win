param(
    [ValidateSet('Prepare','Start','Restart','Stop','Status','Validate')][string]$Action = 'Status',
    [ValidateRange(0,1440)][int]$TrialMinutes = 10,
    [switch]$FromAutoStart,
    [switch]$Interactive,
    [switch]$CheckIp,
    [string]$RunId = ''
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$state = Join-Path $root 'state'
$settings = Get-Content -LiteralPath (Join-Path $root 'settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$engine = Join-Path $root 'vendor\sing-box-1.14.4-windows-amd64\sing-box.exe'
$config = Join-Path $root 'split.json'
$pidFile = Join-Path $state 'engine-pid.json'
$group = 'AppSplit-RuleGroup'
. (Join-Path $root 'NetworkConfig.ps1')
. (Join-Path $root 'ConnectionPreparation.ps1')
. (Join-Path $root 'StartupProgress.ps1')
. (Join-Path $root 'Check-DualIp.ps1')

$script:progressStateDir = $state
$script:echoProgress = ($Interactive -and [string]::IsNullOrWhiteSpace($RunId))
function Report-Progress {
    param(
        [int]$Step = 0,
        [int]$TotalSteps = 0,
        [string]$State = 'running',
        [string]$Message,
        [string]$Detail = ''
    )
    if ([string]::IsNullOrWhiteSpace($script:RunId) -and !$script:echoProgress) { return }
    Write-SplitProgress -StateDir $script:progressStateDir -RunId $script:RunId -Action $script:Action -Step $Step -TotalSteps $TotalSteps -State $State -Message $Message -Detail $Detail -EchoToConsole:$script:echoProgress
}
function Show-SplitDualExitCheck {
    Write-Host ''
    Write-Host '正在检测双网口公网 IP、属地与纯净度（并行检测，约需几秒）...'
    try {
        $dual = Get-SplitDualExitStatus -Root $script:root
        Write-SplitDualExitBox -Result $dual
    } catch {
        Write-Host '双网口公网信息暂未获取到（不影响分流正常使用）。'
    }
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Save-Json($Path, $Data) {
    $Data | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $Path -Encoding UTF8
}
function Write-Event($Message) {
    Add-Content -LiteralPath (Join-Path $state 'lifecycle.log') -Value ((Get-Date -Format o) + ' ' + $Message) -Encoding UTF8
}
function Get-OwnedEngine {
    if (!(Test-Path -LiteralPath $pidFile)) { return $null }
    $saved = Get-Content -LiteralPath $pidFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $p = Get-Process -Id $saved.pid -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $null }
    $savedUtc = if ($saved.startedUtc -is [datetime]) {
        $saved.startedUtc.ToUniversalTime().ToString('o')
    } else {
        ([datetimeoffset]::Parse([string]$saved.startedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).UtcDateTime.ToString('o')
    }
    if ($p.StartTime.ToUniversalTime().ToString('o') -ne $savedUtc) {
        Write-Event 'Ignoring stale engine PID reused by another process; no process stopped.'
        return $null
    }
    if ($p.Path -ne $engine) {
        throw 'PID ownership mismatch; refusing to stop an unrelated process.'
    }
    return $p
}
function Stop-Split {
    param([switch]$KeepPreparation, [switch]$KeepFirewall)
    $p = Get-OwnedEngine
    if ($null -ne $p) { Stop-Process -Id $p.Id -Force; Wait-Process -Id $p.Id -Timeout 10 -ErrorAction SilentlyContinue }
    Clear-DnsClientCache
    if (!$KeepFirewall) { Remove-SplitFirewallRules -Group $group }
    if (Test-Path -LiteralPath $pidFile) { Remove-Item -LiteralPath $pidFile }
    if (!$KeepPreparation) { Restore-SplitPreparation -Root $root }
    if ($KeepFirewall) {
        Save-Json (Join-Path $state 'status.json') @{state='engine-exited-protected';at=(Get-Date -Format o)}
        Write-Event 'Engine exited unexpectedly or reloading; retained app-to-wired firewall protection; flushed DNS cache.'
    } else {
        Save-Json (Join-Path $state 'status.json') @{state='stopped';at=(Get-Date -Format o)}
        Write-Event 'Stopped; removed this tool firewall rules; flushed DNS cache.'
    }
}
function Test-SplitRunning {
    if (!(Test-Path -LiteralPath $pidFile)) { return $false }
    $saved = Get-Content -LiteralPath $pidFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $listener = Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort 37191 -State Listen -ErrorAction SilentlyContinue
    $adapter = Get-NetAdapter -Name 'AppSplit' -ErrorAction SilentlyContinue
    return ($saved.pid -in $listener.OwningProcess -and $adapter.Status -eq 'Up')
}
function Test-Configuration {
    param([switch]$Refresh)
    if ((Get-FileHash -LiteralPath $engine -Algorithm SHA256).Hash.ToLowerInvariant() -ne $settings.engineSha256) { throw 'Engine hash mismatch.' }
    $bindings = Get-SplitNetworkBindings -Settings $settings
    if ($Refresh) {
        $splitObject = Get-Content -LiteralPath $config -Raw -Encoding UTF8 | ConvertFrom-Json
        $preflightPath = Join-Path $root 'preflight.json'
        $preflightObject = Get-Content -LiteralPath $preflightPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Update-SplitConfigObjects -Settings $settings -Bindings $bindings -Configurations @($splitObject,$preflightObject)
        $utf8 = [Text.UTF8Encoding]::new($false)
        foreach ($entry in @(@($config,$splitObject),@($preflightPath,$preflightObject),@((Join-Path $root 'settings.json'),$settings))) {
            [IO.File]::WriteAllText($entry[0], ($entry[1] | ConvertTo-Json -Depth 30), $utf8)
        }
        Write-Event ('Refreshed adapter identities and DHCP addresses: wired=' + $bindings.wired.index + ', wifi=' + $bindings.wifi.index)
    }
    & $engine check -c $config
    if ($LASTEXITCODE -ne 0) { throw 'sing-box configuration check failed.' }
}

if ($Action -in @('Prepare','Start','Restart','Stop') -and !(Test-Admin)) {
    if ($Interactive) {
        $actionTitle = switch ($Action) {
            'Stop'    { '双网卡分流 · 停止进度' }
            'Prepare' { '双网卡分流 · 接线准备' }
            default   { '双网卡分流 · 启动进度' }
        }
        Initialize-SplitConsoleUtf8 -Title $actionTitle
        Write-SplitBanner -Title $actionTitle

        if ($Action -in @('Start','Restart')) {
            Write-Host '[1/7] 正在检查当前运行状态与双网卡连接...'
            if (Test-SplitRunning) {
                Write-SplitOutcomeBox -Kind 'already_running' -Headline '双网卡分流已经在运行中，无需重复启动。' -Lines @(
                    '现有分流保持不变，不会中断您当前的网络连接。',
                    '如需重新加载新配置，请先双击桌面「停止分流」，再双击「启用分流」。'
                )
                Wait-SplitConsoleClose
                exit 0
            }
            try {
                Test-Configuration
                Write-Host '      -> 正常（有线网络与手机热点均在线）'
            } catch {
                $friendly = Format-SplitFriendlyError -RawMessage $_.Exception.Message
                Write-SplitOutcomeBox -Kind 'failed' -Headline '启动前检查未通过，尚未对网络做任何改动。' -Lines @($friendly)
                Wait-SplitConsoleClose
                exit 1
            }
        } elseif ($Action -eq 'Prepare') {
            if (Test-SplitRunning) {
                Write-SplitOutcomeBox -Kind 'already_running' -Headline '双网卡分流已经在运行中，无需再执行「接线准备」。' -Lines @(
                    '当前双网卡分流已经生效，不会因为插拔网线而需要重新准备。'
                )
                Wait-SplitConsoleClose
                exit 0
            }
        }

        $newRunId = [guid]::NewGuid().ToString('N')
        $totalPreview = switch ($Action) { 'Stop' { 4 } 'Prepare' { 3 } default { 7 } }
        $uacStep = if ($Action -in @('Start','Restart')) { 2 } else { 1 }
        Write-Host ('[{0}/{1}] 正在请求管理员权限，请在系统弹窗中点击「是」...' -f $uacStep, $totalPreview)

        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'Run-Elevated.ps1') + '" -Action ' + $Action + ' -TrialMinutes ' + $TrialMinutes + ' -RunId ' + $newRunId
        $elevatedProc = $null
        try {
            $elevatedProc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments -PassThru
        } catch {
            $isCancelled = $false
            if ($_.Exception.Message -match 'canceled by the user|cancelled by the user|取消|1223') { $isCancelled = $true }
            if ($null -ne $_.Exception.InnerException -and $null -ne $_.Exception.InnerException.PSObject.Properties['NativeErrorCode'] -and $_.Exception.InnerException.NativeErrorCode -eq 1223) {
                $isCancelled = $true
            }
            if ($isCancelled) {
                Write-SplitOutcomeBox -Kind 'cancelled' -Headline '未授予管理员权限，本次操作已取消。' -Lines @(
                    '未对您的网络设置做任何改动。'
                )
                Wait-SplitConsoleClose
                exit 0
            }
            $friendlyLaunchErr = Format-SplitFriendlyError -RawMessage $_.Exception.Message
            Write-SplitOutcomeBox -Kind 'failed' -Headline '未能拉起管理员后台程序，本次操作已中止。' -Lines @($friendlyLaunchErr)
            Wait-SplitConsoleClose
            exit 1
        }

        Write-Host '      -> 已同意权限请求，正在等待后台执行...'
        $waitSec = switch ($Action) { 'Stop' { 120 } 'Prepare' { 45 } default { 95 } }
        $outcome = Watch-SplitProgress -StateDir $state -RunId $newRunId -Action $Action -TimeoutSeconds $waitSec -ElevatedProcess $elevatedProc
        if ($Action -in @('Start','Restart') -and $outcome.state -eq 'done') {
            Show-SplitDualExitCheck
        }
        Wait-SplitConsoleClose
        if ($outcome.state -in @('done','already_running','cancelled')) { exit 0 }
        exit 1
    }

    if ($Action -in @('Start','Restart') -and !(Test-SplitRunning)) {
        try { Test-Configuration }
        catch {
            Write-Output ('Cannot enable: ' + $_.Exception.Message)
            exit 1
        }
    }
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $root 'Run-Elevated.ps1') + '" -Action ' + $Action + ' -TrialMinutes ' + $TrialMinutes
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments | Out-Null
    Write-Output 'Windows elevation requested. Check state/status.json for the result.'
    exit
}
if ($Action -eq 'Status') {
    if (Test-SplitRunning) {
        Write-Output 'Network split is running (engine listener and virtual adapter verified).'
    }
    if (Test-Path -LiteralPath (Join-Path $state 'status.json')) {
        $current = Get-Content -LiteralPath (Join-Path $state 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $listener = Get-NetTCPConnection -LocalPort 37191 -State Listen -ErrorAction SilentlyContinue
        $adapter = Get-NetAdapter -Name 'AppSplit' -ErrorAction SilentlyContinue
        if ($current.state -eq 'running' -and (!$listener -or $adapter.Status -ne 'Up')) {
            Write-Output 'Not running: saved status is stale; listener/TUN missing. Use Stop.cmd to clean any remaining tool rules.'
        } elseif ($current.state -eq 'running' -or !(Test-SplitRunning)) { $current | ConvertTo-Json }
    }
    else { Write-Output 'Not started.' }
    $autoStatus=Join-Path $state 'autostart-status.json'
    if (Test-Path -LiteralPath $autoStatus) {
        $automatic=Get-Content -LiteralPath $autoStatus -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Output ('Automatic startup: ' + $automatic.state + ' - ' + $automatic.message)
    }
    if ($CheckIp) {
        Initialize-SplitConsoleUtf8
        Get-NetAdapter | Where-Object {$_.Name -in @($settings.wiredAlias,$settings.wifiAlias,'AppSplit')} | Select-Object Name,Status,ifIndex | Format-Table -AutoSize | Out-Host
        if (Test-SplitRunning) {
            Show-SplitDualExitCheck
        }
    } else {
        Get-NetAdapter | Where-Object {$_.Name -in @($settings.wiredAlias,$settings.wifiAlias,'AppSplit')} | Select-Object Name,Status,ifIndex
    }
    exit
}
if ($Action -eq 'Validate') { Test-Configuration; Write-Output 'Preflight checks passed. No system changes applied.'; exit }
if ($Action -in @('Prepare','Start','Restart','Stop')) {
    New-Item -ItemType Directory -Path $state -Force | Out-Null
}
if ($Action -eq 'Prepare') {
    if ($script:echoProgress) {
        Initialize-SplitConsoleUtf8 -Title '双网卡分流 · 接线准备'
        Write-SplitBanner -Title '双网卡分流 · 接线准备'
    }
    if (($script:echoProgress -or ![string]::IsNullOrWhiteSpace($RunId)) -and (Test-SplitRunning)) {
        $prepAlreadyLines = @(
            '当前双网卡分流已经生效，无需再执行「接线准备」。'
        )
        Report-Progress -State 'already_running' -Message '双网卡分流已经在运行中，无需再执行「接线准备」。' -Detail ($prepAlreadyLines -join "`n")
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'already_running' -Headline '双网卡分流已经在运行中，无需再执行「接线准备」。' -Lines $prepAlreadyLines
            Wait-SplitConsoleClose
        }
        exit 0
    }
    if ($script:echoProgress) {
        Report-Progress -Step 1 -TotalSteps 3 -Message '已具备管理员权限，开始执行接线准备...'
    }
    try {
        Report-Progress -Step 2 -TotalSteps 3 -Message '正在将手机热点设为优先路线，并开启插线防断保护...'
        $result = Enable-SplitPreparation -Root $root -Settings $settings
        Report-Progress -Step 3 -TotalSteps 3 -Message '正在保存状态并确认热点路线畅通...'
        Save-Json (Join-Path $state 'status.json') $result
        Write-Event 'Prepared hotspot preference before Ethernet attachment; original metrics saved.'
        $doneLines = @(
            '现在可以放心插上网线（当前仍优先走手机热点，不会轻易断线）。',
            '网线连上后，再双击桌面「启用分流」即可正式分流。'
        )
        Report-Progress -Step 3 -TotalSteps 3 -State 'done' -Message '接线准备已完成！' -Detail ($doneLines -join "`n")
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'done' -Headline '接线准备已完成！' -Lines $doneLines
            Wait-SplitConsoleClose
        } else {
            Write-Output $result.message
        }
        exit
    } catch {
        $friendly = Format-SplitFriendlyError -RawMessage $_.Exception.Message
        Report-Progress -State 'failed' -Message '接线准备未能完成。' -Detail $friendly
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'failed' -Headline '接线准备未能完成。' -Lines @($friendly)
            Wait-SplitConsoleClose
            exit 1
        }
        throw
    }
}
if ($Action -eq 'Stop') {
    if ($script:echoProgress) {
        Initialize-SplitConsoleUtf8 -Title '双网卡分流 · 停止进度'
        Write-SplitBanner -Title '双网卡分流 · 停止进度'
        Report-Progress -Step 1 -TotalSteps 4 -Message '已具备管理员权限，开始停止双网卡分流...'
    }
    try {
        Report-Progress -Step 2 -TotalSteps 4 -Message '正在通知后台分流停止并等待其退出...'
        if (!$FromAutoStart) { Set-Content -LiteralPath (Join-Path $state 'autostart-stop.flag') -Value (Get-Date -Format o) -Encoding UTF8 }
        $stopLock = $null
        try {
            for ($attempt=0; $attempt -lt 180; $attempt++) {
                try {
                    $stopLock = [IO.File]::Open((Join-Path $state 'controller.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
                    break
                } catch [System.IO.IOException] {
                    if (($_.Exception.HResult -band 0xffff) -notin @(32,33)) { throw }
                    if ($attempt -eq 10) {
                        # Older controllers do not watch the stop flag. Let their own teardown run.
                        $previous = Get-OwnedEngine
                        if ($null -ne $previous) { Stop-Process -Id $previous.Id -Force }
                    }
                    Start-Sleep -Milliseconds 500
                }
            }
            if ($null -eq $stopLock) { throw 'The controller is still stopping. Check status before retrying.' }
            Report-Progress -Step 3 -TotalSteps 4 -Message '正在关闭分流核心并清理临时保护规则...'
            Stop-Split
            Report-Progress -Step 4 -TotalSteps 4 -Message '正在清理网络缓存并恢复默认网络...'
        } finally {
            if ($null -ne $stopLock) { $stopLock.Dispose() }
        }
        $stopDoneLines = @(
            '分流核心与临时保护规则均已安全清理。',
            '如需再次开启，双击桌面「启用分流」即可。'
        )
        Report-Progress -Step 4 -TotalSteps 4 -State 'done' -Message '双网卡分流已停止，网络已恢复默认状态。' -Detail ($stopDoneLines -join "`n")
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'done' -Headline '双网卡分流已停止，网络已恢复默认状态。' -Lines $stopDoneLines
            Wait-SplitConsoleClose
        }
        exit
    } catch {
        $friendly = Format-SplitFriendlyError -RawMessage $_.Exception.Message
        Report-Progress -State 'failed' -Message '停止分流时遇到问题。' -Detail $friendly
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'failed' -Headline '停止分流时遇到问题。' -Lines @($friendly)
            Wait-SplitConsoleClose
            exit 1
        }
        throw
    }
}
if ($Action -in @('Start','Restart')) {
    if ($script:echoProgress) {
        Initialize-SplitConsoleUtf8 -Title '双网卡分流 · 启动进度'
        Write-SplitBanner -Title '双网卡分流 · 启动进度'
        Report-Progress -Step 1 -TotalSteps 7 -Message '正在检查当前运行状态与双网卡连接...'
    }
    $stopFlag=Join-Path $state 'autostart-stop.flag'
    if ($FromAutoStart -and (Test-Path -LiteralPath $stopFlag)) { throw 'Automatic startup cancelled by Stop.cmd.' }
    if (!$FromAutoStart) { Remove-Item -LiteralPath $stopFlag -ErrorAction SilentlyContinue }
}
$lockPath = Join-Path $state 'controller.lock'
$lock = $null
$owned = $false
$failure = $null
$unexpectedEngineExit = $false
$lockWaitNotified = $false
try {
    # Start and Enable share the same lock. Never stop a competing controller.
    for ($attempt=0; $attempt -lt 60; $attempt++) {
        if (Test-Path -LiteralPath $stopFlag) {
            Report-Progress -State 'cancelled' -Message '启动已被手动停止操作取消。'
            if ($script:echoProgress) {
                Write-SplitOutcomeBox -Kind 'cancelled' -Headline '启动已被手动停止操作取消。'
                Wait-SplitConsoleClose
            }
            return
        }
        if (Test-SplitRunning) {
            $alreadyLines = @(
                '现有分流保持不变，不会中断您当前的网络连接。',
                '如需重新加载新配置，请先双击桌面「停止分流」，再双击「启用分流」。'
            )
            Report-Progress -State 'already_running' -Message '双网卡分流已经在运行中，无需重复启动。' -Detail ($alreadyLines -join "`n")
            if ($script:echoProgress) {
                Write-SplitOutcomeBox -Kind 'already_running' -Headline '双网卡分流已经在运行中，无需重复启动。' -Lines $alreadyLines
                Wait-SplitConsoleClose
            } else {
                Write-Output 'Network split is already running (existing instance kept unchanged; no reload performed). To reload configuration, run Stop.cmd then Enable.cmd.'
            }
            return
        }
        try {
            $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            break
        } catch [System.IO.IOException] {
            if (($_.Exception.HResult -band 0xffff) -notin @(32,33)) { throw }
            if (!$lockWaitNotified) {
                Report-Progress -Message '检测到上一次分流操作尚未结束，正在稍等片刻...'
                $lockWaitNotified = $true
            }
            Start-Sleep -Milliseconds 500
        }
    }
    if ($null -eq $lock) {
        $lockFailDetail = '请稍等几秒后双击桌面「查看分流状态」，再决定是否重试。'
        Report-Progress -State 'failed' -Message '等待上一次分流操作结束超时。' -Detail $lockFailDetail
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'failed' -Headline '等待上一次分流操作结束超时。' -Lines @($lockFailDetail)
            Wait-SplitConsoleClose
            exit 1
        }
        Write-Output 'Another controller is still starting or stopping. Check Status.cmd.'
        return
    }
    if (Test-Path -LiteralPath $stopFlag) {
        Report-Progress -State 'cancelled' -Message '启动已被手动停止操作取消。'
        if ($script:echoProgress) {
            Write-SplitOutcomeBox -Kind 'cancelled' -Headline '启动已被手动停止操作取消。'
            Wait-SplitConsoleClose
        }
        return
    }
    if ($null -ne (Get-OwnedEngine)) { throw 'This tool is already running.' }
    if ($script:echoProgress) {
        Report-Progress -Step 2 -TotalSteps 7 -Message '已具备管理员权限，开始启动双网卡分流...'
    }
    $isInitialStart = $true
    while ($true) {
        $reloadRequested = $false
        if ($isInitialStart) {
            Report-Progress -Step 3 -TotalSteps 7 -Message '正在识别当前有线网络与手机热点，并同步分流配置...'
        }
        Test-Configuration -Refresh
        if (Get-NetAdapter -Name 'AppSplit' -ErrorAction SilentlyContinue | Where-Object {$_.Status -eq 'Up'}) { throw 'Existing AppSplit adapter detected.' }
        if ($isInitialStart) {
            Report-Progress -Step 4 -TotalSteps 7 -Message '正在清理旧状态并备份当前网络设置...'
        }
        Stop-Split -KeepPreparation -KeepFirewall
        $maint = Invoke-SplitStateMaintenance -StateDir $state
        if ($maint.engineLogRotated -or $maint.transcriptLogRotated -or $maint.prunedSnapshots -gt 0) {
            Write-Event ('State maintenance: engineLogRotated=' + $maint.engineLogRotated + ', transcriptLogRotated=' + $maint.transcriptLogRotated + ', prunedSnapshots=' + $maint.prunedSnapshots)
        }
        foreach ($warning in $maint.warnings) { Write-Event ('State maintenance warning: ' + $warning) }
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        Save-Json (Join-Path $state ('before-' + $stamp + '.json')) @{
            at=(Get-Date -Format o)
            routes=@(Get-NetRoute | Select-Object DestinationPrefix,NextHop,InterfaceIndex,RouteMetric,PolicyStore)
            dns=@(Get-DnsClientServerAddress | Select-Object InterfaceIndex,AddressFamily,ServerAddresses)
            interfaces=@(Get-NetIPInterface | Select-Object InterfaceIndex,AddressFamily,InterfaceMetric)
        }
        # These blocks protect currently installed app binaries if the engine stops unexpectedly.
        # Outbound relay sockets belong to sing-box, so selected app traffic can use the TUN.
        if ($isInitialStart) {
            Report-Progress -Step 5 -TotalSteps 7 -Message '正在设置应用保护，防止常用软件误走有线网络...'
        }
        $paths = Get-SplitProtectedAppPaths -Settings $settings
        $owned = $true
        $addedRules = Add-SplitFirewallRules -Group $group -Paths $paths -InterfaceAlias $settings.wiredAlias -HashNamed -Reconcile
        Write-Event ('Reconciled ' + @($paths).Count + ' app-to-wired firewall blocks (' + $addedRules + ' newly added).')
        # Prevent Windows MIC from downgrading sing-box.exe when hosted under a Low/Medium-IL parent directory.
        try {
            $engineAclText = (& icacls.exe $engine 2>$null) -join "`n"
            if ($engineAclText -match 'Mandatory Label\\(Low|Medium) Mandatory Level') {
                & icacls.exe $engine /setintegritylevel High 2>&1 | Out-Null
                $cronetDll = Join-Path (Split-Path $engine -Parent) 'libcronet.dll'
                if (Test-Path -LiteralPath $cronetDll -PathType Leaf) { & icacls.exe $cronetDll /setintegritylevel High 2>&1 | Out-Null }
                Write-Event 'Raised sing-box binary integrity level to High (overriding inherited Low/Medium Mandatory Label).'
            }
        } catch {
            Write-Event ('Integrity level check warning: ' + $_.Exception.Message)
        }
        if ($isInitialStart) {
            Report-Progress -Step 6 -TotalSteps 7 -Message '正在启动分流核心并建立专属网络通道（通常需要几秒）...' -Detail ('已为 ' + @($paths).Count + ' 个软件开启防误走保护')
        }
        $p = Start-Process -FilePath $engine -ArgumentList @('run','-c',('"'+$config+'"')) -WorkingDirectory $root -WindowStyle Hidden -PassThru -RedirectStandardOutput (Join-Path $state 'stdout.log') -RedirectStandardError (Join-Path $state 'stderr.log')
        $started = $p.StartTime.ToUniversalTime().ToString('o')
        Save-Json $pidFile @{pid=$p.Id;startedUtc=$started;executable=$engine}
        $startupDeadline = (Get-Date).AddSeconds(45)
        while (!(Test-SplitRunning)) {
            $p.Refresh()
            if ($p.HasExited) { throw ('Engine exited during startup. See state/stderr.log. Code: ' + $p.ExitCode) }
            if (Test-Path -LiteralPath $stopFlag) {
                Report-Progress -State 'cancelled' -Message '启动已被手动停止操作取消。'
                if ($script:echoProgress) {
                    Write-SplitOutcomeBox -Kind 'cancelled' -Headline '启动已被手动停止操作取消。'
                    Wait-SplitConsoleClose
                }
                return
            }
            if ((Get-Date) -ge $startupDeadline) { throw 'The virtual adapter and local listener were not ready within 45 seconds. See engine.log and stderr.log.' }
            Start-Sleep -Milliseconds 500
        }
        if ($isInitialStart) {
            Report-Progress -Step 7 -TotalSteps 7 -Message '专属网络通道已连通，正在刷新网络缓存并完成切换...'
        }
        Clear-DnsClientCache
        # TUN now routes traffic by application; restore physical preferences only after it is ready.
        Restore-SplitPreparation -Root $root
        $deadline = $null
        if ($TrialMinutes -gt 0) { $deadline = (Get-Date).AddMinutes($TrialMinutes) }
        $autoStop = $null
        if ($null -ne $deadline) { $autoStop=$deadline.ToString('o') }
        Save-Json (Join-Path $state 'status.json') @{state='running';pid=$p.Id;at=(Get-Date -Format o);autoStopAt=$autoStop;wired=$settings.wiredAlias;wifi=$settings.wifiAlias}
        if ($FromAutoStart) {
            Save-Json (Join-Path $state 'autostart-status.json') @{state='running';at=(Get-Date -Format o);pid=$PID;message='Started automatically; persistent routing is active.'}
        }
        Remove-Item -LiteralPath (Join-Path $state 'error.json'),(Join-Path $state 'elevated-error.txt') -ErrorAction SilentlyContinue
        Write-Event ('Started PID ' + $p.Id + '; auto-stop at ' + $autoStop)
        if ($isInitialStart) {
            $startDoneLines = @(
                ('有线网络：' + $settings.wiredAlias + '  |  手机热点：' + $settings.wifiAlias),
                '分流已在后台持续运行，关闭此窗口不会影响上网。'
            )
            Report-Progress -Step 7 -TotalSteps 7 -State 'done' -Message '双网卡分流已成功启动！' -Detail ($startDoneLines -join "`n")
            if ($script:echoProgress) {
                Write-SplitOutcomeBox -Kind 'done' -Headline '双网卡分流已成功启动！' -Lines @(
                    ('有线网络：' + $settings.wiredAlias + '  |  手机热点：' + $settings.wifiAlias),
                    '当前是在管理员窗口直接运行，请勿关闭此窗口（平时建议普通双击桌面「启用分流」即可后台静默运行）。'
                )
                Show-SplitDualExitCheck
            }
            $isInitialStart = $false
            $script:RunId = ''
        }
        $wifiWasDown = $false
        $lastDegradedMessage = ''
        $unexpectedEngineExit = $false
        while ($null -eq $deadline -or (Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 2
            $p.Refresh()
            if (!(Test-Path -LiteralPath $pidFile) -or (Test-Path -LiteralPath $stopFlag)) { break }
            if ($p.HasExited) {
                $unexpectedEngineExit = $true
                Write-Event ('Engine exited unexpectedly (exitCode=' + $p.ExitCode + '); retaining app-to-wired firewall protection until explicit stop or controlled recovery.')
                break
            }
            if ($FromAutoStart -or $TrialMinutes -eq 0) {
                $monitorStep = Invoke-SplitPersistentMonitorStep -Settings $settings -LastDegradedMessage $lastDegradedMessage -FromAutoStart:$FromAutoStart
                $lastDegradedMessage = $monitorStep.lastDegradedMessage
                foreach ($ev in $monitorStep.events) { Write-Event $ev }
                if ($null -ne $monitorStep.autoStatus) {
                    Save-Json (Join-Path $state 'autostart-status.json') @{
                        state   = $monitorStep.autoStatus.state
                        at      = (Get-Date -Format o)
                        pid     = $PID
                        message = $monitorStep.autoStatus.message
                    }
                }
                if ($monitorStep.action -eq 'reload') {
                    $reloadRequested = $true
                    break
                }
            }
            # Fail closed for both physical paths while active. Do not fall back to another interface.
            $wifiAdapter = Get-NetAdapter | Where-Object {$_.ifIndex -eq $settings.wifiIndex}
            if ($null -eq $wifiAdapter -or $wifiAdapter.Status -ne 'Up') {
                if (!$wifiWasDown) {
                    Write-Event 'Wi-Fi unavailable; Wi-Fi-bound outbound must fail, no wired fallback configured.'
                    $wifiWasDown = $true
                }
            } elseif ($wifiWasDown) {
                Write-Event 'Wi-Fi adapter returned Up.'
                $wifiWasDown = $false
            }
        }
        if (!$reloadRequested) { break }
        Stop-Split -KeepPreparation -KeepFirewall
        $owned = $false
    }
} catch {
    $failure = $_
    Write-Event ('ERROR: ' + $_.Exception.Message)
    Save-Json (Join-Path $state 'error.json') @{at=(Get-Date -Format o);message=$_.Exception.Message}
} finally {
    try {
        $retainFirewallOnExit = ($unexpectedEngineExit -or ($null -ne $failure -and !$isInitialStart))
        if ($owned) { Stop-Split -KeepPreparation:($null -ne $failure -or $unexpectedEngineExit) -KeepFirewall:$retainFirewallOnExit }
    } catch {
        if ($null -eq $failure) { $failure = $_ }
        Write-Event ('Cleanup error: ' + $_.Exception.Message)
    } finally {
        if ($null -ne $lock) { $lock.Dispose() }
    }
}
if ($null -ne $failure) {
    Save-Json (Join-Path $state 'status.json') @{state='failed';at=(Get-Date -Format o);message=$failure.Exception.Message}
    $friendlyFailure = Format-SplitFriendlyError -RawMessage $failure.Exception.Message
    $failLines = @(
        $friendlyFailure,
        '已自动清理本次未完成的改动，不会破坏您原有的网络。'
    )
    Report-Progress -State 'failed' -Message '分流启动未能完成。' -Detail ($failLines -join "`n")
    if ($script:echoProgress) {
        Write-SplitOutcomeBox -Kind 'failed' -Headline '分流启动未能完成。' -Lines $failLines
        Wait-SplitConsoleClose
        exit 1
    }
    throw $failure
}
