# Network identity and configuration refresh. Safe to dot-source without starting routing.
function Resolve-SplitAdapter {
    param([object[]]$Adapters, [string]$Alias, [string]$Guid)
    $candidates = @()
    if ($Guid) { $candidates = @($Adapters | Where-Object { [string]$_.InterfaceGuid -eq $Guid }) }
    if ($candidates.Count -eq 0) { $candidates = @($Adapters | Where-Object { $_.Name -eq $Alias }) }
    if ($candidates.Count -ne 1) { throw "Network adapter '$Alias' was not uniquely found. No routing changes were made." }
    return $candidates[0]
}

function Get-SplitNetworkBindings {
    param($Settings)
    $adapters = @(Get-NetAdapter)
    $bindings = @{}
    # The Windows cmdlet does not remove its implicit CimSession.
    $session = New-CimSession -ErrorAction Stop
    try {
        foreach ($role in @('wired','wifi')) {
            $alias = $Settings.($role + 'Alias')
            $guid = $Settings.($role + 'Guid')
            $adapter = Resolve-SplitAdapter -Adapters $adapters -Alias $alias -Guid $guid
            if ($adapter.Status -ne 'Up') {
                throw "Required $role adapter '$($adapter.Name)' is disconnected. Connect Ethernet and keep your chosen Wi-Fi hotspot connected, then run Enable again."
            }
            $ipConfig = Get-NetIPConfiguration -InterfaceIndex $adapter.ifIndex -CimSession $session
            $addresses = @($ipConfig.IPv4Address | Where-Object { $_.IPAddress -and $_.IPAddress -notlike '169.254.*' -and $_.IPAddress -ne '0.0.0.0' })
            $gateway = @($ipConfig.IPv4DefaultGateway | Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' })
            if ($addresses.Count -eq 0 -or $gateway.Count -eq 0) {
                throw "Required $role adapter '$($adapter.Name)' has no usable IPv4 address or gateway. Wait for network authentication/DHCP, then retry."
            }
            $dns = @($ipConfig.DNSServer | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })
            $dnsAddress = $gateway[0].NextHop
            if ($dns.Count -gt 0) { $dnsAddress = $dns[0] }
            $bindings[$role] = [pscustomobject]@{
                index=$adapter.ifIndex; alias=$adapter.Name; guid=[string]$adapter.InterfaceGuid
                ipv4=$addresses[0].IPAddress; gateway=$gateway[0].NextHop; dns=$dnsAddress
            }
        }
    } finally {
        Remove-CimSession -CimSession $session
    }
    if ($bindings.wired.index -eq $bindings.wifi.index) { throw 'Wired and Wi-Fi resolved to the same adapter; refusing to start.' }
    return $bindings
}

function Update-SplitConfigObjects {
    param($Settings, $Bindings, [object[]]$Configurations)
    foreach ($configuration in $Configurations) {
        foreach ($role in @('wired','wifi')) {
            $binding = $Bindings[$role]
            $outbound = @($configuration.outbounds | Where-Object { $_.tag -eq $role })
            if ($outbound.Count -ne 1) { throw "Expected one '$role' outbound." }
            $outbound[0].bind_interface = $binding.alias
            $outbound[0].inet4_bind_address = $binding.ipv4
            $server = @($configuration.dns.servers | Where-Object { $_.tag -eq ($role + '-dns') })
            if ($server.Count -ne 1) { throw "Expected one '$role-dns' server." }
            $server[0].bind_interface = $binding.alias
            $server[0].inet4_bind_address = $binding.ipv4
            if ($role -eq 'wired') { $server[0].server = $binding.dns }
        }
    }
    foreach ($role in @('wired','wifi')) {
        foreach ($property in @(@('Index','index'),@('Alias','alias'),@('Guid','guid'),@('IPv4','ipv4'))) {
            $Settings | Add-Member -MemberType NoteProperty -Name ($role + $property[0]) -Value $Bindings[$role].($property[1]) -Force
        }
    }
    $Settings | Add-Member -MemberType NoteProperty -Name 'wiredDns' -Value $Bindings.wired.dns -Force
}

function Test-SplitBindingsChanged {
    param($Settings, $Bindings)
    if ($Bindings.wifi.ipv4 -ne $Settings.wifiIPv4 -or $Bindings.wired.ipv4 -ne $Settings.wiredIPv4 -or
        $Bindings.wifi.index -ne $Settings.wifiIndex -or $Bindings.wired.index -ne $Settings.wiredIndex -or
        $Bindings.wifi.alias -ne $Settings.wifiAlias -or $Bindings.wired.alias -ne $Settings.wiredAlias) {
        return $true
    }
    if ($null -ne $Settings.PSObject.Properties['wiredDns'] -and $Settings.wiredDns -and
        $Bindings.wired.dns -ne $Settings.wiredDns) {
        return $true
    }
    return $false
}

