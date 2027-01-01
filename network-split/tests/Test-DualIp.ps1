$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'Check-DualIp.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (!$Condition) { throw ('ASSERTION FAILED: ' + $Message) }
}

# 1. UTF-8 BOM check on Check-DualIp.ps1 and Test-DualIp.ps1
foreach ($f in @((Join-Path $root 'Check-DualIp.ps1'), (Join-Path $PSScriptRoot 'Test-DualIp.ps1'))) {
    Assert-True (Test-Path -LiteralPath $f -PathType Leaf) ('Missing script: ' + $f)
    $bytes = [IO.File]::ReadAllBytes($f)
    Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) ('Missing UTF-8 BOM on ' + $f)
}

# 2. AST parse integrity on Check-DualIp.ps1
$tokens = $null; $parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Check-DualIp.ps1'), [ref]$tokens, [ref]$parseErrors)
Assert-True ($null -eq $parseErrors -or $parseErrors.Count -eq 0) ('Check-DualIp.ps1 parse errors: ' + (($parseErrors | ForEach-Object { $_.Message }) -join '; '))

# 3. Parse-Ping0GeoResponse (JSONP + plain text + invalid)
$ping0Wired = Parse-Ping0GeoResponse -RawText 'cb("198.51.100.10", "中国 示例省示例市电信", "AS4134", "Example Telecom", "CN")'
Assert-True ($null -ne $ping0Wired -and $ping0Wired.ip -eq '198.51.100.10' -and $ping0Wired.geo -eq '中国 示例省示例市电信' -and $ping0Wired.countryCode -eq 'CN') 'Ping0 JSONP wired parse failed'

$ping0Wifi = Parse-Ping0GeoResponse -RawText 'cb("203.0.113.20", "美国 美国 美国", "AS64512", "Example Mobile", "US");'
Assert-True ($null -ne $ping0Wifi -and $ping0Wifi.ip -eq '203.0.113.20' -and $ping0Wifi.org -eq 'Example Mobile') 'Ping0 JSONP wifi parse failed'
Assert-True ((Format-SplitGeoText -Geo $ping0Wifi.geo -Org $ping0Wifi.org) -eq '美国（Example Mobile）') 'Format-SplitGeoText dedup + org failed'

$ping0Plain = Parse-Ping0GeoResponse -RawText "198.51.100.11`n中国 北京市 联通`nAS4837`nChina Unicom"
Assert-True ($null -ne $ping0Plain -and $ping0Plain.ip -eq '198.51.100.11' -and $ping0Plain.geo -eq '中国 北京市 联通') 'Ping0 plain-text parse failed'
Assert-True ($null -eq (Parse-Ping0GeoResponse -RawText '<html>Access Denied</html>')) 'Invalid ping0 HTML must return null'

# 4. Parse-OneMsDogResponse (residential/mobile/datacenter, native/broadcast, risk, DNSBL, AI, flags)
$oneMsWiredJson = @{
    ip = '198.51.100.10'
    score = 100
    grade = 'A'
    uses = @{ ai = @{ lv = 'bad'; why = 'u_ai_region' } }
    summary = @{
        cc = 'CN'; city = 'ExampleCity'; org = 'Example Telecom'; type = 'residential'; native = $true; risk = 0
        dnsbl = @{ listed = 0; checked = 9 }
        flags = @{ proxy = @{ yes = 0 }; vpn = @{ yes = 0 }; tor = @{ yes = 0 }; relay = @{ yes = 0 }; abuser = @{ yes = 0 } }
    }
} | ConvertTo-Json -Depth 6
$mWired = Parse-OneMsDogResponse -RawInput $oneMsWiredJson
Assert-True ($null -ne $mWired -and $mWired.score -eq 100 -and $mWired.grade -eq 'A' -and $mWired.ipType -eq 'residential' -and $mWired.native -eq $true -and $mWired.dnsblListed -eq 0 -and $mWired.dnsblChecked -eq 9 -and $mWired.flags.Count -eq 0) '1ms.dog residential parse failed'

