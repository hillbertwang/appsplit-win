param(
    [ValidateSet('Prepare','Start','Restart','Stop')][string]$Action='Start',
    [int]$TrialMinutes=10,
    [string]$RunId=''
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'StartupProgress.ps1')
$stateDir = Join-Path $PSScriptRoot 'state'
$log = Join-Path $stateDir 'elevated-transcript.log'
$runStartedAt = [DateTimeOffset]::UtcNow
$transcriptStarted = $false
try {
    Start-Transcript -LiteralPath $log -Append | Out-Null
    $transcriptStarted = $true
} catch { }
try {
    & (Join-Path $PSScriptRoot 'Control.ps1') -Action $Action -TrialMinutes $TrialMinutes -RunId $RunId
} catch {
    ($_ | Out-String) | Set-Content -LiteralPath (Join-Path $stateDir 'elevated-error.txt') -Encoding UTF8
    @{state='failed';at=(Get-Date -Format o);message=$_.Exception.Message} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $stateDir 'status.json') -Encoding UTF8
    $friendly = Format-SplitFriendlyError -RawMessage $_.Exception.Message
    if (![string]::IsNullOrWhiteSpace($RunId)) {
        $existing = Read-SplitProgress -StateDir $stateDir
        $shouldWriteFailed = $false
        if ($null -eq $existing) {
            $shouldWriteFailed = $true
        } elseif ([string]$existing.runId -eq $RunId) {
            $shouldWriteFailed = ([string]$existing.state -eq 'running')
        } else {
            try {
                $existingAt = [DateTimeOffset]::Parse([string]$existing.at, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
                if ($existingAt -lt $runStartedAt) { $shouldWriteFailed = $true }
            } catch {
                $shouldWriteFailed = $false
            }
        }
        if ($shouldWriteFailed) {
            Write-SplitProgress -StateDir $stateDir -RunId $RunId -Action $Action -State 'failed' -Message '操作未能完成。' -Detail $friendly
        }
    } else {
        try {
            Add-Type -AssemblyName PresentationFramework
            [System.Windows.MessageBox]::Show(('双网卡分流未能完成当前操作。' + [Environment]::NewLine + $friendly + [Environment]::NewLine + '详细记录：network-split\state\elevated-error.txt'), '双网卡分流', 'OK', 'Warning') | Out-Null
        } catch { }
    }
} finally {
    if ($transcriptStarted) {
        try { Stop-Transcript | Out-Null } catch { }
    }
}
