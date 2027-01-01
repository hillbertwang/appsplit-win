<#
.SYNOPSIS
    Reproducible offline build, publish, integrity-level fix, and unit test runner for TrafficWidget.
.DESCRIPTION
    Compatible with both PowerShell 7 (pwsh) and Windows PowerShell 5.1 (powershell.exe).
    Builds TrafficWidget.sln in Release mode, publishes TrafficWidget.App into traffic-widget\dist,
    sets Medium integrity level on built binaries (preventing Low-IL parent directory inheritance issues),
    and runs TrafficWidget.Tests unless -SkipTests is specified.
#>
[CmdletBinding()]
param(
    [ValidateSet('Release', 'Debug')]
    [string]$Configuration = 'Release',
    [switch]$SkipTests,
    [switch]$Clean
)

$ErrorActionPreference = 'Stop'

$rootDir = $PSScriptRoot
$slnPath = Join-Path $rootDir 'TrafficWidget.sln'
$appProj = Join-Path $rootDir 'src\TrafficWidget.App\TrafficWidget.App.csproj'
$testProj = Join-Path $rootDir 'tests\TrafficWidget.Tests\TrafficWidget.Tests.csproj'
$distDir = Join-Path $rootDir 'dist'
$cmdLauncher = Join-Path $rootDir 'Start-TrafficWidget.cmd'

function Set-FileMediumIntegrity {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $out = & icacls.exe $Path /setintegritylevel Medium 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw ("Failed to set Medium integrity level on '" + $Path + "': " + ($out -join ' '))
        }
    }
}

if (!(Test-Path -LiteralPath $slnPath -PathType Leaf)) {
    throw ("Solution not found: " + $slnPath)
}

if ($Clean -and (Test-Path -LiteralPath $distDir -PathType Container)) {
    Remove-Item -LiteralPath $distDir -Recurse -Force
}

Write-Output ("[Build] Building solution (" + $Configuration + ")...")
& dotnet build $slnPath -c $Configuration -v minimal
if ($LASTEXITCODE -ne 0) {
    throw ("dotnet build failed with exit code " + $LASTEXITCODE)
}

Write-Output ("[Publish] Publishing TrafficWidget.App to " + $distDir + " ...")
& dotnet publish $appProj -c $Configuration -o $distDir --no-self-contained -v minimal
if ($LASTEXITCODE -ne 0) {
    throw ("dotnet publish failed with exit code " + $LASTEXITCODE)
}

$distExe = Join-Path $distDir 'TrafficWidget.App.exe'
$testExe = Join-Path $rootDir ("tests\TrafficWidget.Tests\bin\" + $Configuration + "\net10.0-windows\TrafficWidget.Tests.exe")
$binAppExe = Join-Path $rootDir ("src\TrafficWidget.App\bin\" + $Configuration + "\net10.0-windows\TrafficWidget.App.exe")

Write-Output '[Integrity] Setting Medium integrity level on built binaries (non-elevated)...'
Set-FileMediumIntegrity -Path $distExe
Set-FileMediumIntegrity -Path $testExe
Set-FileMediumIntegrity -Path $binAppExe
Set-FileMediumIntegrity -Path $cmdLauncher

if (-not $SkipTests) {
    Write-Output '[Test] Running TrafficWidget.Tests...'
    & $testExe
    if ($LASTEXITCODE -ne 0) {
        throw ("TrafficWidget.Tests failed with exit code " + $LASTEXITCODE)
    }
}

Write-Output ("[Done] TrafficWidget ready: " + $distExe)
