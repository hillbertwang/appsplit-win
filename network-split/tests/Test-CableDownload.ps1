$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $toolRoot 'Download-ViaCable.ps1') -LibraryOnly

function Assert($Condition, $Message) { if (!$Condition) { throw $Message } }

# 1. Header Content-Length parsing: only trusts final response block.
$headers = @"
HTTP/1.1 302 Found
Content-Length: 0

HTTP/1.1 200 OK
Content-Length: 157286400
"@
Assert ((Parse-ContentLengthFromHeaders -HeaderText $headers) -eq 157286400) 'Failed to parse final Content-Length after redirect.'

$redirectNoSize = @"
HTTP/1.1 302 Found
Content-Length: 0

HTTP/1.1 200 OK
Transfer-Encoding: chunked
"@
Assert ($null -eq (Parse-ContentLengthFromHeaders -HeaderText $redirectNoSize)) 'Redirect 302 Content-Length: 0 must not leak into final chunked 200.'
Assert ($null -eq (Parse-ContentLengthFromHeaders -HeaderText 'HTTP/1.1 200 OK')) 'Missing Content-Length should return null.'

# 1.5 Real native curl.exe stderr failure under PS 5.1/7 $ErrorActionPreference='Stop' must return ok=$false without throwing.
$nativeFail = Invoke-CableHeadProbe -TargetUrl 'http://127.0.0.1:65536/test.bin' -ProxyUrl ''
Assert (!$nativeFail.ok -and $nativeFail.exitCode -ne 0 -and $null -eq $nativeFail.contentLength) "Real curl.exe stderr failure must return ok=false with non-zero exitCode (got ok=$($nativeFail.ok), exit=$($nativeFail.exitCode))."
Assert ($nativeFail.raw -match 'curl:') "Real curl.exe stderr failure should capture curl diagnostic text (got: $($nativeFail.raw))."

