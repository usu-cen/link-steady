[CmdletBinding(DefaultParameterSetName='Run')]
param(
 [Parameter(ParameterSetName='Run',Mandatory,Position=0)][int]$LauncherId,
 [Parameter(ParameterSetName='Run',Mandatory,Position=1)][long]$LauncherTicks,
 [Parameter(ParameterSetName='Run',Mandatory,Position=2)][int]$ClientId,
 [Parameter(ParameterSetName='Run',Mandatory,Position=3)][long]$ClientTicks,
 [Parameter(ParameterSetName='Test',Mandatory)][switch]$LoadFunctionsOnly
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Route-Policy.ps1')
. (Join-Path $PSScriptRoot 'Tunnel-Audit.ps1')
$c=if($LoadFunctionsOnly -and !(Test-Path -LiteralPath (Join-Path $script:BaseDir 'client.json'))){
 [pscustomobject]@{remote='';wifi='';usb='';stagger_ms=20;dup_count=2;auto_learn=$true;auto_apply_mode='immediate';quiet_seconds=45;target_process_regex='^(rtc-client)$';conflict_adapters=@()}
}else{
 Read-TunnelSettings
}
$routeFile=Join-Path $script:BaseDir 'routes.txt'
$maxAutoRoutes=80
$probeWindowSec=4
$probeDelaySec=4
$samePortBurstThreshold=3
$processBurstThreshold=5
$pending=@{}
$candidates=@{}
$recentFlows=[Collections.Generic.List[object]]::new()
$seenHits=@{}
$probeLogSeen=@{}
$atLimit=$false
$activeRoutes=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$activeRoutesSyncedAt=[DateTime]::MinValue
$routeCache=@{Stamp='';Slash24=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal);Other=@();AutoCount=0}