function Invoke-SplitPersistentMonitorStep {
    param(
        $Settings,
        [string]$LastDegradedMessage = '',
        [switch]$FromAutoStart
    )
    try {
        $liveBindings = Get-SplitNetworkBindings -Settings $Settings
        $events = @()
        $autoStatus = $null
        if ($LastDegradedMessage) {
            $events += 'Both physical adapters recovered during persistent run.'
        }
        if (Test-SplitBindingsChanged -Settings $Settings -Bindings $liveBindings) {
            $events += 'Network addresses, indexes, aliases, or wired DNS changed during persistent run; reloading engine with refreshed bindings.'
            if ($FromAutoStart) {
                $autoStatus = @{
                    state   = 'reloading'
                    message = 'Network bindings changed; reloading persistent routing in place.'
                }
            }
            return [pscustomobject]@{
                action              = 'reload'
                lastDegradedMessage = ''
                events              = $events
                autoStatus          = $autoStatus
            }
        }
        if ($LastDegradedMessage -and $FromAutoStart) {
            $autoStatus = @{
                state   = 'running'
                message = 'Both adapters recovered; persistent routing is active.'
            }
        }
        return [pscustomobject]@{
            action              = 'continue'
            lastDegradedMessage = ''
            events              = $events
            autoStatus          = $autoStatus
        }
    } catch {
        $degradedMessage = $_.Exception.Message
        $events = @()
        $autoStatus = $null
        if ($degradedMessage -ne $LastDegradedMessage) {
            $events += ('Network degraded during persistent run (fail-closed retained): ' + $degradedMessage)
            if ($FromAutoStart) {
                $autoStatus = @{
                    state   = 'degraded'
                    message = ('Fail-closed active while waiting for network recovery: ' + $degradedMessage)
                }
            }
        }
        return [pscustomobject]@{
            action              = 'continue'
            lastDegradedMessage = $degradedMessage
            events              = $events
            autoStatus          = $autoStatus
        }
    }
}

function Remove-SplitFirewallRules {
    param([string]$Group)
    try {
        Remove-NetFirewallRule -Group $Group -ErrorAction Stop
    } catch {
        # Another controller may have removed the group during shutdown, or no rules existed.
        # Ignore only missing/not-found errors; retain permission/other cleanup errors.
        if ($_.CategoryInfo.Category -ne [System.Management.Automation.ErrorCategory]::ObjectNotFound -and
            $_.FullyQualifiedErrorId -notmatch 'Windows System Error 2,|CmdletizationQuery_NotFound') { throw }
    }
}

function Add-SplitFirewallRules {
    param(
        [string]$Group,
        [string[]]$Paths,
        [string]$InterfaceAlias,
        [switch]$HashNamed,
        [switch]$Reconcile
    )
    if ($Reconcile) { $HashNamed = $true }
    if ((!$Paths -or $Paths.Count -eq 0) -and !$Reconcile) { return 0 }
    $session = New-CimSession -ErrorAction Stop
    try {
        $existingNames = @{}
        if ($HashNamed) {
            foreach ($rule in @(Get-NetFirewallRule -Group $Group -CimSession $session -ErrorAction SilentlyContinue)) {
                $existingNames[$rule.Name] = $true
            }
        }
        $desiredNames = @{}
        $added = 0
        $i = 0
        foreach ($app in @($Paths)) {
            if ([string]::IsNullOrWhiteSpace($app)) { continue }
            $i++
            if ($HashNamed) {
                $hashInput = if ($Reconcile) { $app.ToLowerInvariant() + '|' + $InterfaceAlias } else { $app }
                $bytes = [Text.Encoding]::UTF8.GetBytes($hashInput)
                $sha = [Security.Cryptography.SHA256]::Create()
                try { $key = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').Substring(0, 16) } finally { $sha.Dispose() }
                $name = $Group + '-' + $key
                $desiredNames[$name] = $true
                if ($existingNames.ContainsKey($name)) { continue }
                $displayName = $name
            } else {
                $name = $Group + '-' + $i
                $displayName = $Group + ' app ' + $i
            }
            New-NetFirewallRule -Name $name -DisplayName $displayName -Group $Group -Direction Outbound -Action Block -Program $app -InterfaceAlias $InterfaceAlias -Profile Any -CimSession $session | Out-Null
            $added++
        }
        if ($Reconcile) {
            foreach ($staleName in @($existingNames.Keys)) {
                if (!$desiredNames.ContainsKey($staleName)) {
                    Remove-NetFirewallRule -Name $staleName -CimSession $session -ErrorAction SilentlyContinue | Out-Null
                }
            }
        }
        return $added
    } finally {
        Remove-CimSession -CimSession $session
    }
}

function Get-SplitProtectedAppPaths {
    param(
        $Settings,
        # Additional install directories. Defaults to none; production callers rely on
        # settings.json "protectedDirs" (plus the dynamic Store-package discovery below)
        # so no personal software list is hard-coded here.
        [string[]]$InstallDirs = @()
    )
    $excludedLeafNames = @(
        'unins000.exe', 'createdump.exe', 'rg.exe', 'esbuild.exe',
        'winpty-agent.exe', 'openconsole.exe', 'elevate.exe',
        'elevation_service.exe', 'elevated_tracing_service.exe',
        'dictation-ducking.exe', 'sandbox.exe', 'cursorsandbox.exe',
        'crepectl.exe', 'chrome_proxy.exe', 'chrome_pwa_launcher.exe',
        'node_repl.exe'
    )
    $paths = @()
    if ($null -ne $Settings -and $null -ne $Settings.appPaths) {
        $paths += @($Settings.appPaths)
    }
    $dirs = $InstallDirs
    if ($null -ne $Settings -and $null -ne $Settings.PSObject.Properties['protectedDirs']) {
        $dirs = @($dirs) + @($Settings.protectedDirs)
    }
    # Resolve exact Store app packages dynamically (exclude large runtime/toolchain packages like CodexPrimaryRuntime).
    $packages = @(Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -eq 'Facebook.Muse' -and $_.PackageFamilyName -eq 'Facebook.Muse_8xx8rvfyw5nnt') -or
        $_.Name -eq 'OpenAI.Codex' -or
        $_.Name -eq 'OpenAI.ChatGPT'
    })
    foreach ($package in $packages) {
        if ($package.InstallLocation -and (Test-Path -LiteralPath $package.InstallLocation -PathType Container)) {
            $paths += @(Get-ChildItem -LiteralPath $package.InstallLocation -Filter '*.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
        }
    }
    foreach ($dir in $dirs) {
        if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
            $paths += @(Get-ChildItem -LiteralPath $dir -Filter '*.exe' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
        }
    }
    $paths += @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Path -like '*\WindowsApps\OpenAI.Codex_*' -or
        $_.Path -like '*\WindowsApps\OpenAI.ChatGPT_*' -or
        $_.Path -like '*\WindowsApps\Facebook.Muse_*__8xx8rvfyw5nnt\*'
    } | Select-Object -ExpandProperty Path)
    return @($paths | Where-Object {
        if (!$_ -or !(Test-Path -LiteralPath $_ -PathType Leaf)) { return $false }
        $leaf = (Split-Path $_ -Leaf).ToLowerInvariant()
        if ($leaf -in $excludedLeafNames -or $leaf -like 'uninstall*.exe' -or $leaf -like 'unins*.exe') { return $false }
        return $true
    } | Sort-Object -Unique)
}

