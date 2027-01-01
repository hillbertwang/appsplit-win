$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Control.ps1'),[ref]$tokens,[ref]$errors)
$functionAst=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-OwnedEngine'},$true)
. ([scriptblock]::Create($functionAst.Extent.Text))
$engine='C:\test\sing-box.exe';$pidFile='mock-only'
$savedStart=[datetime]'2026-11-10T10:00:00Z'
$script:record=@{pid=100;startedUtc=$savedStart.ToUniversalTime().ToString('o')}
$script:process=[pscustomobject]@{Path=$engine;StartTime=$savedStart}
function Test-Path {param($LiteralPath);return $true}
function Get-Content {param($LiteralPath,[switch]$Raw,$Encoding);return ($script:record | ConvertTo-Json)}
function Get-Process {param($Id,$ErrorAction);return $script:process}
function Write-Event {param($Message)}
if ($null -eq (Get-OwnedEngine)) {throw 'Matching engine was not found.'}
$script:process=[pscustomobject]@{Path='C:\unrelated.exe';StartTime=$savedStart.AddDays(1)}
if ($null -ne (Get-OwnedEngine)) {throw 'Reused PID was treated as an owned engine.'}
$script:process=$null
if ($null -ne (Get-OwnedEngine)) {throw 'Missing process was treated as running.'}
$script:process=[pscustomobject]@{Path='C:\unrelated.exe';StartTime=$savedStart}
$caught=$false
try {Get-OwnedEngine | Out-Null} catch {$caught=$true}
if (!$caught) {throw 'Path mismatch with matching start time must remain an error.'}
Write-Output 'PASS: matching process, missing process, cross-reboot PID reuse, ownership mismatch.'