function Find-Owner([int]$ProcessId,[long]$Ticks){
 $p=Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
 if($p -and $p.StartTime.ToUniversalTime().Ticks -eq $Ticks){return $p}
}
function Sync-RouteCache([switch]$Force){
 $fi=[IO.FileInfo]::new($routeFile)
 if(!$fi.Exists){
  $routeCache.Stamp=''
  $routeCache.Slash24=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $routeCache.Other=@()
  $routeCache.AutoCount=0
  return
 }
 $stamp=$fi.LastWriteTimeUtc.Ticks.ToString()+':'+$fi.Length
 if(!$Force -and $routeCache.Stamp -eq $stamp){return}
 $slash24=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 $other=[Collections.Generic.List[object]]::new()
 $autoCount=0
 $lines=[IO.File]::ReadAllLines($routeFile,[Text.Encoding]::UTF8)
 foreach($line in $lines){
  $r=($line -split '#')[0].Trim()
  if(!$r){continue}
  if($r.EndsWith('/24')){
   [void]$slash24.Add($r)
   if($line -match '#\s*auto\s'){$autoCount++}
  }else{
   try{
    $range=Get-V4Range $r
    $other.Add([pscustomobject]@{Prefix=$r;First=$range.First;Last=$range.Last})
   }catch{}
  }
 }
 $routeCache.Stamp=$stamp
 $routeCache.Slash24=$slash24
 $routeCache.Other=@($other)
 $routeCache.AutoCount=$autoCount
 if($autoCount -lt $maxAutoRoutes){$script:atLimit=$false}
}
function Find-CoveredPrefix([string]$IP,[string]$Prefix24){
 Sync-RouteCache
 if($routeCache.Slash24.Contains($Prefix24)){return $Prefix24}
 if($routeCache.Other.Count -gt 0){
  $target=Get-V4Range ($IP+'/32')
  foreach($o in $routeCache.Other){
   if($o.First -le $target.First -and $o.Last -ge $target.Last){return $o.Prefix}
  }
 }
 return $null
}
function Sync-ActiveRoutes([int]$Index,[switch]$Force){
 $now=[DateTime]::UtcNow
 if(!$Force -and ($now-$script:activeRoutesSyncedAt).TotalSeconds -lt 30){return}
 $set=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($r in (Get-NetRoute -InterfaceIndex $Index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction SilentlyContinue)){
  if($r.Protocol -eq 'NetMgmt' -and $r.DestinationPrefix){[void]$set.Add($r.DestinationPrefix)}
 }
 $script:activeRoutes=$set
 $script:activeRoutesSyncedAt=$now
}
function Save-TunnelPrefix([string]$Prefix,[string]$Name,[string]$IP,[int]$Port){
 Assert-TunnelPrefix $Prefix
 $target=Get-V4Range ($IP+'/32')
 if(!(Test-Path -LiteralPath $routeFile)){
  [IO.File]::WriteAllText($routeFile,"# One IPv4 CIDR per line.`r`n",[Text.UTF8Encoding]::new($false))
 }
 $temp=$null
 $f=[IO.File]::Open($routeFile,'Open','Read',([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
 try{
  $reader=[IO.StreamReader]::new($f,[Text.Encoding]::UTF8,$true,4096,$true)
  try{$content=$reader.ReadToEnd();$encoding=$reader.CurrentEncoding}finally{$reader.Dispose()}
  $count=0
  foreach($line in $content.Split([char]10)){
   $r=($line -split '#')[0].Trim()
   if(!$r){continue}
   if($r -eq $Prefix){return 'covered:'+$r}
   if(!$r.EndsWith('/24')){
    $range=Get-V4Range $r
    if($range.First -le $target.First -and $range.Last -ge $target.Last){return 'covered:'+$r}
   }elseif($line -match '#\s*auto\s'){
    $count++
   }
  }
  if($count -ge $maxAutoRoutes){return 'limit'}
  $separator=if($content -and !$content.EndsWith("`n")){"`r`n"}else{''}
  $entry=$separator+$Prefix+' # auto '+(Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')+' '+$Name+' ('+$IP+':'+$Port+")`r`n"
  $temp=$routeFile+'.'+[Guid]::NewGuid().ToString('N')+'.tmp'
  $dst=[IO.File]::Open($temp,'CreateNew','Write','None')
  try{$f.Position=0;$f.CopyTo($dst);$bytes=$encoding.GetBytes($entry);$dst.Write($bytes,0,$bytes.Length);$dst.Flush($true)}finally{$dst.Dispose()}
  [IO.File]::Replace($temp,$routeFile,[System.Management.Automation.Language.NullString]::Value)
  return 'added'
 }finally{$f.Dispose();if($temp -and [IO.File]::Exists($temp)){[IO.File]::Delete($temp)}}
}
function Record-FlowActivity([DateTime]$EventTimeUtc,[string]$Name,[string]$Prefix,[int]$Port){
 $recentFlows.Add([pscustomobject]@{Time=$EventTimeUtc;Name=$Name;Prefix=$Prefix;Port=$Port})
}
function Test-ProbeBurst($Cand){
 $portPrefixes=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 $procPrefixes=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($ev in $recentFlows){
  if($ev.Name -ne $Cand.Name){continue}
  if([math]::Abs(($ev.Time-$Cand.SeenAt).TotalSeconds) -gt $probeWindowSec){continue}
  [void]$procPrefixes.Add($ev.Prefix)
  if($ev.Port -eq $Cand.Port){[void]$portPrefixes.Add($ev.Prefix)}
 }
 if($portPrefixes.Count -ge $samePortBurstThreshold){
  return [pscustomobject]@{Blocked=$true;Key="port:$($Cand.Port)";Detail="端口 $($Cand.Port) 的批量测速探测（${probeWindowSec} 秒内 $($portPrefixes.Count) 个网段）"}
 }
 if($procPrefixes.Count -ge $processBurstThreshold){
  return [pscustomobject]@{Blocked=$true;Key='proc';Detail="短时批量测速探测（${probeWindowSec} 秒内 $($procPrefixes.Count) 个网段）"}
 }
 return [pscustomobject]@{Blocked=$false;Key='';Detail=''}
}
function Log-CacheHit([string]$Name,[string]$IP,[int]$Port,[string]$Matched,[int]$Index){
 $hitKey="$Name|$Matched"
 $now=[DateTime]::UtcNow
 if(!$seenHits.ContainsKey($hitKey) -or ($now-$seenHits[$hitKey]).TotalSeconds -ge 180){
  $seenHits[$hitKey]=$now
  if($Index -gt 0 -and !$script:activeRoutes.Contains($Matched)){Sync-ActiveRoutes $Index}
  $isActive=$script:activeRoutes.Contains($Matched)
  $tag=if($isActive){'已生效网段'}else{'待生效网段'}
  Write-Host "[缓存命中] $Name ($IP`:$Port) 命中$tag $Matched"
 }
}
function Commit-Candidate($Cand,[int]$Index){
 $prefix=$Cand.Prefix;$name=$Cand.Name;$ip=$Cand.IP;$port=$Cand.Port
 $fileLock=[Threading.Mutex]::new($false,'Global\LinkSteady-RouteFile')
 $held=$false
 try{
  try{$held=$fileLock.WaitOne(5000)}catch [Threading.AbandonedMutexException]{$held=$true}
  if(!$held){throw '网段文件写入超时'}
  $result=Save-TunnelPrefix $prefix $name $ip $port
 }finally{if($held){$fileLock.ReleaseMutex()};$fileLock.Dispose()}
 if($result -eq 'limit'){
  if(!$script:atLimit){Write-Host "[自动学习] 已达 $maxAutoRoutes 条上限，停止新增。";$script:atLimit=$true}
  return
 }
 if($result -like 'covered:*'){
  Sync-RouteCache -Force
  Log-CacheHit $name $ip $port ($result.Substring(8)) $Index
  return
 }
 if($result -ne 'added'){return}
 Sync-RouteCache -Force
 $pending[$prefix]=@{Last=[DateTime]::UtcNow;IdleSince=$null}
 $action=switch($c.auto_apply_mode){on_restart{'下次启动时生效'} immediate{'运行中立即生效，正在热切换'} default{'等会话结束后热生效'}}
 Write-Host "[自动学习] 已记录 $prefix（$name），$action。"
}
function Prune-RecentFlows([DateTime]$NowUtc){
 if($recentFlows.Count -eq 0){return}
 $ref=$NowUtc
 foreach($ev in $recentFlows){if($ev.Time -gt $ref){$ref=$ev.Time}}
 $cutoff=$ref.AddSeconds(-($probeWindowSec*3))
 foreach($cand in $candidates.Values){
  $need=$cand.SeenAt.AddSeconds(-$probeWindowSec)
  if($need -lt $cutoff){$cutoff=$need}
 }
 $keep=[Collections.Generic.List[object]]::new()
 foreach($ev in $recentFlows){if($ev.Time -ge $cutoff){$keep.Add($ev)}}
 $script:recentFlows=$keep
}
function Flush-Candidates([DateTime]$NowUtc,[int]$Index,[switch]$ForceMature){
 if($candidates.Count){
  foreach($prefix in @($candidates.Keys)){
   $cand=$candidates[$prefix]
   $burst=Test-ProbeBurst $cand
   if($burst.Blocked){
    $candidates.Remove($prefix)
    $logKey="$($cand.Name)|$($burst.Key)"
    if(!$probeLogSeen.ContainsKey($logKey) -or ($NowUtc-$probeLogSeen[$logKey]).TotalSeconds -ge 15){
     $probeLogSeen[$logKey]=$NowUtc
     Write-Host "[自动学习] 防测速：已忽略 $($cand.Name) $($burst.Detail)"
    }
    continue
   }
   if($ForceMature -or ($NowUtc-$cand.QueuedAt).TotalSeconds -ge $probeDelaySec){
    $candidates.Remove($prefix)
    Commit-Candidate $cand $Index
   }
  }
 }
 Prune-RecentFlows $NowUtc
}
function Read-Flow($record,[int]$Index){
 $xml=[xml]$record.ToXml();$f=@{}
 foreach($v in $xml.Event.EventData.Data){$f[$v.Name]=$v.'#text'}
 if($f.Direction -ne '%%14593' -or $f.Protocol -ne '17'){return}
 $name=[IO.Path]::GetFileNameWithoutExtension($f.Application)
 if(!(Test-TargetProcessName $name $c.target_process_regex)){return}
 $port=0
 if(![int]::TryParse($f.DestPort,[ref]$port) -or $port -lt 1 -or $port -gt 65535){return}
 if($port -in 53,80,443,123,1900,5353,51880){return}
 $ip=$f.DestAddress
 if($ip -notmatch '^(\d+\.\d+\.\d+)\.\d+$'){return}
 $prefix=$Matches[1]+'.0/24'
 try{Assert-TunnelPrefix ($ip+'/32');Assert-TunnelPrefix $prefix}catch{return}
 $nowUtc=[DateTime]::UtcNow
 $evTime=if($record.TimeCreated){$record.TimeCreated.ToUniversalTime()}else{$nowUtc}
 Record-FlowActivity $evTime $name $prefix $port
 $matched=Find-CoveredPrefix $ip $prefix
 if($matched){
  Log-CacheHit $name $ip $port $matched $Index
  return
 }
 if($pending.ContainsKey($prefix)){$pending[$prefix].Last=$nowUtc;$pending[$prefix].IdleSince=$null;return}
 if($candidates.ContainsKey($prefix)){return}
 $candidates[$prefix]=@{Prefix=$prefix;Name=$name;IP=$ip;Port=$port;SeenAt=$evTime;QueuedAt=$nowUtc}
}
function Test-RouteIdle([string]$Prefix){
 $procs=@([Diagnostics.Process]::GetProcesses() | Where-Object {Test-TargetProcessName $_.ProcessName $c.target_process_regex})
 if(!$procs.Count){return 'Exited'}
 $ids=@($procs.Id)
 if(@(Get-NetUDPEndpoint -ErrorAction Stop | Where-Object OwningProcess -in $ids).Count){return 'Busy'}
 $base=$Prefix.Substring(0,$Prefix.LastIndexOf('.')+1)
 if(@(Get-NetTCPConnection -ErrorAction Stop | Where-Object {$_.OwningProcess -in $ids -and $_.RemoteAddress.StartsWith($base)}).Count){return 'Busy'}
 return 'Idle'
}
function Update-Pending([int]$Index){
 if(!$pending.Count -or $c.auto_apply_mode -eq 'on_restart'){return}
 $ready=[Collections.Generic.List[string]]::new()
 foreach($prefix in @($pending.Keys)){
  if($c.auto_apply_mode -eq 'after_session'){
   $p=$pending[$prefix]
   $state=Test-RouteIdle $prefix
   if($state -eq 'Busy'){$p.IdleSince=$null;continue}
   if($state -eq 'Idle'){
    if(!$p.IdleSince){$p.IdleSince=[datetime]::UtcNow}
    if(([datetime]::UtcNow-$p.IdleSince).TotalSeconds -lt $c.quiet_seconds){continue}
   }
   if((Test-RouteIdle $prefix) -ne $state){$p.IdleSince=$null;continue}
  }
  $ready.Add($prefix)
 }
 if($ready.Count -eq 0){return}
 Sync-RouteCache
 $toApply=[Collections.Generic.List[string]]::new()
 foreach($prefix in $ready){
  if($routeCache.Slash24.Contains($prefix)){$toApply.Add($prefix)}
  $pending.Remove($prefix)
 }
 if($toApply.Count -gt 0){
  $added=@(Add-TunnelRoutes $toApply $Index)
  foreach($prefix in $toApply){[void]$script:activeRoutes.Add($prefix)}
  foreach($prefix in $added){Write-Host "[自动学习] 已热生效 $prefix"}
 }
}
if($LoadFunctionsOnly){return}
if([string]::IsNullOrWhiteSpace($c.target_process_regex)){
 Write-Host '[自动学习] 未配置 target_process_regex，跳过自动路由发现。'
 return
}
$launcher=Find-Owner $LauncherId $LauncherTicks
$client=Find-Owner $ClientId $ClientTicks
if(!$client){return}
$lease=$null
try{
 if(!$launcher){return}
 while(!$client.HasExited -and !$launcher.HasExited){
  $address=Get-NetIPAddress -InterfaceAlias LinkSteady -IPAddress 10.99.0.2 -ErrorAction SilentlyContinue
  if($address){break}
  Start-Sleep -Milliseconds 300
 }
 if(!$address -or $client.HasExited -or $launcher.HasExited){return}
 $idx=(Get-TunnelAdapter).ifIndex
 Sync-RouteCache -Force
 Sync-ActiveRoutes $idx -Force
 $cursor=(Get-WinEvent -LogName Security -MaxEvents 1).RecordId
 $lease=Enter-TunnelAudit
 Write-Host "[自动学习] 正在监测目标进程 ($($c.auto_apply_mode)，上限 $maxAutoRoutes 条，已启用防测速过滤)。"
 while(!$client.HasExited -and !$launcher.HasExited){
  $high=(Get-WinEvent -LogName Security -MaxEvents 1).RecordId
  if($high -lt $cursor){$cursor=0}
  if($high -gt $cursor){
   $xpath="*[System[EventID=5156 and EventRecordID > $cursor and EventRecordID <= $high] and EventData[Data[@Name='Direction']='%%14593' and Data[@Name='Protocol']='17']]"
   $query=[Diagnostics.Eventing.Reader.EventLogQuery]::new('Security',[Diagnostics.Eventing.Reader.PathType]::LogName,$xpath)
   $reader=[Diagnostics.Eventing.Reader.EventLogReader]::new($query)
   try{while($record=$reader.ReadEvent()){try{Read-Flow $record $idx;$cursor=$record.RecordId}finally{$record.Dispose()}}}finally{$reader.Dispose()}
   $cursor=$high
  }
  Flush-Candidates ([DateTime]::UtcNow) $idx
  Update-Pending $idx
  [void]$client.WaitForExit(2000)
 }
}finally{
 try{Exit-TunnelAudit $lease}finally{if((!$launcher -or $launcher.HasExited) -and !$client.HasExited){$client.Kill()}}
}
