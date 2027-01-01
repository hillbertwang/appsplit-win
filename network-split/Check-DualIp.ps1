param(
    [switch]$Json,
    [int]$TimeoutSeconds = 8,
    [int]$WiredProxyPort = 37182,
    [int]$WifiProxyPort = 37183,
    [string]$SettingsPath = ''
)

# Dual-NIC public IP, Chinese geolocation, and IP purity checker for AppSplit.
# Safe to dot-source without executing any network requests.
# Never logs or persists real public IPs to disk; display live in console only.

function Format-SplitGeoText {
    param([string]$Geo, [string]$Org = '')
    $cleanGeo = ''
    if (![string]::IsNullOrWhiteSpace($Geo)) {
        $tokens = @($Geo.Trim() -split '\s+' | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
        $dedup = New-Object System.Collections.Generic.List[string]
        foreach ($tok in $tokens) {
            if ($dedup.Count -eq 0 -or $dedup[$dedup.Count - 1] -ne $tok) {
                $dedup.Add($tok)
            }
        }
        $cleanGeo = ($dedup -join ' ').Trim()
    }
    $cleanOrg = if ([string]::IsNullOrWhiteSpace($Org)) { '' } else { $Org.Trim() }
    if ($cleanGeo -and $cleanOrg) {
        if ($cleanGeo -match [regex]::Escape($cleanOrg) -or $cleanGeo.Length -ge 12) {
            return $cleanGeo
        }
        return ($cleanGeo + '（' + $cleanOrg + '）')
    }
    if ($cleanGeo) { return $cleanGeo }
    if ($cleanOrg) { return $cleanOrg }
    return ''
}

function Parse-Ping0GeoResponse {
    param([string]$RawText)
    if ([string]::IsNullOrWhiteSpace($RawText)) { return $null }
    $text = $RawText.Trim()

    # JSONP format: cb("1.2.3.4", "中国 ...", "AS4134", "Org", "CN")
    if ($text -match '^[A-Za-z_][A-Za-z0-9_]*\((.*)\)\s*;?\s*$') {
        $inner = $Matches[1].Trim()
        try {
            $arr = ('[' + $inner + ']') | ConvertFrom-Json
            if ($null -ne $arr -and $arr.Count -ge 2) {
                $ip = [string]$arr[0]
                if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -and $ip -notmatch ':') { return $null }
                return [pscustomobject]@{
                    ip          = $ip.Trim()
                    geo         = if ($arr.Count -ge 2) { ([string]$arr[1]).Trim() } else { '' }
                    asn         = if ($arr.Count -ge 3) { ([string]$arr[2]).Trim() } else { '' }
                    org         = if ($arr.Count -ge 4) { ([string]$arr[3]).Trim() } else { '' }
                    countryCode = if ($arr.Count -ge 5) { ([string]$arr[4]).Trim() } else { '' }
                    source      = 'ping0.cc'
                }
            }
        } catch {
            return $null
        }
    }

    # Plain-text /geo format (4 lines: IP, geo, ASN, org)
    $lines = @($text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    if ($lines.Count -ge 2 -and ($lines[0] -match '^\d{1,3}(\.\d{1,3}){3}$' -or $lines[0] -match ':')) {
        return [pscustomobject]@{
            ip          = $lines[0]
            geo         = $lines[1]
            asn         = if ($lines.Count -ge 3) { $lines[2] } else { '' }
            org         = if ($lines.Count -ge 4) { $lines[3] } else { '' }
            countryCode = ''
            source      = 'ping0.cc'
        }
    }
    return $null
}

function Parse-OneMsDogResponse {
    param([object]$RawInput)
    if ($null -eq $RawInput) { return $null }
    $obj = $RawInput
    if ($RawInput -is [string]) {
        if ([string]::IsNullOrWhiteSpace($RawInput)) { return $null }
        try { $obj = $RawInput | ConvertFrom-Json } catch { return $null }
    }
    if ($null -eq $obj -or [string]::IsNullOrWhiteSpace([string]$obj.ip)) { return $null }

    $summary = if ($null -ne $obj.PSObject.Properties['summary']) { $obj.summary } else { $null }
    $uses = if ($null -ne $obj.PSObject.Properties['uses']) { $obj.uses } else { $null }

    $score = $null
    if ($null -ne $obj.PSObject.Properties['score'] -and $null -ne $obj.score) {
        try { $score = [int][Math]::Round([double]$obj.score) } catch { $score = $null }
    }
    $grade = if ($null -ne $obj.PSObject.Properties['grade'] -and $null -ne $obj.grade) { ([string]$obj.grade).Trim().ToUpperInvariant() } else { '' }

    $ipType = ''
    $native = $null
    $risk = $null
    $dnsblListed = $null
    $dnsblChecked = $null
    $cc = ''
    $city = ''
    $org = ''
    $flags = New-Object System.Collections.Generic.List[string]

    if ($null -ne $summary) {
        if ($null -ne $summary.PSObject.Properties['type'] -and $null -ne $summary.type) {
            $ipType = ([string]$summary.type).Trim().ToLowerInvariant()
        }
        if ($null -ne $summary.PSObject.Properties['native'] -and $null -ne $summary.native) {
            $native = [bool]$summary.native
        }
        if ($null -ne $summary.PSObject.Properties['risk'] -and $null -ne $summary.risk) {
            try { $risk = [int][Math]::Round([double]$summary.risk) } catch { $risk = $null }
        }
        if ($null -ne $summary.PSObject.Properties['dnsbl'] -and $null -ne $summary.dnsbl) {
            if ($null -ne $summary.dnsbl.PSObject.Properties['listed'] -and $null -ne $summary.dnsbl.listed) {
                try { $dnsblListed = [int]$summary.dnsbl.listed } catch { }
            }
            if ($null -ne $summary.dnsbl.PSObject.Properties['checked'] -and $null -ne $summary.dnsbl.checked) {
                try { $dnsblChecked = [int]$summary.dnsbl.checked } catch { }
            }
        }
        if ($null -ne $summary.PSObject.Properties['cc'] -and $null -ne $summary.cc) { $cc = ([string]$summary.cc).Trim() }
        if ($null -ne $summary.PSObject.Properties['city'] -and $null -ne $summary.city) { $city = ([string]$summary.city).Trim() }
        if ($null -ne $summary.PSObject.Properties['org'] -and $null -ne $summary.org) { $org = ([string]$summary.org).Trim() }

        if ($null -ne $summary.PSObject.Properties['flags'] -and $null -ne $summary.flags) {
            $flagMap = @(
                @('proxy', '代理'),
                @('vpn', '加密通道'),
                @('tor', '匿名节点'),
                @('relay', '中继'),
                @('abuser', '滥用记录')
            )
            foreach ($entry in $flagMap) {
                $prop = $summary.flags.PSObject.Properties[$entry[0]]
                if ($null -ne $prop -and $null -ne $prop.Value -and $null -ne $prop.Value.PSObject.Properties['yes']) {
                    try {
                        if ([int]$prop.Value.yes -gt 0) { $flags.Add($entry[1]) }
                    } catch { }
                }
            }
        }
    }

    $aiLevel = ''
    if ($null -ne $uses -and $null -ne $uses.PSObject.Properties['ai'] -and $null -ne $uses.ai -and $null -ne $uses.ai.PSObject.Properties['lv']) {
        $aiLevel = ([string]$uses.ai.lv).Trim().ToLowerInvariant()
    }

    return [pscustomobject]@{
        ip           = ([string]$obj.ip).Trim()
        score        = $score
        grade        = $grade
        ipType       = $ipType
        native       = $native
        risk         = $risk
        dnsblListed  = $dnsblListed
        dnsblChecked = $dnsblChecked
        aiLevel      = $aiLevel
        flags        = @($flags.ToArray())
        countryCode  = $cc
        city         = $city
        org          = $org
        source       = '1ms.dog'
    }
}

function Parse-IpQueryResponse {
    param([object]$RawInput)
    if ($null -eq $RawInput) { return $null }
    $obj = $RawInput
    if ($RawInput -is [string]) {
        if ([string]::IsNullOrWhiteSpace($RawInput)) { return $null }
        try { $obj = $RawInput | ConvertFrom-Json } catch { return $null }
    }
    if ($null -eq $obj -or [string]::IsNullOrWhiteSpace([string]$obj.ip)) { return $null }

    $riskObj = if ($null -ne $obj.PSObject.Properties['risk']) { $obj.risk } else { $null }
    $locObj = if ($null -ne $obj.PSObject.Properties['location']) { $obj.location } else { $null }
    $ispObj = if ($null -ne $obj.PSObject.Properties['isp']) { $obj.isp } else { $null }

    $risk = $null
    $score = $null
    $grade = ''
    $ipType = ''
    $flags = New-Object System.Collections.Generic.List[string]

    if ($null -ne $riskObj) {
        if ($null -ne $riskObj.PSObject.Properties['risk_score'] -and $null -ne $riskObj.risk_score) {
            try {
                $risk = [int][Math]::Round([double]$riskObj.risk_score)
                $score = [Math]::Max(0, [Math]::Min(100, 100 - $risk))
                $grade = if ($score -ge 90) { 'A' } elseif ($score -ge 75) { 'B' } elseif ($score -ge 60) { 'C' } elseif ($score -ge 40) { 'D' } else { 'F' }
            } catch { }
        }
        if ($null -ne $riskObj.PSObject.Properties['is_mobile'] -and [bool]$riskObj.is_mobile) {
            $ipType = 'mobile'
        } elseif ($null -ne $riskObj.PSObject.Properties['is_datacenter'] -and [bool]$riskObj.is_datacenter) {
            $ipType = 'datacenter'
        } else {
            $ipType = 'residential'
        }
        if ($null -ne $riskObj.PSObject.Properties['is_proxy'] -and [bool]$riskObj.is_proxy) { $flags.Add('代理') }
        if ($null -ne $riskObj.PSObject.Properties['is_vpn'] -and [bool]$riskObj.is_vpn) { $flags.Add('加密通道') }
        if ($null -ne $riskObj.PSObject.Properties['is_tor'] -and [bool]$riskObj.is_tor) { $flags.Add('匿名节点') }
    }

    $geoParts = New-Object System.Collections.Generic.List[string]
    if ($null -ne $locObj) {
        foreach ($k in @('country', 'state', 'city')) {
            if ($null -ne $locObj.PSObject.Properties[$k] -and ![string]::IsNullOrWhiteSpace([string]$locObj.$k)) {
                $geoParts.Add(([string]$locObj.$k).Trim())
            }
        }
    }
    $org = ''
    if ($null -ne $ispObj) {
        if ($null -ne $ispObj.PSObject.Properties['org'] -and ![string]::IsNullOrWhiteSpace([string]$ispObj.org)) { $org = ([string]$ispObj.org).Trim() }
        elseif ($null -ne $ispObj.PSObject.Properties['isp'] -and ![string]::IsNullOrWhiteSpace([string]$ispObj.isp)) { $org = ([string]$ispObj.isp).Trim() }
    }

    return [pscustomobject]@{
        ip           = ([string]$obj.ip).Trim()
        score        = $score
        grade        = $grade
        ipType       = $ipType
        native       = $null
        risk         = $risk
        dnsblListed  = $null
        dnsblChecked = $null
        aiLevel      = ''
        flags        = @($flags.ToArray())
        geo          = ($geoParts -join ' ')
        org          = $org
        source       = 'ipquery'
    }
}

function Parse-FallbackGeoResponse {
    param([object]$RawInput, [string]$Provider = 'ip-api')
    if ($null -eq $RawInput) { return $null }
    $obj = $RawInput
    if ($RawInput -is [string]) {
        if ([string]::IsNullOrWhiteSpace($RawInput)) { return $null }
        try { $obj = $RawInput | ConvertFrom-Json } catch { return $null }
    }
    if ($null -eq $obj) { return $null }

    if ($Provider -eq 'ip-api') {
        $ip = if ($null -ne $obj.PSObject.Properties['query']) { ([string]$obj.query).Trim() } else { '' }
        if ([string]::IsNullOrWhiteSpace($ip)) { return $null }
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($k in @('country', 'regionName', 'city', 'isp')) {
            if ($null -ne $obj.PSObject.Properties[$k] -and ![string]::IsNullOrWhiteSpace([string]$obj.$k)) {
                $parts.Add(([string]$obj.$k).Trim())
            }
        }
        $org = if ($null -ne $obj.PSObject.Properties['org']) { ([string]$obj.org).Trim() } else { '' }
        return [pscustomobject]@{
            ip     = $ip
            geo    = ($parts -join ' ')
            org    = $org
            source = 'ip-api'
        }
    }

    # ipwho.is
    $ip = if ($null -ne $obj.PSObject.Properties['ip']) { ([string]$obj.ip).Trim() } else { '' }
    if ([string]::IsNullOrWhiteSpace($ip)) { return $null }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($k in @('country', 'region', 'city')) {
        if ($null -ne $obj.PSObject.Properties[$k] -and ![string]::IsNullOrWhiteSpace([string]$obj.$k)) {
            $parts.Add(([string]$obj.$k).Trim())
        }
    }
    $org = ''
    if ($null -ne $obj.PSObject.Properties['connection'] -and $null -ne $obj.connection) {
        if ($null -ne $obj.connection.PSObject.Properties['isp'] -and ![string]::IsNullOrWhiteSpace([string]$obj.connection.isp)) {
            $org = ([string]$obj.connection.isp).Trim()
        } elseif ($null -ne $obj.connection.PSObject.Properties['org'] -and ![string]::IsNullOrWhiteSpace([string]$obj.connection.org)) {
            $org = ([string]$obj.connection.org).Trim()
        }
    }
    return [pscustomobject]@{
        ip     = $ip
        geo    = ($parts -join ' ')
        org    = $org
        source = 'ipwho'
    }
}

function Merge-SplitExitProbeData {
    param(
        [ValidateSet('wired','wifi')][string]$Role,
        [string]$Label,
        [string]$Transport = '',
        [object]$OneMsData = $null,
        [object]$Ping0Data = $null,
        [object]$IpQueryData = $null,
        [object]$FallbackGeoData = $null,
        [string]$ErrorMessage = ''
    )
    $purity = if ($null -ne $OneMsData) { $OneMsData } elseif ($null -ne $IpQueryData) { $IpQueryData } else { $null }

    $ip = ''
    if ($null -ne $Ping0Data -and ![string]::IsNullOrWhiteSpace($Ping0Data.ip)) { $ip = $Ping0Data.ip }
    elseif ($null -ne $OneMsData -and ![string]::IsNullOrWhiteSpace($OneMsData.ip)) { $ip = $OneMsData.ip }
    elseif ($null -ne $FallbackGeoData -and ![string]::IsNullOrWhiteSpace($FallbackGeoData.ip)) { $ip = $FallbackGeoData.ip }
    elseif ($null -ne $IpQueryData -and ![string]::IsNullOrWhiteSpace($IpQueryData.ip)) { $ip = $IpQueryData.ip }

    $geo = ''
    $org = ''
    $geoSource = ''
    if ($null -ne $Ping0Data -and ![string]::IsNullOrWhiteSpace($Ping0Data.geo)) {
        $org = $Ping0Data.org
        $geo = Format-SplitGeoText -Geo $Ping0Data.geo -Org $org
        $geoSource = $Ping0Data.source
    } elseif ($null -ne $FallbackGeoData -and ![string]::IsNullOrWhiteSpace($FallbackGeoData.geo)) {
        $org = $FallbackGeoData.org
        $geo = Format-SplitGeoText -Geo $FallbackGeoData.geo -Org $org
        $geoSource = $FallbackGeoData.source
    } elseif ($null -ne $OneMsData) {
        $fallbackParts = @($OneMsData.countryCode, $OneMsData.city) | Where-Object { ![string]::IsNullOrWhiteSpace($_) }
        $org = $OneMsData.org
        $geo = Format-SplitGeoText -Geo ($fallbackParts -join ' ') -Org $org
        $geoSource = $OneMsData.source
    } elseif ($null -ne $IpQueryData) {
        $org = $IpQueryData.org
        $geo = Format-SplitGeoText -Geo $IpQueryData.geo -Org $org
        $geoSource = $IpQueryData.source
    }

    $ok = ![string]::IsNullOrWhiteSpace($ip)
    $errText = if ($ok) { '' } elseif (![string]::IsNullOrWhiteSpace($ErrorMessage)) { $ErrorMessage } else { '检测超时或暂不可达' }

    return [pscustomobject]@{
        role         = $Role
        label        = $Label
        transport    = $Transport
        ok           = $ok
        ip           = $ip
        geo          = $geo
        org          = $org
        score        = if ($null -ne $purity) { $purity.score } else { $null }
        grade        = if ($null -ne $purity) { [string]$purity.grade } else { '' }
        ipType       = if ($null -ne $purity) { [string]$purity.ipType } else { '' }
        native       = if ($null -ne $purity) { $purity.native } else { $null }
        risk         = if ($null -ne $purity) { $purity.risk } else { $null }
        dnsblListed  = if ($null -ne $purity) { $purity.dnsblListed } else { $null }
        dnsblChecked = if ($null -ne $purity) { $purity.dnsblChecked } else { $null }
        aiLevel      = if ($null -ne $purity) { [string]$purity.aiLevel } else { '' }
        flags        = if ($null -ne $purity -and $null -ne $purity.flags) { @($purity.flags) } else { @() }
        puritySource = if ($null -ne $purity) { [string]$purity.source } else { '' }
        geoSource    = $geoSource
        error        = $errText
    }
}

function Test-SplitLocalProxyListening {
    param([int]$Port)
    try {
        $conn = Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
        return ($null -ne $conn)
    } catch {
        return $false
    }
}

function Select-SplitWifiTransport {
    param(
        [int]$WifiProxyPort = 37183,
        [string]$WifiIPv4 = '',
        [bool]$IsProxyListening = $false
    )
    if ($IsProxyListening) {
        return [pscustomobject]@{
            mode        = 'proxy'
            proxyUrl    = ('http://127.0.0.1:' + $WifiProxyPort)
            interfaceIp = ''
            label       = ('proxy-' + $WifiProxyPort)
        }
    }
    if (![string]::IsNullOrWhiteSpace($WifiIPv4)) {
        return [pscustomobject]@{
            mode        = 'interface-doh'
            proxyUrl    = ''
            interfaceIp = $WifiIPv4.Trim()
            label       = 'interface-doh'
        }
    }
    return [pscustomobject]@{
        mode        = 'unavailable'
        proxyUrl    = ''
        interfaceIp = ''
        label       = 'unavailable'
    }
}

function Invoke-SplitCurlUtf8 {
    param(
        [string[]]$Arguments,
        [int]$TimeoutMs = 9000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'curl.exe'
    $escaped = foreach ($a in $Arguments) {
        if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
    }
    $psi.Arguments = ($escaped -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        $null = $proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (!$proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch { }
            return $null
        }
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { return $null }
        return $stdoutTask.GetAwaiter().GetResult()
    } catch {
        return $null
    } finally {
        $proc.Dispose()
    }
}

function Resolve-SplitHostViaInterfaceDoH {
    param(
        [string]$HostName,
        [string]$InterfaceIp,
        [int]$TimeoutSeconds = 4
    )
    if ([string]::IsNullOrWhiteSpace($HostName) -or [string]::IsNullOrWhiteSpace($InterfaceIp)) { return '' }
    $url = 'https://1.1.1.1/dns-query?name=' + [Uri]::EscapeDataString($HostName) + '&type=A'
    $raw = Invoke-SplitCurlUtf8 -Arguments @(
        '-sS', '--fail', '--max-time', [string]$TimeoutSeconds,
        '--interface', $InterfaceIp,
        '-H', 'accept: application/dns-json',
        $url
    ) -TimeoutMs (($TimeoutSeconds + 2) * 1000)
    if ([string]::IsNullOrWhiteSpace($raw)) { return '' }
    try {
        $doc = $raw | ConvertFrom-Json
        if ($null -ne $doc -and $null -ne $doc.Answer) {
            foreach ($ans in @($doc.Answer)) {
                if ([int]$ans.type -eq 1 -and ([string]$ans.data) -match '^\d{1,3}(\.\d{1,3}){3}$') {
                    return ([string]$ans.data).Trim()
                }
            }
        }
    } catch { }
    return ''
}

function Invoke-SplitEndpointRequest {
    param(
        [string]$Url,
        [object]$Transport,
        [int]$MaxTimeSeconds = 6,
        [hashtable]$ResolveCache = $null
    )
    if ($null -eq $Transport -or $Transport.mode -eq 'unavailable') { return $null }
    $args = New-Object System.Collections.Generic.List[string]
    $args.Add('-sS')
    $args.Add('--fail')
    $args.Add('--max-time')
    $args.Add([string]$MaxTimeSeconds)

    if ($Transport.mode -eq 'proxy') {
        $args.Add('--proxy')
        $args.Add([string]$Transport.proxyUrl)
    } elseif ($Transport.mode -eq 'interface-doh') {
        $uri = [Uri]$Url
        $hostName = $uri.Host
        $port = if ($uri.Port -gt 0) { $uri.Port } elseif ($uri.Scheme -eq 'https') { 443 } else { 80 }
        $resolvedIp = ''
        if ($null -ne $ResolveCache -and $ResolveCache.ContainsKey($hostName)) {
            $resolvedIp = [string]$ResolveCache[$hostName]
        } else {
            $resolvedIp = Resolve-SplitHostViaInterfaceDoH -HostName $hostName -InterfaceIp $Transport.interfaceIp -TimeoutSeconds ([Math]::Min(4, $MaxTimeSeconds))
            if ($null -ne $ResolveCache -and ![string]::IsNullOrWhiteSpace($resolvedIp)) {
                $ResolveCache[$hostName] = $resolvedIp
            }
        }
        if ([string]::IsNullOrWhiteSpace($resolvedIp)) { return $null }
        $args.Add('--interface')
        $args.Add([string]$Transport.interfaceIp)
        $args.Add('--resolve')
        $args.Add(('{0}:{1}:{2}' -f $hostName, $port, $resolvedIp))
    }

    $args.Add($Url)
    return (Invoke-SplitCurlUtf8 -Arguments @($args.ToArray()) -TimeoutMs (($MaxTimeSeconds + 2) * 1000))
}

function Get-SplitDualExitStatus {
    param(
        [string]$Root = $PSScriptRoot,
        [int]$TimeoutSeconds = 8,
        [int]$WiredProxyPort = 37182,
        [int]$WifiProxyPort = 37183,
        [string]$SettingsPath = ''
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $cfgPath = if (![string]::IsNullOrWhiteSpace($SettingsPath)) { $SettingsPath } else { Join-Path $Root 'settings.json' }
    $wifiIPv4 = ''
    if (Test-Path -LiteralPath $cfgPath -PathType Leaf) {
        try {
            $s = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $s.PSObject.Properties['wifiIPv4'] -and $null -ne $s.wifiIPv4) {
                $wifiIPv4 = ([string]$s.wifiIPv4).Trim()
            }
        } catch { }
    }

    $wiredListening = Test-SplitLocalProxyListening -Port $WiredProxyPort
    $wiredTransport = if ($wiredListening) {
        [pscustomobject]@{ mode = 'proxy'; proxyUrl = ('http://127.0.0.1:' + $WiredProxyPort); interfaceIp = ''; label = ('proxy-' + $WiredProxyPort) }
    } else {
        [pscustomobject]@{ mode = 'unavailable'; proxyUrl = ''; interfaceIp = ''; label = 'unavailable' }
    }

    $wifiListening = Test-SplitLocalProxyListening -Port $WifiProxyPort
    $wifiTransport = Select-SplitWifiTransport -WifiProxyPort $WifiProxyPort -WifiIPv4 $wifiIPv4 -IsProxyListening $wifiListening

    $modulePath = Join-Path $PSScriptRoot 'Check-DualIp.ps1'
    $geoTimeout = [Math]::Min($TimeoutSeconds, 5)
    $fallbackTimeout = [Math]::Min($TimeoutSeconds, 4)

    $pool = [RunspaceFactory]::CreateRunspacePool(1, 4)
    $pool.Open()
    $jobs = @{}

    $probeScript = {
        param($ModPath, $Kind, $Url, $Transport, $MaxTime)
        . $ModPath
        $raw = Invoke-SplitEndpointRequest -Url $Url -Transport $Transport -MaxTimeSeconds $MaxTime
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        switch ($Kind) {
            '1ms'   { return (Parse-OneMsDogResponse -RawInput $raw) }
            'ping0' { return (Parse-Ping0GeoResponse -RawText $raw) }
            default { return $null }
        }
    }

    $tasks = @(
        @{ Key = 'wired_1ms';   Kind = '1ms';   Url = 'https://ipqs.1ms.dog/api/check?format=json'; Transport = $wiredTransport; MaxTime = $TimeoutSeconds },
        @{ Key = 'wired_ping0'; Kind = 'ping0'; Url = 'https://ping0.cc/geo/jsonp/cb';               Transport = $wiredTransport; MaxTime = $geoTimeout },
        @{ Key = 'wifi_1ms';    Kind = '1ms';   Url = 'https://ipqs.1ms.dog/api/check?format=json'; Transport = $wifiTransport;  MaxTime = $TimeoutSeconds },
        @{ Key = 'wifi_ping0';  Kind = 'ping0'; Url = 'https://ping0.cc/geo/jsonp/cb';               Transport = $wifiTransport;  MaxTime = $geoTimeout }
    )

    try {
        foreach ($t in $tasks) {
            if ($t.Transport.mode -eq 'unavailable') { continue }
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            $null = $ps.AddScript($probeScript).AddArgument($modulePath).AddArgument($t.Kind).AddArgument($t.Url).AddArgument($t.Transport).AddArgument($t.MaxTime)
            $jobs[$t.Key] = [pscustomobject]@{ PS = $ps; Async = $ps.BeginInvoke() }
        }

        $results = @{}
        foreach ($k in $jobs.Keys) {
            try {
                $out = $jobs[$k].PS.EndInvoke($jobs[$k].Async)
                $results[$k] = if ($null -ne $out -and $out.Count -gt 0) { $out[0] } else { $null }
            } catch {
                $results[$k] = $null
            } finally {
                $jobs[$k].PS.Dispose()
            }
        }
    } finally {
        $pool.Close()
        $pool.Dispose()
    }

    # Lightweight targeted fallbacks only for missing fields (still fast and isolated)
    $wiredFallbackGeo = $null
    if ($wiredTransport.mode -ne 'unavailable' -and $null -eq $results['wired_ping0']) {
        $r = Invoke-SplitEndpointRequest -Url 'http://ip-api.com/json/?lang=zh-CN' -Transport $wiredTransport -MaxTimeSeconds $fallbackTimeout
        $wiredFallbackGeo = Parse-FallbackGeoResponse -RawInput $r -Provider 'ip-api'
        if ($null -eq $wiredFallbackGeo) {
            $r2 = Invoke-SplitEndpointRequest -Url 'https://ipwho.is/' -Transport $wiredTransport -MaxTimeSeconds $fallbackTimeout
            $wiredFallbackGeo = Parse-FallbackGeoResponse -RawInput $r2 -Provider 'ipwho'
        }
    }

    $wifiFallbackGeo = $null
    $wifiIpQuery = $null
    $wifiCache = @{}
    if ($wifiTransport.mode -ne 'unavailable') {
        if ($null -eq $results['wifi_ping0']) {
            $r = Invoke-SplitEndpointRequest -Url 'http://ip-api.com/json/?lang=zh-CN' -Transport $wifiTransport -MaxTimeSeconds $fallbackTimeout -ResolveCache $wifiCache
            $wifiFallbackGeo = Parse-FallbackGeoResponse -RawInput $r -Provider 'ip-api'
            if ($null -eq $wifiFallbackGeo) {
                $r2 = Invoke-SplitEndpointRequest -Url 'https://ipwho.is/' -Transport $wifiTransport -MaxTimeSeconds $fallbackTimeout -ResolveCache $wifiCache
                $wifiFallbackGeo = Parse-FallbackGeoResponse -RawInput $r2 -Provider 'ipwho'
            }
        }
        if ($null -eq $results['wifi_1ms']) {
            $rq = Invoke-SplitEndpointRequest -Url 'https://api.ipquery.io/?format=json' -Transport $wifiTransport -MaxTimeSeconds $fallbackTimeout -ResolveCache $wifiCache
            $wifiIpQuery = Parse-IpQueryResponse -RawInput $rq
        }
    }

    $wiredErr = if ($wiredTransport.mode -eq 'unavailable') { '本机有线检测通道未就绪' } else { '' }
    $wifiErr = if ($wifiTransport.mode -eq 'unavailable') { '本机热点检测通道未就绪' } else { '' }

    $wired = Merge-SplitExitProbeData -Role 'wired' -Label '有线网络' -Transport $wiredTransport.label -OneMsData $results['wired_1ms'] -Ping0Data $results['wired_ping0'] -FallbackGeoData $wiredFallbackGeo -ErrorMessage $wiredErr
    $wifi = Merge-SplitExitProbeData -Role 'wifi' -Label '手机热点' -Transport $wifiTransport.label -OneMsData $results['wifi_1ms'] -Ping0Data $results['wifi_ping0'] -IpQueryData $wifiIpQuery -FallbackGeoData $wifiFallbackGeo -ErrorMessage $wifiErr

    $sameIp = ($wired.ok -and $wifi.ok -and ![string]::IsNullOrWhiteSpace($wired.ip) -and $wired.ip -eq $wifi.ip)
    $sw.Stop()

    return [pscustomobject]@{
        wired        = $wired
        wifi         = $wifi
        samePublicIp = $sameIp
        elapsedMs    = [int]$sw.ElapsedMilliseconds
    }
}

function Format-SplitIpTypeZh {
    param([string]$IpType, [object]$Native)
    $prefix = ''
    if ($Native -is [bool]) {
        $prefix = if ($Native) { '原生' } else { '广播' }
    }
    $typeZh = switch (($IpType + '').Trim().ToLowerInvariant()) {
        'residential' { '住宅' }
        'mobile'      { '移动' }
        'datacenter'  { '机房' }
        'hosting'     { '机房' }
        'business'    { '商业' }
        'education'   { '教育网' }
        default       { '' }
    }
    if ($prefix -and $typeZh) { return ($prefix + $typeZh) }
    if ($typeZh) { return $typeZh }
    if ($prefix) { return ($prefix + '线路') }
    return ''
}

function Format-SplitDualExitLines {
    param([object]$Result)
    $lines = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Result) {
        $lines.Add('双网口公网信息暂未获取到（不影响分流正常使用）。')
        return @($lines.ToArray())
    }

    foreach ($exit in @($Result.wired, $Result.wifi)) {
        if ($null -eq $exit) { continue }
        $label = [string]$exit.label
        if (!$exit.ok) {
            $reason = if (![string]::IsNullOrWhiteSpace([string]$exit.error)) { [string]$exit.error } else { '检测超时或暂不可达' }
            $lines.Add(('{0}：{1}' -f $label, $reason))
            continue
        }

        $geoText = if (![string]::IsNullOrWhiteSpace([string]$exit.geo)) { [string]$exit.geo } else { '属地暂未获取到' }
        $lines.Add(('{0}：{1} ｜ {2}' -f $label, [string]$exit.ip, $geoText))

        if ($null -ne $exit.score) {
            $meta = New-Object System.Collections.Generic.List[string]
            if (![string]::IsNullOrWhiteSpace([string]$exit.grade)) {
                $meta.Add(([string]$exit.grade + '级'))
            }
            $typeLabel = Format-SplitIpTypeZh -IpType ([string]$exit.ipType) -Native $exit.native
            if ($typeLabel) { $meta.Add($typeLabel) }
            if ($null -ne $exit.risk) { $meta.Add(('风险 ' + $exit.risk + '%')) }
            if ($null -ne $exit.dnsblChecked -and [int]$exit.dnsblChecked -gt 0 -and $null -ne $exit.dnsblListed) {
                $meta.Add(('黑名单 ' + $exit.dnsblListed + '/' + $exit.dnsblChecked))
            }
            if ($null -ne $exit.flags -and @($exit.flags).Count -gt 0) {
                $meta.Add(('标记：' + (@($exit.flags) -join '/')))
            }
            if ([string]$exit.role -eq 'wifi' -and ![string]::IsNullOrWhiteSpace([string]$exit.aiLevel)) {
                $aiZh = switch ([string]$exit.aiLevel) {
                    'good' { 'AI 可用' }
                    'warn' { 'AI 需注意' }
                    'bad'  { 'AI 受限' }
                    default { '' }
                }
                if ($aiZh) { $meta.Add($aiZh) }
            }
            $detailSuffix = if ($meta.Count -gt 0) { '（' + ($meta -join ' · ') + '）' } else { '' }
            $lines.Add(('          纯净度 {0}/100{1}' -f $exit.score, $detailSuffix))
        } else {
            $lines.Add('          纯净度暂不可用')
        }
    }

    if ($Result.samePublicIp) {
        $lines.Add('提示：有线与热点当前公网 IP 相同，请确认手机热点未连到同一有线宽带。')
    }

    return @($lines.ToArray())
}

function Write-SplitDualExitBox {
    param([object]$Result)
    $lines = Format-SplitDualExitLines -Result $Result
    Write-Host ''
    Write-Host '=================================================='
    Write-Host '  双网口出口检测（1ms.dog + ping0.cc）'
    Write-Host '=================================================='
    foreach ($line in $lines) {
        Write-Host ('  ' + $line)
    }
    Write-Host '=================================================='
}

# Direct CLI invocation only (never executes when dot-sourced)
if ($MyInvocation.InvocationName -ne '.') {
    try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
    $res = Get-SplitDualExitStatus -Root $PSScriptRoot -TimeoutSeconds $TimeoutSeconds -WiredProxyPort $WiredProxyPort -WifiProxyPort $WifiProxyPort -SettingsPath $SettingsPath
    if ($Json) {
        $res | ConvertTo-Json -Depth 6
    } else {
        Write-SplitDualExitBox -Result $res
    }
}
