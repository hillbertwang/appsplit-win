$ErrorActionPreference = 'Stop'
$toolRoot = Split-Path $PSScriptRoot -Parent
. (Join-Path $toolRoot 'NetworkConfig.ps1')

function Assert($Condition, $Message) { if (!$Condition) { throw $Message } }

$testDir = Join-Path $toolRoot ('state\maint-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testDir -Force | Out-Null

try {
    # 1. Under-limit log stays intact; unrelated files untouched.
    $engineLog = Join-Path $testDir 'engine.log'
    $transcriptLog = Join-Path $testDir 'elevated-transcript.log'
    $statusFile = Join-Path $testDir 'status.json'
    Set-Content -LiteralPath $engineLog -Value 'small' -Encoding ASCII
    Set-Content -LiteralPath $transcriptLog -Value 'small' -Encoding ASCII
    Set-Content -LiteralPath $statusFile -Value '{"state":"running"}' -Encoding ASCII

    $res = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2 -MaxTranscriptLogBytes 100 -MaxBeforeSnapshots 3
    Assert (!$res.engineLogRotated -and !$res.transcriptLogRotated -and $res.prunedSnapshots -eq 0) 'Under-limit maintenance should be a no-op.'
    Assert (Test-Path -LiteralPath $engineLog) 'Small engine.log should remain.'

    # 2. Over-limit rotation across multiple cycles caps backups at MaxEngineLogBackups=2.
    Set-Content -LiteralPath $engineLog -Value ('A' * 200) -Encoding ASCII
    $res1 = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2 -MaxTranscriptLogBytes 100 -MaxBeforeSnapshots 3
    Assert ($res1.engineLogRotated -and !(Test-Path -LiteralPath $engineLog) -and (Test-Path -LiteralPath "$engineLog.1")) 'First rotation did not move engine.log to .1.'
    Assert ((Get-Content -LiteralPath "$engineLog.1" -Raw).Trim() -eq ('A' * 200)) 'Backup .1 content mismatch after first rotation.'

    Set-Content -LiteralPath $engineLog -Value ('B' * 200) -Encoding ASCII
    $res2 = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2 -MaxTranscriptLogBytes 100 -MaxBeforeSnapshots 3
    Assert ($res2.engineLogRotated -and (Test-Path -LiteralPath "$engineLog.1") -and (Test-Path -LiteralPath "$engineLog.2")) 'Second rotation did not shift .1 -> .2.'
    Assert ((Get-Content -LiteralPath "$engineLog.1" -Raw).Trim() -eq ('B' * 200)) 'Backup .1 should have cycle B.'
    Assert ((Get-Content -LiteralPath "$engineLog.2" -Raw).Trim() -eq ('A' * 200)) 'Backup .2 should have cycle A.'

    Set-Content -LiteralPath $engineLog -Value ('C' * 200) -Encoding ASCII
    $res3 = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2 -MaxTranscriptLogBytes 100 -MaxBeforeSnapshots 3
    Assert ($res3.engineLogRotated -and !(Test-Path -LiteralPath "$engineLog.3")) 'Backup count exceeded MaxEngineLogBackups.'
    Assert ((Get-Content -LiteralPath "$engineLog.1" -Raw).Trim() -eq ('C' * 200)) 'Backup .1 should have cycle C.'
    Assert ((Get-Content -LiteralPath "$engineLog.2" -Raw).Trim() -eq ('B' * 200)) 'Backup .2 should have cycle B (cycle A evicted).'

    # 3. Transcript rotation works independently.
    Set-Content -LiteralPath $transcriptLog -Value ('T' * 200) -Encoding ASCII
    $res4 = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2 -MaxTranscriptLogBytes 100 -MaxBeforeSnapshots 3
    Assert ($res4.transcriptLogRotated -and (Test-Path -LiteralPath "$transcriptLog.1")) 'Transcript log did not rotate.'

    # 4. Snapshot pruning keeps newest N before-*.json and leaves other JSON files untouched.
    foreach ($stamp in @('20260101-000001','20260101-000002','20260101-000003','20260101-000004','20260101-000005')) {
        Set-Content -LiteralPath (Join-Path $testDir "before-$stamp.json") -Value '{}' -Encoding ASCII
    }
    $backupJson = Join-Path $testDir 'meta-all-apps-backup-20260101-000000.json'
    Set-Content -LiteralPath $backupJson -Value '{}' -Encoding ASCII

    $res5 = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2 -MaxTranscriptLogBytes 100 -MaxBeforeSnapshots 3
    Assert ($res5.prunedSnapshots -eq 2) ("Expected 2 pruned snapshots, got " + $res5.prunedSnapshots)
    $remaining = @(Get-ChildItem -LiteralPath $testDir -Filter 'before-*.json' | Select-Object -ExpandProperty Name | Sort-Object)
    Assert (($remaining -join ',') -eq 'before-20260101-000003.json,before-20260101-000004.json,before-20260101-000005.json') ('Unexpected remaining snapshots: ' + ($remaining -join ','))
    Assert ((Test-Path -LiteralPath $statusFile) -and (Test-Path -LiteralPath $backupJson)) 'Non-before JSON files were unexpectedly removed.'

    # 5. Locked log file produces a non-fatal warning instead of throwing.
    Set-Content -LiteralPath $engineLog -Value ('L' * 200) -Encoding ASCII
    $stream = [IO.File]::Open($engineLog, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $resLocked = Invoke-SplitStateMaintenance -StateDir $testDir -MaxEngineLogBytes 100 -MaxEngineLogBackups 2
        Assert (!$resLocked.engineLogRotated -and $resLocked.warnings.Count -ge 1) 'Locked engine.log should emit a warning without throwing.'
    } finally {
        $stream.Dispose()
    }

    # 6. Get-SplitProtectedAppPaths deduplicates, drops nonexistent/uninstaller/runtime paths, and discovers Store + dir EXEs.
    $appA = Join-Path $testDir 'appA'; $appB = Join-Path $testDir 'appB'; $appC = Join-Path $testDir 'appC'; $appRuntime = Join-Path $testDir 'appRuntime'
    New-Item -ItemType Directory -Path $appA,$appB,$appC,$appRuntime -Force | Out-Null
    $exeA = Join-Path $appA 'Codex.exe'
    $exeB = Join-Path $appB 'Muse.Root.exe'
    $exeC = Join-Path $appC 'Grok Bot.exe'
    $exeJunk1 = Join-Path $appC 'Uninstall Grok Bot.exe'
    $exeJunk2 = Join-Path $appA 'rg.exe'
    $exeRuntime = Join-Path $appRuntime 'bash.exe'
    Set-Content -LiteralPath $exeA -Value '' -Encoding ASCII
    Set-Content -LiteralPath $exeB -Value '' -Encoding ASCII
    Set-Content -LiteralPath $exeC -Value '' -Encoding ASCII
    Set-Content -LiteralPath $exeJunk1 -Value '' -Encoding ASCII
    Set-Content -LiteralPath $exeJunk2 -Value '' -Encoding ASCII
    Set-Content -LiteralPath $exeRuntime -Value '' -Encoding ASCII

    function Get-AppxPackage {
        param($ErrorAction)
        return @(
            [pscustomobject]@{Name='OpenAI.Codex';PackageFamilyName='OpenAI.Codex_2p2nqsd0c76g0';InstallLocation=$appA},
            [pscustomobject]@{Name='OpenAI.CodexPrimaryRuntime.v26';PackageFamilyName='OpenAI.CodexPrimaryRuntime_3k8';InstallLocation=$appRuntime},
            [pscustomobject]@{Name='Facebook.Muse';PackageFamilyName='Facebook.Muse_8xx8rvfyw5nnt';InstallLocation=$appB}
        )
    }
    function Get-Process { param($ErrorAction); return @() }
    $mockSettings = [pscustomobject]@{appPaths=@($exeA, $exeJunk1, 'C:\does-not-exist\old.exe');protectedDirs=@($appC)}
    $found = Get-SplitProtectedAppPaths -Settings $mockSettings
    Assert ($found.Count -eq 3 -and ($found -contains $exeA) -and ($found -contains $exeB) -and ($found -contains $exeC)) ('Protected app discovery mismatch: ' + ($found -join '; '))

    Write-Output 'PASS: log rotation (cap/shift), transcript rotation, snapshot pruning, locked-file resilience, dynamic protected-app discovery.'
} finally {
    if (Test-Path -LiteralPath $testDir) { Remove-Item -LiteralPath $testDir -Recurse -Force }
}
