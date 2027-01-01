$ErrorActionPreference='Stop'
$toolRoot=Split-Path $PSScriptRoot -Parent
. (Join-Path $toolRoot 'NetworkConfig.ps1')
. (Join-Path $toolRoot 'ConnectionPreparation.ps1')
function Assert($Condition,$Message) { if (!$Condition) { throw $Message } }
$testRoot=Join-Path $toolRoot ('state\prep-test-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $testRoot 'state') -Force | Out-Null
$script:changes=@()
$script:routeIndex=22
$script:rules=@{}
$script:adapters=@(
 [pscustomobject]@{Name='Ethernet';ifIndex=21;Status='Disconnected';InterfaceGuid='wired-guid'},
 [pscustomobject]@{Name='WLAN';ifIndex=22;Status='Up';InterfaceGuid='wifi-guid'})
function Get-NetAdapter { param($Name,$ErrorAction); if ($Name) { return @($script:adapters | Where-Object {$_.Name -eq $Name}) }; return $script:adapters }
function Get-NetIPConfiguration { param($InterfaceIndex); return [pscustomobject]@{IPv4DefaultGateway=@('hotspot-gateway');IPv4Address=@('hotspot-address')} }
function Get-NetIPInterface { param($InterfaceIndex); return [pscustomobject]@{AddressFamily='IPv4';AutomaticMetric='Enabled';InterfaceMetric=30} }
function Set-NetIPInterface { param($InterfaceIndex,$AddressFamily,$AutomaticMetric,$InterfaceMetric,$PolicyStore);$script:changes+=@{index=$InterfaceIndex;automatic=$AutomaticMetric;metric=$InterfaceMetric;family=$AddressFamily;store=$PolicyStore} }
function Find-NetRoute { param($RemoteIPAddress); return [pscustomobject]@{DestinationPrefix='0.0.0.0/0';InterfaceIndex=$script:routeIndex} }
function Get-Process { param($ErrorAction);return @() }
function Get-AppxPackage { param($ErrorAction);return @() }
$script:fwSession=$null
function New-CimSession { param($ErrorAction); Assert ($null -eq $script:fwSession) 'Unclosed CIM session.'; $script:fwSession=[object]::new(); return $script:fwSession }
function Remove-CimSession { param($CimSession); Assert ([object]::ReferenceEquals($CimSession,$script:fwSession)) 'Mismatched CIM session.'; $script:fwSession=$null }
function Get-NetFirewallRule { param($Name,$Group,$CimSession,$ErrorAction); if($Name -and $script:rules.ContainsKey($Name)){return [pscustomobject]@{Name=$Name}}; if($Group){return @($script:rules.Keys | ForEach-Object {[pscustomobject]@{Name=$_}})} }
function New-NetFirewallRule { param($Name,$DisplayName,$Group,$Direction,$Action,$Program,$InterfaceAlias,$Profile,$CimSession); Assert ([object]::ReferenceEquals($CimSession,$script:fwSession)) 'New-NetFirewallRule must reuse shared CIM session.'; $script:rules[$Name]=$true }
function Remove-NetFirewallRule { param($Group,$Name,$ErrorAction); if($Group){$script:rules.Clear()} elseif($Name){$script:rules.Remove($Name)} }
$settings=[pscustomobject]@{wiredAlias='Ethernet';wifiAlias='WLAN';appPaths=@($PSCommandPath);protectedDirs=@()}
try {
 $r=Enable-SplitPreparation -Root $testRoot -Settings $settings
 Assert ($r.state -eq 'prepared') 'Preparation failed with cable unplugged.'
 Assert (@($script:changes | Where-Object {$_.index -eq 22 -and $_.metric -eq 1}).Count -eq 1) 'Hotspot not preferred.'
 Assert (@($script:changes | Where-Object {$_.index -eq 21 -and $_.metric -eq 5000}).Count -eq 1) 'Ethernet priority not reduced.'
 $backup=Get-Content -LiteralPath (Join-Path $testRoot 'state\connection-preparation.json') -Raw | ConvertFrom-Json
 Assert ($backup.interfaces.Count -eq 2 -and $script:rules.Count -eq 1) 'Backup/protection rule missing.'
 Enable-SplitPreparation -Root $testRoot -Settings $settings | Out-Null
 $again=Get-Content -LiteralPath (Join-Path $testRoot 'state\connection-preparation.json') -Raw | ConvertFrom-Json
 Assert ($again.at -eq $backup.at) 'Repeated preparation overwrote original settings.'
 $script:changes=@()
 Restore-SplitPreparation -Root $testRoot
 Assert ($script:changes[0].index -eq 21 -and $script:changes[-1].index -eq 22) 'Restore must restore Ethernet before Wi-Fi.'
 Assert ($script:rules.Count -eq 0 -and !(Test-Path -LiteralPath (Join-Path $testRoot 'state\connection-preparation.json'))) 'Restore left temporary resources.'
 $script:routeIndex=21
 $failed=$false
 try { Enable-SplitPreparation -Root $testRoot -Settings $settings | Out-Null } catch {$failed=$true}
 Assert ($failed -and $script:rules.Count -eq 0) 'Failed route verification did not roll back.'
 # Verify dynamic AppxPackage (Facebook.Muse & OpenAI.Codex) + install dir EXE discovery during Prepare.
 $script:routeIndex=22
 $museDir=Join-Path $testRoot 'mock-muse'
 $codexDir=Join-Path $testRoot 'mock-codex'
 $cursorDir=Join-Path $testRoot 'mock-cursor'
 New-Item -ItemType Directory -Path $museDir,$codexDir,$cursorDir -Force | Out-Null
 Set-Content -LiteralPath (Join-Path $museDir 'Muse.Root.exe') -Value '' -Encoding ASCII
 Set-Content -LiteralPath (Join-Path $codexDir 'codex.exe') -Value '' -Encoding ASCII
 Set-Content -LiteralPath (Join-Path $cursorDir 'Cursor.exe') -Value '' -Encoding ASCII
 function Get-AppxPackage {
     param($ErrorAction)
     return @(
         [pscustomobject]@{Name='Facebook.Muse';PackageFamilyName='Facebook.Muse_8xx8rvfyw5nnt';InstallLocation=$museDir},
         [pscustomobject]@{Name='OpenAI.Codex';PackageFamilyName='OpenAI.Codex_2p2nqsd0c76g0';InstallLocation=$codexDir},
         [pscustomobject]@{Name='Unrelated.App';PackageFamilyName='Unrelated.App_123';InstallLocation=$testRoot}
     )
 }
 $dynSettings=[pscustomobject]@{wiredAlias='Ethernet';wifiAlias='WLAN';appPaths=@($PSCommandPath,'C:\nonexistent\stale-codex.exe');protectedDirs=@($cursorDir)}
 Enable-SplitPreparation -Root $testRoot -Settings $dynSettings | Out-Null
 Assert ($script:rules.Count -eq 4) ("Expected 4 protected app rules (static+Muse+Codex+Cursor), got " + $script:rules.Count)
 Restore-SplitPreparation -Root $testRoot
 Write-Output 'PASS: preparation without cable, hotspot preference, app protection (static + dynamic Muse/Codex/Cursor), repeated preparation, restore order, failed-route rollback.'
} finally {
 if(Test-Path -LiteralPath $testRoot){Remove-Item -LiteralPath $testRoot -Recurse -Force}
}
