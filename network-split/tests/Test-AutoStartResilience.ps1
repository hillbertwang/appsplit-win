$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $toolRoot 'NetworkConfig.ps1')

function Assert($Condition, $Message) { if (!$Condition) { throw $Message } }

# 1. Persistent monitor step: FromAutoStart retains fail-closed on network drop, deduplicates logs/status, and reloads on recovery with changed bindings.
# Synthetic RFC 5737 TEST-NET addresses (not real networks).
$baseSettings = [pscustomobject]@{
    wiredIndex = 21; wiredAlias = 'Ethernet'; wiredGuid = 'wired-guid'; wiredIPv4 = '192.0.2.20'; wiredDns = '192.0.2.1'
    wifiIndex  = 22; wifiAlias  = 'WLAN';     wifiGuid  = 'wifi-guid';  wifiIPv4  = '198.51.100.14'
}
$sameBindings = @{
    wired = [pscustomobject]@{ index = 21; alias = 'Ethernet'; guid = 'wired-guid'; ipv4 = '192.0.2.20'; dns = '192.0.2.1' }
    wifi  = [pscustomobject]@{ index = 22; alias = 'WLAN';     guid = 'wifi-guid';  ipv4 = '198.51.100.14';  dns = '1.1.1.1' }
}
$changedWifiBindings = @{
    wired = $sameBindings.wired
    wifi  = [pscustomobject]@{ index = 22; alias = 'WLAN';     guid = 'wifi-guid';  ipv4 = '198.51.100.19';  dns = '1.1.1.1' }
}
$changedDnsBindings = @{
    wired = [pscustomobject]@{ index = 21; alias = 'Ethernet'; guid = 'wired-guid'; ipv4 = '192.0.2.20'; dns = '192.0.2.53' }
    wifi  = $sameBindings.wifi
}

$script:mockBindingsMode = 'same'
function Get-SplitNetworkBindings {
    param($Settings)
    switch ($script:mockBindingsMode) {
        'same'         { return $sameBindings }
        'wifi-down'    { throw "Required wifi adapter 'WLAN' is disconnected." }
        'wifi-no-dhcp' { throw "Required wifi adapter 'WLAN' has no usable IPv4 address or gateway." }
        'wifi-changed' { return $changedWifiBindings }
        'dns-changed'  { return $changedDnsBindings }
        default        { throw 'Unexpected mockBindingsMode' }
    }
}

# Steady healthy state: no spam.
$step = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage '' -FromAutoStart
Assert ($step.action -eq 'continue' -and $step.lastDegradedMessage -eq '' -and $step.events.Count -eq 0 -and $null -eq $step.autoStatus) 'Healthy steady tick should be silent.'

# Wi-Fi drops: MUST stay fail-closed (action=continue), log once, write degraded autostart status.
$script:mockBindingsMode = 'wifi-down'
$step = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $step.lastDegradedMessage -FromAutoStart
Assert ($step.action -eq 'continue') 'FromAutoStart must NOT break/teardown on Wi-Fi drop (fail-closed required).'
Assert ($step.events.Count -eq 1 -and $step.events[0] -match 'fail-closed retained') 'Degraded drop should log fail-closed event.'
Assert ($null -ne $step.autoStatus -and $step.autoStatus.state -eq 'degraded') 'Degraded drop should record degraded autostart-status.'

# Repeated tick with same outage: MUST NOT spam events or rewrite autostart-status.
$stepRepeat = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $step.lastDegradedMessage -FromAutoStart
Assert ($stepRepeat.action -eq 'continue' -and $stepRepeat.events.Count -eq 0 -and $null -eq $stepRepeat.autoStatus) 'Repeated identical outage must not spam logs or autostart-status.'
Assert ($stepRepeat.lastDegradedMessage -eq $step.lastDegradedMessage) 'LastDegradedMessage must persist across identical ticks.'

# Transition to a different degraded message: logs once and updates status.
$script:mockBindingsMode = 'wifi-no-dhcp'
$stepDhcp = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $stepRepeat.lastDegradedMessage -FromAutoStart
Assert ($stepDhcp.action -eq 'continue' -and $stepDhcp.events.Count -eq 1 -and $null -ne $stepDhcp.autoStatus -and $stepDhcp.autoStatus.state -eq 'degraded') 'New degraded reason should record once.'