$oneMsDcJson = @{
    ip = '203.0.113.99'
    score = 42
    grade = 'D'
    uses = @{ ai = @{ lv = 'warn' } }
    summary = @{
        cc = 'US'; city = 'Los Angeles'; org = 'Example Cloud'; type = 'datacenter'; native = $false; risk = 68
        dnsbl = @{ listed = 2; checked = 9 }
        flags = @{ proxy = @{ yes = 2 }; vpn = @{ yes = 1 }; tor = @{ yes = 0 }; relay = @{ yes = 0 }; abuser = @{ yes = 1 } }
    }
} | ConvertTo-Json -Depth 6
$mDc = Parse-OneMsDogResponse -RawInput $oneMsDcJson
Assert-True ($null -ne $mDc -and $mDc.score -eq 42 -and $mDc.grade -eq 'D' -and $mDc.ipType -eq 'datacenter' -and $mDc.native -eq $false -and $mDc.risk -eq 68 -and $mDc.dnsblListed -eq 2 -and $mDc.flags.Count -eq 3 -and $mDc.aiLevel -eq 'warn') '1ms.dog datacenter + flags parse failed'

# 5. Fallback parsers: ipquery, ip-api, ipwho
$ipqJson = @{
    ip = '203.0.113.20'
    isp = @{ org = 'Example Mobile'; isp = 'Example' }
    location = @{ country = 'United States'; state = 'California'; city = 'Los Angeles' }
    risk = @{ risk_score = 5; is_mobile = $true; is_datacenter = $false; is_vpn = $false; is_proxy = $false; is_tor = $false }
} | ConvertTo-Json -Depth 6
$pIpq = Parse-IpQueryResponse -RawInput $ipqJson
Assert-True ($null -ne $pIpq -and $pIpq.score -eq 95 -and $pIpq.grade -eq 'A' -and $pIpq.ipType -eq 'mobile' -and $pIpq.risk -eq 5) 'ipquery fallback parse failed'

$ipApiJson = @{ query = '198.51.100.10'; country = '中国'; regionName = '示例省'; city = '示例市'; isp = '示例电信'; org = '' } | ConvertTo-Json
$pIpApi = Parse-FallbackGeoResponse -RawInput $ipApiJson -Provider 'ip-api'
Assert-True ($null -ne $pIpApi -and $pIpApi.ip -eq '198.51.100.10' -and $pIpApi.geo -match '中国 示例省 示例市 示例电信') 'ip-api fallback parse failed'

$ipWhoJson = @{ ip = '203.0.113.20'; country = 'United States'; region = 'California'; city = 'Los Angeles'; connection = @{ isp = 'Example' } } | ConvertTo-Json -Depth 4
$pIpWho = Parse-FallbackGeoResponse -RawInput $ipWhoJson -Provider 'ipwho'
Assert-True ($null -ne $pIpWho -and $pIpWho.ip -eq '203.0.113.20' -and $pIpWho.org -eq 'Example') 'ipwho fallback parse failed'

# 6. Merge & Format: distinct normal dual exits + zero banned jargon
$mWifi = Parse-OneMsDogResponse -RawInput (@{
    ip = '203.0.113.20'; score = 100; grade = 'A'; uses = @{ ai = @{ lv = 'good' } }
    summary = @{ cc = 'US'; city = 'Los Angeles'; org = 'Example Mobile'; type = 'mobile'; native = $true; risk = 0; dnsbl = @{ listed = 0; checked = 9 }; flags = @{} }
} | ConvertTo-Json -Depth 6)

$wiredMerged = Merge-SplitExitProbeData -Role 'wired' -Label '有线网络' -Transport 'proxy-37182' -OneMsData $mWired -Ping0Data $ping0Wired
$wifiMerged = Merge-SplitExitProbeData -Role 'wifi' -Label '手机热点' -Transport 'proxy-37183' -OneMsData $mWifi -Ping0Data $ping0Wifi
$normalRes = [pscustomobject]@{ wired = $wiredMerged; wifi = $wifiMerged; samePublicIp = $false; elapsedMs = 1200 }
$normalText = (Format-SplitDualExitLines -Result $normalRes) -join "`n"
Assert-True ($normalText -match '有线网络：198\.51\.100\.10 ｜ 中国 示例省示例市电信') 'Wired header line mismatch'
Assert-True ($normalText -match '纯净度 100/100（A级 · 原生住宅 · 风险 0% · 黑名单 0/9）') 'Wired purity line mismatch'
Assert-True ($normalText -match '手机热点：203\.0\.113\.20 ｜ 美国（Example Mobile）') 'Wifi header line mismatch'
Assert-True ($normalText -match '纯净度 100/100（A级 · 原生移动 · 风险 0% · 黑名单 0/9 · AI 可用）') 'Wifi purity line mismatch'
Assert-True ($normalText -notmatch '公网 IP 相同') 'Distinct IPs must not trigger same-IP warning'

