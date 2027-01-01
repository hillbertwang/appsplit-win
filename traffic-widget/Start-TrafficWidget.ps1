<#
.SYNOPSIS
    Launches the standalone dual-NIC traffic floating widget.
.DESCRIPTION
    Compatible with both PowerShell 7 (pwsh) and Windows PowerShell 5.1 (powershell.exe).
    Supports normal interactive launch, synthetic privacy-safe preview mode (-Preview),
    offscreen PNG preview rendering (-RenderPreviewDir), and timed live self-test (-SelfTestSeconds).
#>
[CmdletBinding()]
param(
    [switch]$Preview,
    [int]$SelfTestSeconds = 0,
    [string]$ReportPath = '',
    [string]$RenderPreviewDir = '',
    [switch]$BuildIfMissing
)

$ErrorActionPreference = 'Stop'

$rootDir = $PSScriptRoot
$distExe = Join-Path $rootDir 'dist\TrafficWidget.App.exe'
$buildScript = Join-Path $rootDir 'Build-TrafficWidget.ps1'

if (!(Test-Path -LiteralPath $distExe -PathType Leaf)) {
    if ($BuildIfMissing) {
        & $buildScript -Configuration Release -SkipTests
    } else {
        throw ("Executable not found: " + $distExe + ". Run Build-TrafficWidget.ps1 first or pass -BuildIfMissing.")
    }
}

$argList = New-Object 'System.Collections.Generic.List[string]'
$waitForExit = $false

if ($RenderPreviewDir) {
    $argList.Add('--render-preview')
    $argList.Add($RenderPreviewDir)
    $waitForExit = $true
} elseif ($SelfTestSeconds -gt 0) {
    $argList.Add('--self-test')
    $argList.Add([string]$SelfTestSeconds)
    if ($ReportPath) {
        $argList.Add('--report')
        $argList.Add($ReportPath)
    }
    $waitForExit = $true
} elseif ($Preview) {
    $argList.Add('--preview')
}

if ($waitForExit) {
    $proc = Start-Process -FilePath $distExe -ArgumentList $argList.ToArray() -WorkingDirectory $rootDir -PassThru -Wait
    if ($proc.ExitCode -ne 0) {
        throw ("TrafficWidget.App exited with code " + $proc.ExitCode)
    }
    Write-Output ("TrafficWidget.App completed cleanly (ExitCode=0, PID=" + $proc.Id + ").")
} else {
    if ($argList.Count -gt 0) {
        $proc = Start-Process -FilePath $distExe -ArgumentList $argList.ToArray() -WorkingDirectory $rootDir -PassThru
    } else {
        $proc = Start-Process -FilePath $distExe -WorkingDirectory $rootDir -PassThru
    }
    Write-Output ("TrafficWidget.App launched (PID=" + $proc.Id + ").")
}