# Both adapters recover with unchanged bindings: stay running without reload, clear degraded state, restore running autostart status.
$script:mockBindingsMode = 'same'
$stepRecovered = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $stepDhcp.lastDegradedMessage -FromAutoStart
Assert ($stepRecovered.action -eq 'continue' -and $stepRecovered.lastDegradedMessage -eq '') 'Unchanged recovery should continue without reload.'
Assert ($stepRecovered.events.Count -eq 1 -and $stepRecovered.events[0] -match 'recovered') 'Unchanged recovery should log recovery event.'
Assert ($null -ne $stepRecovered.autoStatus -and $stepRecovered.autoStatus.state -eq 'running') 'Unchanged recovery should restore autostart-status to running.'

# Subsequent healthy tick is silent again.
$stepAfter = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $stepRecovered.lastDegradedMessage -FromAutoStart
Assert ($stepAfter.action -eq 'continue' -and $stepAfter.events.Count -eq 0 -and $null -eq $stepAfter.autoStatus) 'Post-recovery steady tick should be silent.'

# Wi-Fi drops, then recovers with changed IP: must request in-place reload.
$script:mockBindingsMode = 'wifi-down'
$stepDrop2 = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage '' -FromAutoStart
$script:mockBindingsMode = 'wifi-changed'
$stepReload = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $stepDrop2.lastDegradedMessage -FromAutoStart
Assert ($stepReload.action -eq 'reload' -and $stepReload.lastDegradedMessage -eq '') 'Recovery with changed IP must trigger in-place reload.'
Assert ($stepReload.events.Count -eq 2 -and $stepReload.events[0] -match 'recovered' -and $stepReload.events[1] -match 'reloading') 'Reload after recovery should emit recovery and reload events.'
Assert ($null -ne $stepReload.autoStatus -and $stepReload.autoStatus.state -eq 'reloading') 'FromAutoStart reload should update autostart-status to reloading.'

# Live wired DNS change also triggers reload.
$script:mockBindingsMode = 'dns-changed'
$stepDnsReload = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage '' -FromAutoStart
Assert ($stepDnsReload.action -eq 'reload' -and $null -ne $stepDnsReload.autoStatus -and $stepDnsReload.autoStatus.state -eq 'reloading') 'Wired DNS change must trigger reload.'

# 2. Manual persistent mode (without -FromAutoStart) shares fail-closed + reload behavior without touching autostart-status.
$script:mockBindingsMode = 'wifi-down'
$manualDrop = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage ''
Assert ($manualDrop.action -eq 'continue' -and $manualDrop.events.Count -eq 1 -and $null -eq $manualDrop.autoStatus) 'Manual persistent drop should stay fail-closed without autostart-status.'
$script:mockBindingsMode = 'wifi-changed'
$manualReload = Invoke-SplitPersistentMonitorStep -Settings $baseSettings -LastDegradedMessage $manualDrop.lastDegradedMessage
Assert ($manualReload.action -eq 'reload' -and $null -eq $manualReload.autoStatus) 'Manual persistent recovery with changed bindings should reload without autostart-status.'

# 3. Static AST + wiring check for Control.ps1, AutoStart.ps1, and Configure-AutoStart.ps1.
foreach ($rel in @('Control.ps1', 'AutoStart.ps1', 'Configure-AutoStart.ps1')) {
    $tokens = $null; $parseErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $toolRoot $rel), [ref]$tokens, [ref]$parseErrors)
    Assert ($parseErrors.Count -eq 0) ("Parse errors in " + $rel + ": " + ($parseErrors -join '; '))
}
$controlSrc = Get-Content -LiteralPath (Join-Path $toolRoot 'Control.ps1') -Raw -Encoding UTF8
Assert ($controlSrc -match 'if \(\$FromAutoStart -or \$TrialMinutes -eq 0\)') 'Control.ps1 must unify FromAutoStart with persistent fail-closed monitoring.'
Assert ($controlSrc -match 'Invoke-SplitPersistentMonitorStep') 'Control.ps1 must invoke Invoke-SplitPersistentMonitorStep.'
Assert ($controlSrc -match 'if \(!\(Test-Path -LiteralPath \$pidFile\) -or \(Test-Path -LiteralPath \$stopFlag\)\) \{ break \}') 'Control.ps1 must exit cleanly on explicit stopFlag or missing pidFile.'
Assert ($controlSrc -match 'if \(\$p\.HasExited\)\s*\{\s*\$unexpectedEngineExit = \$true') 'Control.ps1 must distinguish unexpected engine crash from explicit stop.'
Assert ($controlSrc -match 'Stop-Split -KeepPreparation:\(\$null -ne \$failure -or \$unexpectedEngineExit\) -KeepFirewall:\$retainFirewallOnExit') 'Control.ps1 finally must retain firewall protection on unexpected engine exit or failed reload.'
Assert ($controlSrc -match 'Add-SplitFirewallRules -Group \$group -Paths \$paths -InterfaceAlias \$settings\.wiredAlias -HashNamed -Reconcile') 'Control.ps1 must reconcile retained firewall rules instead of recreating duplicate sequential names.'
Assert ($controlSrc -match 'if \(!\$KeepFirewall\) \{ Remove-SplitFirewallRules -Group \$group \}') 'Stop-Split must preserve firewall rules when -KeepFirewall is set.'
Assert ($controlSrc -match 'Stop-Split -KeepPreparation -KeepFirewall') 'In-place reload must retain firewall protection across restart.'
Assert ($controlSrc -notmatch 'Network no longer ready:') 'Control.ps1 must not retain the old FromAutoStart teardown-on-drop branch.'