$bannedJargon = '(?i)\b(ifIndex|CIM|TUN|MIC|DHCP|DNS|IPv4|controller\.lock|sing-box|PID)\b'
Assert-True ($normalText -notmatch $bannedJargon) ('Formatted output leaked banned jargon: ' + $normalText)

# 7. Graceful degradation: purity API fails + one exit times out
$degradedWired = Merge-SplitExitProbeData -Role 'wired' -Label '有线网络' -Ping0Data $ping0Wired
$failedWifi = Merge-SplitExitProbeData -Role 'wifi' -Label '手机热点' -ErrorMessage '检测超时或暂不可达'
$degradedText = (Format-SplitDualExitLines -Result ([pscustomobject]@{ wired = $degradedWired; wifi = $failedWifi; samePublicIp = $false })) -join "`n"
Assert-True ($degradedText -match '纯净度暂不可用' -and $degradedText -match '手机热点：检测超时或暂不可达') 'Graceful degradation output mismatch'
Assert-True ($degradedText -notmatch $bannedJargon) 'Degraded output leaked banned jargon'

# 8. Identical public IP warning
$sameWifi = Merge-SplitExitProbeData -Role 'wifi' -Label '手机热点' -OneMsData $mWired -Ping0Data $ping0Wired
$sameText = (Format-SplitDualExitLines -Result ([pscustomobject]@{ wired = $wiredMerged; wifi = $sameWifi; samePublicIp = $true })) -join "`n"
Assert-True ($sameText -match '提示：有线与热点当前公网 IP 相同') 'Same-IP warning missing'

# 9. Datacenter + broadcast + flags formatting
$dcMerged = Merge-SplitExitProbeData -Role 'wifi' -Label '手机热点' -OneMsData $mDc
$dcText = (Format-SplitDualExitLines -Result ([pscustomobject]@{ wired = $wiredMerged; wifi = $dcMerged; samePublicIp = $false })) -join "`n"
Assert-True ($dcText -match '广播机房' -and $dcText -match '黑名单 2/9' -and $dcText -match 'AI 需注意' -and $dcText -match '标记：') 'Datacenter/broadcast/flags formatting mismatch'
Assert-True ($dcText -notmatch $bannedJargon) 'Datacenter output leaked banned jargon'

# 10. wifi-only transport selection (127.0.0.1:37183 proxy vs --interface fallback vs unavailable)
$tProxy = Select-SplitWifiTransport -WifiProxyPort 37183 -WifiIPv4 '10.0.10.20' -IsProxyListening $true
Assert-True ($tProxy.mode -eq 'proxy' -and $tProxy.proxyUrl -eq 'http://127.0.0.1:37183') 'Expected proxy mode when 37183 listening'

$tIface = Select-SplitWifiTransport -WifiProxyPort 37183 -WifiIPv4 '10.0.10.20' -IsProxyListening $false
Assert-True ($tIface.mode -eq 'interface-doh' -and $tIface.interfaceIp -eq '10.0.10.20') 'Expected interface-doh fallback when 37183 not listening'

$tNone = Select-SplitWifiTransport -WifiProxyPort 37183 -WifiIPv4 '' -IsProxyListening $false
Assert-True ($tNone.mode -eq 'unavailable') 'Expected unavailable when neither proxy nor wifiIPv4 available'

Write-Output 'PASS: UTF-8 BOM, AST parse, 1ms.dog/ping0/fallback parsers, degradation, same-IP warning, transport selection, and zero-jargon formatting.'
