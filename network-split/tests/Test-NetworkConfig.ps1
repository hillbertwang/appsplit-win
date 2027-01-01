$ErrorActionPreference='Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'NetworkConfig.ps1')
function Assert($Condition, $Message) { if (!$Condition) { throw $Message } }
function Expect-Failure($Block, $Pattern) {
    $caught=$false
    try { & $Block } catch { $caught=$true; Assert ($_.Exception.Message -match $Pattern) $_.Exception.Message }
    Assert $caught ('Expected failure: ' + $Pattern)
}
$script:adapters=@(
    [pscustomobject]@{Name='Ethernet';ifIndex=21;Status='Up';InterfaceGuid='wired-guid'},
    [pscustomobject]@{Name='WLAN';ifIndex=22;Status='Up';InterfaceGuid='wifi-guid'}
)
function Get-NetAdapter { return $script:adapters }
$script:activeCimSession=$null
function New-CimSession($ErrorAction) {
    Assert ($null -eq $script:activeCimSession) 'A CIM session from the preceding snapshot is still open.'
    $script:activeCimSession=[object]::new()
    return $script:activeCimSession
}
function Remove-CimSession($CimSession) {
    Assert ([object]::ReferenceEquals($CimSession,$script:activeCimSession)) 'Attempted to remove a different CIM session.'
    $script:activeCimSession=$null
}
function Get-NetIPConfiguration($InterfaceIndex,$CimSession) {
    Assert ($null -ne $CimSession -and [object]::ReferenceEquals($CimSession,$script:activeCimSession)) 'IP query did not use the snapshot CIM session.'
    if ($InterfaceIndex -eq 21) { $address='192.168.50.220';$gateway='192.168.50.1' }
    elseif ($InterfaceIndex -eq 22) { $address='10.0.20.144';$gateway='10.0.20.1' }
    else { throw 'Stale interface index used.' }
    return [pscustomobject]@{IPv4Address=@([pscustomobject]@{IPAddress=$address});IPv4DefaultGateway=@([pscustomobject]@{NextHop=$gateway});DNSServer=@([pscustomobject]@{ServerAddresses=@($gateway)})}
}
$settings=[pscustomobject]@{wiredIndex=20;wifiIndex=21;wiredAlias='Ethernet';wifiAlias='WLAN';wiredIPv4='old-wired';wifiIPv4='old-wifi'}
$bindings=Get-SplitNetworkBindings -Settings $settings
Assert ($bindings.wired.index -eq 21 -and $bindings.wifi.index -eq 22) 'Did not resolve changed interface indexes.'
Assert ($bindings.wifi.ipv4 -eq '10.0.20.144') 'Did not discover new DHCP address.'
$configuration='{"outbounds":[{"tag":"wired","bind_interface":"old","inet4_bind_address":"old"},{"tag":"wifi","bind_interface":"old","inet4_bind_address":"old"}],"dns":{"servers":[{"tag":"wired-dns","server":"old","bind_interface":"old","inet4_bind_address":"old"},{"tag":"wifi-dns","server":"1.1.1.1","bind_interface":"old","inet4_bind_address":"old"}]}}' | ConvertFrom-Json
Update-SplitConfigObjects -Settings $settings -Bindings $bindings -Configurations @($configuration)
Assert ($settings.wifiIndex -eq 22 -and $settings.wifiGuid -eq 'wifi-guid') 'Settings identity refresh failed.'
Assert ($settings.wiredDns -eq '192.168.50.1') 'Wired DNS was not recorded on settings.'
Assert (!(Test-SplitBindingsChanged -Settings $settings -Bindings $bindings)) 'Identical bindings reported as changed.'
$dnsChanged = @{ wired = [pscustomobject]@{ index=21; alias='Ethernet'; guid='wired-guid'; ipv4='192.168.50.220'; dns='192.168.50.53' }; wifi = $bindings.wifi }
Assert (Test-SplitBindingsChanged -Settings $settings -Bindings $dnsChanged) 'Wired DNS-only change was not detected.'
$aliasChanged = @{ wired = [pscustomobject]@{ index=21; alias='Ethernet 2'; guid='wired-guid'; ipv4='192.168.50.220'; dns='192.168.50.1' }; wifi = $bindings.wifi }
Assert (Test-SplitBindingsChanged -Settings $settings -Bindings $aliasChanged) 'Wired alias-only change was not detected.'
Assert ($configuration.outbounds[1].inet4_bind_address -eq '10.0.20.144') 'Hotspot binding did not refresh.'
Assert ($configuration.dns.servers[0].server -eq '192.168.50.1') 'Wired resolver changed incorrectly.'
Assert ($configuration.dns.servers[1].server -eq '1.1.1.1') 'Hotspot DoH resolver was overwritten.'
# Exercise full configuration refresh (uses local split.json if present, else synthetic full config).
$toolRoot=Split-Path $PSScriptRoot -Parent
$splitPath=Join-Path $toolRoot 'split.json'
if (Test-Path -LiteralPath $splitPath -PathType Leaf) {
    $full=Get-Content -LiteralPath $splitPath -Raw -Encoding UTF8 | ConvertFrom-Json
} else {
    $full='{"outbounds":[{"tag":"wired","bind_interface":"old","inet4_bind_address":"old"},{"tag":"wifi","bind_interface":"old","inet4_bind_address":"old"}],"dns":{"servers":[{"tag":"wired-dns","server":"old","bind_interface":"old","inet4_bind_address":"old"},{"tag":"wifi-dns","server":"1.1.1.1","bind_interface":"old","inet4_bind_address":"old"}]},"route":{"rules":[{"inbound":["wired-only"],"action":"route","outbound":"wired"},{"inbound":["wifi-only"],"action":"route","outbound":"wifi"}]},"experimental":{"clash_api":{"external_controller":"127.0.0.1:37191","secret":"dummy-test-secret"}}}' | ConvertFrom-Json
}
$settingsCopy=$settings | ConvertTo-Json | ConvertFrom-Json
$originalSecret=$full.experimental.clash_api.secret
$originalRuleCount=$full.route.rules.Count
Update-SplitConfigObjects -Settings $settingsCopy -Bindings $bindings -Configurations @($full)
Assert ($full.experimental.clash_api.secret -eq $originalSecret -and $full.route.rules.Count -eq $originalRuleCount) 'Refresh altered credentials or application route rules.'
$engineBin=Join-Path $toolRoot 'vendor\sing-box-1.14.4-windows-amd64\sing-box.exe'
if ((Test-Path -LiteralPath $splitPath -PathType Leaf) -and (Test-Path -LiteralPath $engineBin -PathType Leaf)) {
    $temporary=Join-Path ([IO.Path]::GetTempPath()) ('config-regression-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        [IO.File]::WriteAllText($temporary,($full | ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
        & $engineBin check -c $temporary
        Assert ($LASTEXITCODE -eq 0) 'Refreshed full configuration failed sing-box check.'
    } finally { if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary } }
}
$script:adapters[0].Name='Renamed Ethernet'
$bindings=Get-SplitNetworkBindings -Settings $settings
Assert ($bindings.wired.alias -eq 'Renamed Ethernet') 'GUID did not preserve identity after rename.'
$script:adapters[0].Status='Disconnected'
Expect-Failure { Get-SplitNetworkBindings -Settings $settings } "wired adapter 'Renamed Ethernet' is disconnected"
$script:adapters=@($script:adapters[1])
Expect-Failure { Get-SplitNetworkBindings -Settings $settings } 'not uniquely found'
Assert ($null -eq $script:activeCimSession) 'A failed snapshot left its CIM session open.'

# Emulate batch firewall group cleanup when rules are already absent vs permission denied.
function Remove-NetFirewallRule {
    param($Group,$Name,$ErrorAction)
    $e=[Management.Automation.ErrorRecord]::new([Exception]::new('already removed'),'Windows System Error 2,Remove-NetFirewallRule',[Management.Automation.ErrorCategory]::ObjectNotFound,$Group)
    throw $e
}
Remove-SplitFirewallRules -Group 'test'
function Remove-NetFirewallRule {
    param($Group,$Name,$ErrorAction)
    $e=[Management.Automation.ErrorRecord]::new([UnauthorizedAccessException]::new('access denied'),'AccessDenied',[Management.Automation.ErrorCategory]::PermissionDenied,$Group)
    throw $e
}
Expect-Failure { Remove-SplitFirewallRules -Group 'test' } 'access denied'
Write-Output 'PASS: changed indexes, DHCP refresh, GUID rename, disconnected/missing adapters, repeated firewall cleanup, permission errors preserved.'