# 3b. Reconcile firewall rules: idempotent reload (no duplicate-name throw) + interface alias change adds new rule before pruning stale rule.
$script:fwStore = @{ 'test-grp-1' = 'legacy-seq' }
$script:fwOps = @()
function New-CimSession { param($ErrorAction); return [object]::new() }
function Remove-CimSession { param($CimSession); }
function Get-NetFirewallRule {
    param($Group, $CimSession, $ErrorAction)
    return @($script:fwStore.Keys | ForEach-Object { [pscustomobject]@{ Name = $_ } })
}
function New-NetFirewallRule {
    param($Name, $DisplayName, $Group, $Direction, $Action, $Program, $InterfaceAlias, $Profile, $CimSession)
    if ($script:fwStore.ContainsKey($Name)) { throw "Duplicate firewall rule name: $Name" }
    $script:fwStore[$Name] = "$Program|$InterfaceAlias"
    $script:fwOps += "ADD:$Name"
}
function Remove-NetFirewallRule {
    param($Name, $CimSession, $ErrorAction)
    $null = $script:fwStore.Remove($Name)
    $script:fwOps += "DEL:$Name"
}
$added1 = Add-SplitFirewallRules -Group 'test-grp' -Paths @('C:\Apps\A.exe','C:\Apps\B.exe') -InterfaceAlias 'Ethernet' -HashNamed -Reconcile
Assert ($added1 -eq 2 -and $script:fwStore.Count -eq 2 -and !$script:fwStore.ContainsKey('test-grp-1')) 'Initial reconcile should add 2 hashed rules and prune legacy sequential rule.'
Assert ($script:fwOps[0] -like 'ADD:*' -and $script:fwOps[1] -like 'ADD:*' -and $script:fwOps[2] -eq 'DEL:test-grp-1') 'Reconcile must add desired rules before pruning stale ones.'
# Repeat reconcile on retained rules: must succeed with 0 adds and 0 deletes.
$script:fwOps = @()
$added2 = Add-SplitFirewallRules -Group 'test-grp' -Paths @('C:\Apps\A.exe','C:\Apps\B.exe') -InterfaceAlias 'Ethernet' -HashNamed -Reconcile
Assert ($added2 -eq 0 -and $script:fwOps.Count -eq 0 -and $script:fwStore.Count -eq 2) 'Repeated reconcile on retained rules must be a zero-gap no-op.'
# Interface alias change: must add new-alias rules first, then remove old-alias rules.
$script:fwOps = @()
$added3 = Add-SplitFirewallRules -Group 'test-grp' -Paths @('C:\Apps\A.exe') -InterfaceAlias 'Ethernet 2' -HashNamed -Reconcile
Assert ($added3 -eq 1 -and $script:fwStore.Count -eq 1 -and $script:fwOps[0] -like 'ADD:*' -and $script:fwOps[1] -like 'DEL:*') 'Alias change reconcile must add new rule before pruning old rules.'

# 4. Fresh-checkout (no state/ directory) behavioral tests for AutoStart.ps1 and Configure-AutoStart.ps1.
$tmpRoot = Join-Path $toolRoot ('state\autostart-resilience-test-' + [guid]::NewGuid().ToString('N'))
$freshAuto = Join-Path $tmpRoot 'fresh-autostart'
$freshCfg = Join-Path $tmpRoot 'fresh-configure'
New-Item -ItemType Directory -Path $freshAuto, $freshCfg -Force | Out-Null