function Rotate-SplitLogFile {
    param([string]$Path, [long]$MaxBytes, [int]$MaxBackups = 2)
    if ($MaxBytes -le 0 -or !(Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($item.Length -le $MaxBytes) { return $false }
    for ($i = $MaxBackups; $i -ge 1; $i--) {
        $target = "$Path.$i"
        if ($i -eq $MaxBackups) {
            if (Test-Path -LiteralPath $target -PathType Leaf) { Remove-Item -LiteralPath $target -Force }
        } else {
            $next = "$Path." + ($i + 1)
            if (Test-Path -LiteralPath $target -PathType Leaf) { Move-Item -LiteralPath $target -Destination $next -Force }
        }
    }
    if ($MaxBackups -ge 1) {
        Move-Item -LiteralPath $Path -Destination "$Path.1" -Force
    } else {
        Clear-Content -LiteralPath $Path
    }
    return $true
}

function Invoke-SplitStateMaintenance {
    param(
        [string]$StateDir,
        [long]$MaxEngineLogBytes = 10MB,
        [int]$MaxEngineLogBackups = 2,
        [long]$MaxTranscriptLogBytes = 5MB,
        [int]$MaxBeforeSnapshots = 20
    )
    $result = [pscustomobject]@{
        engineLogRotated = $false
        transcriptLogRotated = $false
        prunedSnapshots = 0
        warnings = @()
    }
    if (!$StateDir -or !(Test-Path -LiteralPath $StateDir -PathType Container)) { return $result }
    try {
        $result.engineLogRotated = Rotate-SplitLogFile -Path (Join-Path $StateDir 'engine.log') -MaxBytes $MaxEngineLogBytes -MaxBackups $MaxEngineLogBackups
    } catch {
        $result.warnings += ('engine.log rotation skipped: ' + $_.Exception.Message)
    }
    try {
        $result.transcriptLogRotated = Rotate-SplitLogFile -Path (Join-Path $StateDir 'elevated-transcript.log') -MaxBytes $MaxTranscriptLogBytes -MaxBackups 1
    } catch {
        $result.warnings += ('elevated-transcript.log rotation skipped: ' + $_.Exception.Message)
    }
    try {
        if ($MaxBeforeSnapshots -ge 0) {
            $snapshots = @(Get-ChildItem -LiteralPath $StateDir -Filter 'before-*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
            if ($snapshots.Count -gt $MaxBeforeSnapshots) {
                foreach ($snap in @($snapshots | Select-Object -Skip $MaxBeforeSnapshots)) {
                    Remove-Item -LiteralPath $snap.FullName -Force
                    $result.prunedSnapshots++
                }
            }
        }
    } catch {
        $result.warnings += ('snapshot pruning skipped: ' + $_.Exception.Message)
    }
    return $result
}
