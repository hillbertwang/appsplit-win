# Temporary connection preferences, saved by adapter identity and restored after TUN is up.
function Restore-SplitPreparation {
    param([string]$Root)
    $backupPath=Join-Path $Root 'state\connection-preparation.json'
    if (!(Test-Path -LiteralPath $backupPath)) { return }
    $backup=Get-Content -LiteralPath $backupPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $adapters=@(Get-NetAdapter)
    # Restore wired first, Wi-Fi last; keep the hotspot preferred for as long as possible.
    foreach ($entry in @($backup.interfaces | Sort-Object role -Descending)) {
        $adapter=Resolve-SplitAdapter -Adapters $adapters -Alias $entry.alias -Guid $entry.guid
        if ($entry.automatic -eq 'Enabled') {
            Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily $entry.family -AutomaticMetric Enabled -PolicyStore ActiveStore
        } else {
            Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily $entry.family -AutomaticMetric Disabled -InterfaceMetric $entry.metric -PolicyStore ActiveStore
        }
    }
    Remove-SplitFirewallRules -Group 'AppSplit-Prepare'
    Remove-Item -LiteralPath $backupPath
}

function Enable-SplitPreparation {
    param([string]$Root,$Settings)
    if (Get-NetAdapter -Name 'AppSplit' -ErrorAction SilentlyContinue | Where-Object {$_.Status -eq 'Up'}) {
        throw 'Routing is already active. Preparation is not needed.'
    }
    $adapters=@(Get-NetAdapter)
    $wifi=Resolve-SplitAdapter -Adapters $adapters -Alias $Settings.wifiAlias -Guid $Settings.wifiGuid
    $wired=Resolve-SplitAdapter -Adapters $adapters -Alias $Settings.wiredAlias -Guid $Settings.wiredGuid
    if ($wifi.Status -ne 'Up') { throw 'Connect your chosen Wi-Fi hotspot before preparing Ethernet.' }
    if ($wifi.ifIndex -eq $wired.ifIndex) { throw 'Wi-Fi and Ethernet must be different adapters.' }
    $wifiConfig=Get-NetIPConfiguration -InterfaceIndex $wifi.ifIndex
    if (!$wifiConfig.IPv4DefaultGateway -or !$wifiConfig.IPv4Address) { throw 'The hotspot has no usable IPv4 configuration.' }
    $backupPath=Join-Path $Root 'state\connection-preparation.json'
    if (!(Test-Path -LiteralPath $backupPath)) {
        $records=@()
        foreach ($role in @('wired','wifi')) {
            $adapter=$wired
            if ($role -eq 'wifi') { $adapter=$wifi }
            foreach ($ip in @(Get-NetIPInterface -InterfaceIndex $adapter.ifIndex)) {
                $records += @{role=$role;alias=$adapter.Name;guid=[string]$adapter.InterfaceGuid;family=$ip.AddressFamily.ToString();automatic=$ip.AutomaticMetric.ToString();metric=$ip.InterfaceMetric}
            }
        }
        @{at=(Get-Date -Format o);interfaces=$records} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $backupPath -Encoding UTF8
    }
    try {
        $paths = Get-SplitProtectedAppPaths -Settings $Settings
        Add-SplitFirewallRules -Group 'AppSplit-Prepare' -Paths $paths -InterfaceAlias $wired.Name -HashNamed | Out-Null
        foreach ($ip in @(Get-NetIPInterface -InterfaceIndex $wifi.ifIndex)) {
            Set-NetIPInterface -InterfaceIndex $wifi.ifIndex -AddressFamily $ip.AddressFamily -AutomaticMetric Disabled -InterfaceMetric 1 -PolicyStore ActiveStore
        }
        foreach ($ip in @(Get-NetIPInterface -InterfaceIndex $wired.ifIndex)) {
            Set-NetIPInterface -InterfaceIndex $wired.ifIndex -AddressFamily $ip.AddressFamily -AutomaticMetric Disabled -InterfaceMetric 5000 -PolicyStore ActiveStore
        }
        $route=@(Find-NetRoute -RemoteIPAddress '1.1.1.1' | Where-Object {$_.DestinationPrefix})
        if (!$route -or $route[0].InterfaceIndex -ne $wifi.ifIndex) { throw 'Hotspot route verification failed; do not attach Ethernet yet.' }
    } catch {
        Restore-SplitPreparation -Root $Root
        throw
    }
    return @{state='prepared';at=(Get-Date -Format o);wifi=$wifi.Name;wired=$wired.Name;message='Hotspot is preferred. Connect Ethernet, then run Enable.cmd.'}
}