try {
    # 4a. AutoStart.ps1 creates missing state/ dir before lock & status write.
    Copy-Item -LiteralPath (Join-Path $toolRoot 'AutoStart.ps1') -Destination $freshAuto
    Copy-Item -LiteralPath (Join-Path $toolRoot 'NetworkConfig.ps1') -Destination $freshAuto
    Assert (!(Test-Path -LiteralPath (Join-Path $freshAuto 'state'))) 'Precondition failed: fresh-autostart/state should not exist.'

    $autoRunner = {
        param($ScriptPath)
        function Get-NetTCPConnection { param($LocalPort, $State, $ErrorAction); return [pscustomobject]@{ LocalPort = 37191 } }
        function Get-NetAdapter { param($Name, $ErrorAction); return [pscustomobject]@{ Name = 'AppSplit'; Status = 'Up' } }
        & $ScriptPath
    }
    & $autoRunner (Join-Path $freshAuto 'AutoStart.ps1')

    $autoStateDir = Join-Path $freshAuto 'state'
    Assert (Test-Path -LiteralPath $autoStateDir -PathType Container) 'AutoStart.ps1 did not create missing state directory.'
    Assert (Test-Path -LiteralPath (Join-Path $autoStateDir 'autostart.lock') -PathType Leaf) 'AutoStart.ps1 did not create autostart.lock.'
    $autoStatusFile = Join-Path $autoStateDir 'autostart-status.json'
    Assert (Test-Path -LiteralPath $autoStatusFile -PathType Leaf) 'AutoStart.ps1 did not write autostart-status.json.'
    $autoStatusObj = Get-Content -LiteralPath $autoStatusFile -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert ($autoStatusObj.state -eq 'already-running') ("Unexpected AutoStart status: " + $autoStatusObj.state)

    # 4b. Configure-AutoStart.ps1 creates missing state/ dir on -Remove and on catch error logging.
    $cfgSource = Get-Content -LiteralPath (Join-Path $toolRoot 'Configure-AutoStart.ps1') -Raw -Encoding UTF8
    $cfgTestSource = $cfgSource -replace '\$admin=\(\[Security\.Principal\.WindowsPrincipal\]::new\(\$identity\)\)\.IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\)', '$admin=$true'
    Assert ($cfgTestSource -ne $cfgSource) 'Failed to patch admin check in isolated Configure-AutoStart test copy.'
    $cfgTestPath = Join-Path $freshCfg 'Configure-AutoStart.ps1'
    [IO.File]::WriteAllText($cfgTestPath, $cfgTestSource, [Text.UTF8Encoding]::new($false))
    Assert (!(Test-Path -LiteralPath (Join-Path $freshCfg 'state'))) 'Precondition failed: fresh-configure/state should not exist.'

    $cfgRemoveRunner = {
        param($ScriptPath)
        function Get-ScheduledTask { param($TaskName, $ErrorAction); return $null }
        function Unregister-ScheduledTask { param($TaskName, $Confirm); }
        & $ScriptPath -Remove
    }
    & $cfgRemoveRunner $cfgTestPath

    $cfgStateDir = Join-Path $freshCfg 'state'
    Assert (Test-Path -LiteralPath $cfgStateDir -PathType Container) 'Configure-AutoStart.ps1 -Remove did not create missing state directory.'
    Assert (Test-Path -LiteralPath (Join-Path $cfgStateDir 'autostart-stop.flag') -PathType Leaf) 'Configure-AutoStart.ps1 -Remove did not create autostart-stop.flag.'
    $installJson = Get-Content -LiteralPath (Join-Path $cfgStateDir 'autostart-install.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert ($installJson.enabled -eq $false) 'Configure-AutoStart.ps1 -Remove did not write enabled=false to autostart-install.json.'

    # Remove state/ again and force catch block (missing AutoStartHidden.vbs) to verify error log creation without state/ dir failure.
    Remove-Item -LiteralPath $cfgStateDir -Recurse -Force
    Assert (!(Test-Path -LiteralPath $cfgStateDir)) 'Failed to clear fresh-configure/state for catch test.'
    $caughtMissingLauncher = $false
    try {
        $cfgFailRunner = {
            param($ScriptPath)
            function Get-ScheduledTask { param($TaskName, $ErrorAction); return $null }
            & $ScriptPath
        }
        & $cfgFailRunner $cfgTestPath
    } catch {
        if ($_.Exception.Message -match 'Hidden startup launcher is missing') { $caughtMissingLauncher = $true }
        else { throw }
    }
    Assert $caughtMissingLauncher 'Configure-AutoStart.ps1 should throw missing launcher error after writing install error log.'
    Assert (Test-Path -LiteralPath (Join-Path $cfgStateDir 'autostart-install-error.txt') -PathType Leaf) 'Configure-AutoStart.ps1 catch block did not create state/autostart-install-error.txt.'

    Write-Output 'PASS: FromAutoStart fail-closed + dedup + recovery reload, Control.ps1 AST/wiring, AutoStart & Configure-AutoStart fresh-checkout state dir creation.'
} finally {
    if (Test-Path -LiteralPath $tmpRoot) { Remove-Item -LiteralPath $tmpRoot -Recurse -Force }
}
