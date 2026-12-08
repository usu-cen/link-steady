function Get-LinkSteadyBaseDir {
 if((Test-Path -LiteralPath (Join-Path $PSScriptRoot 'client.json')) -or (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'link-steady-client.exe'))){
  return $PSScriptRoot
 }
 $parent=Split-Path $PSScriptRoot -Parent
 if($parent){
  $grand=Split-Path $parent -Parent
  if($grand -and ((Test-Path -LiteralPath (Join-Path $grand 'client.json')) -or (Test-Path -LiteralPath (Join-Path $grand 'client.example.json')) -or (Test-Path -LiteralPath (Join-Path $grand 'main.go')))){
   return $grand
  }
 }
 return $PSScriptRoot
}
$script:BaseDir=Get-LinkSteadyBaseDir

function Get-V4Range([string]$Prefix) {
 if($Prefix -notmatch '^((?:0|[1-9]\d{0,2})(?:\.(?:0|[1-9]\d{0,2})){3})/(\d{1,2})$'){throw "非法 IPv4 CIDR $Prefix"}
 $octets=$Matches[1].Split('.'); $bits=[int]$Matches[2]
 if($bits -gt 32){throw "非法前缀 $Prefix"}
 [long]$n=0; foreach($o in $octets){if([int]$o -gt 255){throw "非法地址 $Prefix"};$n=$n*256+[int]$o}
 [long]$size=[math]::Pow(2,32-$bits)
 if($n%$size){throw "非网段起始地址 $Prefix"}
 [pscustomobject]@{First=$n;Last=$n+$size-1}
}

$script:baseBlockedRanges=@(foreach($prefix in (
 '0.0.0.0/8','10.0.0.0/8','100.64.0.0/10','127.0.0.0/8','169.254.0.0/16','172.16.0.0/12',
 '192.0.0.0/24','192.0.2.0/24','192.31.196.0/24','192.52.193.0/24','192.88.99.0/24',
 '192.168.0.0/16','192.175.48.0/24','198.18.0.0/15','198.51.100.0/24','203.0.113.0/24','224.0.0.0/3'
)){Get-V4Range $prefix})
$script:relayBlockKey=''
$script:relayBlockRange=$null
$script:validPrefixes=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

function Get-RelayIPv4([string]$Remote){
 if([string]::IsNullOrWhiteSpace($Remote)){return $null}
 $hostPart=$Remote.Trim()
 $idx=$hostPart.LastIndexOf(':')
 if($idx -gt 0){$hostPart=$hostPart.Substring(0,$idx)}
 if($hostPart -match '^(\d{1,3}\.){3}\d{1,3}$'){
  try{[void](Get-V4Range ($hostPart+'/32'));return $hostPart}catch{return $null}
 }
 return $null
}

function Sync-RelayProtection([string]$Remote){
 $ip=Get-RelayIPv4 $Remote
 $key=if($ip){$ip}else{''}
 if($script:relayBlockKey -ne $key){
  $script:relayBlockKey=$key
  $script:relayBlockRange=if($ip){Get-V4Range ($ip+'/32')}else{$null}
  $script:validPrefixes.Clear()
 }
}

function Assert-TunnelPrefix([string]$Prefix){
 if($script:validPrefixes.Contains($Prefix)){return}
 $range=Get-V4Range $Prefix
 foreach($b in $script:baseBlockedRanges){
  if($range.First -le $b.Last -and $b.First -le $range.Last){throw "网段覆盖受保护地址 $Prefix"}
 }
 if($null -ne $script:relayBlockRange){
  if($range.First -le $script:relayBlockRange.Last -and $script:relayBlockRange.First -le $range.Last){throw "网段覆盖中继服务器地址 $Prefix"}
 }
 [void]$script:validPrefixes.Add($Prefix)
}

function Get-TunnelAdapter {
 $a=Get-NetAdapter -Name LinkSteady -ErrorAction Stop
 if($a.InterfaceDescription -notmatch 'LinkSteady|Wintun'){throw 'Unexpected LinkSteady adapter'}
 $a
}

function Add-TunnelRoutes([string[]]$Prefixes,[int]$Index){
 $unique=[Collections.Generic.List[string]]::new()
 $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($p in $Prefixes){
  if([string]::IsNullOrWhiteSpace($p)){continue}
  $t=$p.Trim()
  if($seen.Add($t)){Assert-TunnelPrefix $t;$unique.Add($t)}
 }
 if($unique.Count -eq 0){return @()}
 if((Get-TunnelAdapter).ifIndex -ne $Index){throw 'LinkSteady interface changed'}
 $existing=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($r in (Get-NetRoute -InterfaceIndex $Index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction SilentlyContinue)){
  if($r.DestinationPrefix){[void]$existing.Add($r.DestinationPrefix)}
 }
 $added=[Collections.Generic.List[string]]::new()
 foreach($p in $unique){
  if($existing.Contains($p)){continue}
  New-NetRoute -DestinationPrefix $p -InterfaceIndex $Index -NextHop 0.0.0.0 -RouteMetric 2 -PolicyStore ActiveStore -ErrorAction Stop | Out-Null
  [void]$existing.Add($p)
  $added.Add($p)
 }
 return @($added)
}

function Add-TunnelRoute([string]$Prefix,[int]$Index){
 [void](Add-TunnelRoutes @($Prefix) $Index)
}

function Read-TunnelSettings {
 $cfgPath=Join-Path $script:BaseDir 'client.json'
 if(!(Test-Path -LiteralPath $cfgPath)){
  throw "未找到配置文件 $cfgPath。请先将 client.example.json 复制为 client.json 并填写中继地址与主网卡。"
 }
 $c=Get-Content -LiteralPath $cfgPath -Encoding UTF8 -Raw | ConvertFrom-Json
 $defaults=@{
  remote=''
  wifi=''
  usb=''
  stagger_ms=20
  dup_count=2
  auto_learn=$true
  auto_apply_mode='immediate'
  quiet_seconds=45
  target_process_regex=''
  conflict_adapters=@()
 }
 foreach($name in $defaults.Keys){
  if(!$c.PSObject.Properties[$name]){$c | Add-Member NoteProperty $name $defaults[$name]}
 }
 if($null -eq $c.conflict_adapters){$c.conflict_adapters=@()}
 else{$c.conflict_adapters=@($c.conflict_adapters | ForEach-Object {[string]$_} | Where-Object {![string]::IsNullOrWhiteSpace($_)})}
 if($c.auto_learn -isnot [bool] -or $c.auto_apply_mode -notin 'after_session','on_restart','immediate' -or [int]$c.quiet_seconds -lt 1){
  throw '无效的自动路由发现配置'
 }
 if(![string]::IsNullOrWhiteSpace($c.target_process_regex)){[void][regex]::new($c.target_process_regex)}
 Sync-RelayProtection ([string]$c.remote)
 $c
}

function Test-TargetProcessName([string]$Name,[string]$Pattern){
 if([string]::IsNullOrWhiteSpace($Pattern)){return $false}
 $Name -notmatch 'Updater|CEF|WebView|Browser|CrashHandler' -and $Name -match $Pattern
}

function Get-RunningTargets([string]$Pattern){
 if([string]::IsNullOrWhiteSpace($Pattern)){return @()}
 @([Diagnostics.Process]::GetProcesses() | Where-Object {Test-TargetProcessName $_.ProcessName $Pattern} | Select-Object -ExpandProperty ProcessName -Unique)
}