# 2. Real Invoke-CableTransfer path handling (new nested dir + Chinese + spaces) on both wired and default routes.
$tmpDir = Join-Path $toolRoot ('state\cable-dl-test-' + [guid]::NewGuid().ToString('N'))
try {
    $expectedPayload = [byte[]](0..21)
    $script:mockHeaders = @('HTTP/1.1 200 OK', 'Content-Length: 22', '')
    $script:lastCurlArgs = @()
    function curl.exe {
        $script:lastCurlArgs = @($args)
        $global:LASTEXITCODE = 0
        if ($args -contains '--head') { return $script:mockHeaders }
        $outIdx = [Array]::IndexOf($args, '--output')
        if ($outIdx -ge 0 -and ($outIdx + 1) -lt $args.Count) {
            [IO.File]::WriteAllBytes($args[$outIdx + 1], $expectedPayload)
        }
    }
    foreach ($wiredOn in @($true, $false)) {
        $script:wiredFlag = $wiredOn
        function Test-WiredProxyListening { param($ProxyUrl); return $script:wiredFlag }
        $dest = Join-Path $tmpDir ("中文 子目录 $wiredOn\测试 文件.bin")
        $res = Invoke-CableFirstDownload -TargetUrl 'https://example.invalid/file.bin' -Destination $dest -ThresholdMB 100 -NoPopup
        $expectedOutcome = if ($wiredOn) { 'downloaded_wired' } else { 'downloaded_default' }
        Assert ($res.outcome -eq $expectedOutcome -and $res.exitCode -eq 0) "Real transfer failed for wired=$wiredOn (got $($res.outcome))"
        Assert (Test-Path -LiteralPath $dest -PathType Leaf) "Destination file missing for wired=$wiredOn"
        $actualBytes = [IO.File]::ReadAllBytes($dest)
        Assert ($actualBytes.Length -eq $expectedPayload.Length -and [BitConverter]::ToString($actualBytes) -eq [BitConverter]::ToString($expectedPayload)) "Byte mismatch for wired=$wiredOn"
        if ($wiredOn) {
            Assert ($script:lastCurlArgs -contains '--proxy') 'Wired transfer must pass --proxy.'
        } else {
            Assert ($script:lastCurlArgs -contains '--max-filesize') 'Default transfer without AllowHotspot must enforce --max-filesize cap.'
        }
    }

    # 3. Redirect-to-chunked (302 Content-Length: 0 -> 200 chunked) and 405 HEAD error page (Content-Length: 128) MUST fail-closed (exitCode=2, 0 transfers).
    $script:wiredFlag = $false
    $script:transferCalls = 0
    function curl.exe {
        $global:LASTEXITCODE = 0
        if ($args -contains '--head') { return $script:mockHeaders }
        $script:transferCalls++
    }
    foreach ($case in @('redirect-no-size', 'head-405-error-body', 'known-100mb', 'no-size')) {
        $script:transferCalls = 0
        $script:mockHeaders = switch ($case) {
            'redirect-no-size'    { @('HTTP/1.1 302 Found', 'Content-Length: 0', '', 'HTTP/1.1 200 OK', 'Transfer-Encoding: chunked') }
            'head-405-error-body' { @('HTTP/1.1 405 Method Not Allowed', 'Content-Length: 128') }
            'known-100mb'         { @('HTTP/1.1 200 OK', 'Content-Length: 104857600') }
            'no-size'             { @('HTTP/1.1 200 OK') }
        }
        $r = Invoke-CableFirstDownload -TargetUrl 'https://example.invalid/big.bin' -Destination (Join-Path $tmpDir "$case.bin") -ThresholdMB 100 -NoPopup
        Assert ($r.outcome -eq 'needs_manual_download' -and $r.exitCode -eq 2 -and $script:transferCalls -eq 0) "Case '$case' must fail-closed with 0 transfers (got $($r.outcome), transfers=$($script:transferCalls))."
        if ($case -in @('redirect-no-size', 'head-405-error-body', 'no-size')) {
            Assert ($null -eq $r.contentLength) "Case '$case' must report null contentLength (got $($r.contentLength))."
        }
    }

    # 4. Explicit -AllowHotspot overrides >=100MB block and skips --max-filesize cap.
    $script:mockHeaders = @('HTTP/1.1 200 OK', 'Content-Length: 209715200')
    $script:transferCalls = 0
    $script:lastCurlArgs = @()
    function curl.exe {
        $script:lastCurlArgs = @($args)
        $global:LASTEXITCODE = 0
        if ($args -contains '--head') { return $script:mockHeaders }
        $script:transferCalls++
    }
    $rAllow = Invoke-CableFirstDownload -TargetUrl 'https://example.invalid/approved.bin' -Destination (Join-Path $tmpDir 'approved.bin') -ThresholdMB 100 -AllowHotspot -NoPopup
    Assert ($rAllow.outcome -eq 'downloaded_default' -and $rAllow.exitCode -eq 0 -and $script:transferCalls -eq 1) 'Explicit -AllowHotspot should allow download.'
    Assert (-not ($script:lastCurlArgs -contains '--max-filesize')) 'Explicit -AllowHotspot should not cap filesize.'

    # 5. Simulated curl stderr failure on wired proxy must NOT terminate PS 5.1; falls through to default probe / manual handoff / AllowHotspot.
    $script:wiredFlag = $true
    $script:transferCalls = 0
    function curl.exe {
        if ($args -contains '--head') {
            if ($args -contains '--proxy') {
                Write-Error 'curl: (7) Failed to connect to 127.0.0.1 port 37182: Connection refused'
                $global:LASTEXITCODE = 7
                return
            }
            $global:LASTEXITCODE = 0
            return @('HTTP/1.1 200 OK', 'Content-Length: 157286400')
        }
        $global:LASTEXITCODE = 0
        $script:transferCalls++
    }
    $rWiredErrBlock = Invoke-CableFirstDownload -TargetUrl 'https://example.invalid/wired-fail.bin' -Destination (Join-Path $tmpDir 'wired-fail.bin') -ThresholdMB 100 -NoPopup
    Assert ($rWiredErrBlock.outcome -eq 'needs_manual_download' -and $rWiredErrBlock.exitCode -eq 2 -and $rWiredErrBlock.contentLength -eq 157286400 -and $script:transferCalls -eq 0) "Wired stderr failure must reach default size probe and manual-download prompt (got $($rWiredErrBlock.outcome), size=$($rWiredErrBlock.contentLength))."
    $rWiredErrAllow = Invoke-CableFirstDownload -TargetUrl 'https://example.invalid/wired-fail.bin' -Destination (Join-Path $tmpDir 'wired-fail-allow.bin') -ThresholdMB 100 -AllowHotspot -NoPopup
    Assert ($rWiredErrAllow.outcome -eq 'downloaded_default' -and $rWiredErrAllow.exitCode -eq 0 -and $script:transferCalls -eq 1) "Wired stderr failure with -AllowHotspot must fall through to default transfer (got $($rWiredErrAllow.outcome))."

    Write-Output 'PASS: native+simulated curl stderr resilience, real transfer (new Chinese+space dir, byte-for-byte wired & default), final-block Content-Length, 302->chunked & 405 fail-closed, max-filesize cap, AllowHotspot override.'
} finally {
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force }
}
