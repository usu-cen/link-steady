param([switch]$Launch,[switch]$AllowActive)
$ErrorActionPreference='Stop'
$ProgressPreference='SilentlyContinue'
$utf=[Text.UTF8Encoding]::new($false)
[Console]::InputEncoding=$utf
[Console]::OutputEncoding=$utf
$OutputEncoding=$utf
. (Join-Path $PSScriptRoot 'Route-Policy.ps1')
Set-Location -LiteralPath $script:BaseDir
if($Launch){& (Join-Path $PSScriptRoot 'Start-Tunnel.ps1') -AllowActive:$AllowActive;exit $LASTEXITCODE}

function Save-Text($path,$value){
 $tmp=$path+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
 try{[IO.File]::WriteAllText($tmp,$value,$utf);[IO.File]::Replace($tmp,$path,[Management.Automation.Language.NullString]::Value)}
 finally{if([IO.File]::Exists($tmp)){[IO.File]::Delete($tmp)}}
}
function Get-LiveTargets {
 $pattern=(Read-TunnelSettings).target_process_regex
 @(Get-RunningTargets $pattern)
}
function Get-WlanInterfaceLines {
 $info=[Diagnostics.ProcessStartInfo]::new()
 $info.FileName=Join-Path $env:SystemRoot 'System32\netsh.exe'
 $info.Arguments='wlan show interfaces'
 $info.UseShellExecute=$false
 $info.CreateNoWindow=$true
 $info.RedirectStandardOutput=$true
 $proc=[Diagnostics.Process]::Start($info)
 try {
  $buffer=[IO.MemoryStream]::new()
  try {
   $proc.StandardOutput.BaseStream.CopyTo($buffer)
   $proc.WaitForExit()
   if($proc.ExitCode -ne 0){return}
   $bytes=$buffer.ToArray()
   try {$output=[Text.UTF8Encoding]::new($false,$true).GetString($bytes)}
   catch [Text.DecoderFallbackException] {$output=[Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage).GetString($bytes)}
   $output -split '\r?\n'
  } finally {$buffer.Dispose()}
 } finally {$proc.Dispose()}
}
function Get-DeskState([string]$MonitorWifi) {
 $cfg=Read-TunnelSettings
 if(!$MonitorWifi){$MonitorWifi=$cfg.wifi}
 $adapters=@(Get-NetAdapter | Where-Object Status -eq Up | Select-Object -ExpandProperty Name)
 $activeSet=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 foreach($r in (Get-NetRoute -InterfaceAlias LinkSteady -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction SilentlyContinue)){
  if($r.Protocol -eq 'NetMgmt' -and $r.DestinationPrefix){[void]$activeSet.Add($r.DestinationPrefix)}
 }
 $entrySet=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
 $routeFile=Join-Path $script:BaseDir 'routes.txt'
 $entries=@()
 if(Test-Path -LiteralPath $routeFile){
  $entries=@(foreach($line in Get-Content -LiteralPath $routeFile -Encoding UTF8){
   $parts=$line -split '#',2;$cidr=$parts[0].Trim();if(!$cidr){continue}
   [void]$entrySet.Add($cidr)
   $source='手动';$date=''
   if($parts.Count -gt 1 -and $parts[1].Trim() -match '^auto\s+(\S+)\s+(.+?)\s+\('){$date=$Matches[1];$source=$Matches[2]}
   @{cidr=$cidr;source=$source;date=$date;active=$activeSet.Contains($cidr)}
  })
 }
 foreach($prefix in $activeSet){
  if($entrySet.Contains($prefix)){continue}
  try{Assert-TunnelPrefix $prefix}catch{continue}
  $entries+=@{cidr=$prefix;source='当前会话';date='';active=$true;removed=$true}
 }
 $w=@{};$selected=$false
 foreach($line in (Get-WlanInterfaceLines)){
  if($line -notmatch '^\s*([^:]+?)\s*:\s*(.*?)\s*$'){continue}
  $label=$Matches[1].Trim();$v=$Matches[2]
  if($label -in 'Name','名称','名称 '){$selected=($v -eq $MonitorWifi);continue}
  if(!$selected){continue}
  switch -Regex ($label){
   '^SSID$' {$w.ssid=$v} '^(AP )?BSSID$' {$w.bssid=$v}
   '^(Channel|信道|频道)$' {$w.channel=$v}
   '^(Signal|信号)$' {if($v -match '(\d+)'){$w.signal=[int]$Matches[1]}}
   '^RSSI$' {if($v -match '-?\d+'){$w.rssi=[int]$Matches[0]}}
   '^(Receive rate|接收速率)' {$w.rx=$v} '^(Transmit rate|传输速率|发送速率)' {$w.tx=$v}
  }
 }
 $conflictName=''
 foreach($cn in $cfg.conflict_adapters){if($cn -in $adapters){$conflictName=$cn;break}}
 @{
  config=$cfg
  adapters=$adapters
  routes=$entries
  targets=@(Get-LiveTargets)
  wifi=$w
  conflict=($conflictName -ne '')
  conflictName=$conflictName
  tun=('LinkSteady' -in $adapters)
  external=[bool](Get-Process link-steady-client -ErrorAction SilentlyContinue)
 }
}
function Invoke-Desk($req){
 switch($req.op){
 'state' { Get-DeskState $req.monitorWifi }
 'targets' { @{targets=@(Get-LiveTargets)} }
 'cleanup' {
  if(Get-Process link-steady-client -ErrorAction SilentlyContinue){throw '隧道运行中，请先安全停止。'}
  & (Join-Path $PSScriptRoot 'Cleanup-Routes.ps1') | Out-Null
  . (Join-Path $PSScriptRoot 'Tunnel-Audit.ps1')
  Enter-TunnelAudit -RecoveryOnly
  @{ok=$true}
 }
 'config' {
  $c=Read-TunnelSettings;$v=$req.config
  if($v.dup_count -notin 1,2,3 -or $v.stagger_ms -notin (5..50) -or [int]$v.quiet_seconds -lt 1 -or $v.auto_apply_mode -notin 'after_session','immediate','on_restart' -or $v.auto_learn -isnot [bool]){throw '配置值无效'}
  foreach($name in 'stagger_ms','dup_count','quiet_seconds'){if($v.$name -isnot [int] -and $v.$name -isnot [long]){throw '请输入整数'}}
  $remote=[string]$v.remote
  if([string]::IsNullOrWhiteSpace($remote) -or $remote -notmatch '^[^:\s]+:\d{1,5}$'){throw '请输入有效的中继地址（host:port）'}
  $all=@(Get-NetAdapter | Select-Object -ExpandProperty Name)
  if(!$v.wifi -or $v.wifi -notin ($all+@($c.wifi)) -or ($v.usb -and ($v.usb -eq $v.wifi -or $v.usb -notin ($all+@($c.usb,'@iphone'))))){throw '请选择有效且不同的网卡'}
  $regex=[string]$v.target_process_regex
  if($regex.Length -gt 500){throw '进程正则过长'}
  if(![string]::IsNullOrWhiteSpace($regex)){[void][regex]::new($regex)}
  $conflicts=@()
  if($null -ne $v.conflict_adapters){
   $conflicts=@($v.conflict_adapters | ForEach-Object {[string]$_} | ForEach-Object {$_.Trim()} | Where-Object {$_} | Select-Object -Unique)
  }
  $c.remote=$remote.Trim()
  $c.wifi=$v.wifi
  $c.usb=$v.usb
  $c.stagger_ms=$v.stagger_ms
  $c.dup_count=$v.dup_count
  $c.auto_learn=$v.auto_learn
  $c.auto_apply_mode=$v.auto_apply_mode
  $c.quiet_seconds=$v.quiet_seconds
  $c.target_process_regex=$regex
  $c.conflict_adapters=$conflicts
  Save-Text (Join-Path $script:BaseDir 'client.json') (($c|ConvertTo-Json -Depth 5)+[Environment]::NewLine)
  Sync-RelayProtection $c.remote
  @{ok=$true}
 }
 {$_ -in 'add','delete'} {
  [void](Read-TunnelSettings)
  $cidr=[string]$req.cidr;Assert-TunnelPrefix $cidr
  $lock=[Threading.Mutex]::new($false,'Global\LinkSteady-RouteFile');$held=$false
  try{
   try{$held=$lock.WaitOne(4000)}catch [Threading.AbandonedMutexException]{$held=$true}
   if(!$held){throw '网段文件正在写入，请重试'}
   $p=Join-Path $script:BaseDir 'routes.txt'
   if(!(Test-Path -LiteralPath $p)){[IO.File]::WriteAllText($p,"# One IPv4 CIDR per line.`r`n",$utf)}
   $lines=[IO.File]::ReadAllLines($p);$has=$false
   $kept=@(foreach($line in $lines){if(($line -split '#')[0].Trim() -eq $cidr){$has=$true;if($req.op -eq 'delete'){continue}};$line})
   if($req.op -eq 'add'){if($has){throw '该网段已存在'};$kept+=$cidr}elseif(!$has){throw '该网段不存在'}
   Save-Text $p (($kept -join [Environment]::NewLine)+[Environment]::NewLine)
  }finally{if($held){$lock.ReleaseMutex()};$lock.Dispose()}
  @{ok=$true}
 }
 'apply' {
  if(!(Get-Process link-steady-client -ErrorAction SilentlyContinue)){throw '隧道未运行，请先启动隧道。'}
  [void](Read-TunnelSettings)
  $idx=(Get-TunnelAdapter).ifIndex
  $lock=[Threading.Mutex]::new($false,'Global\LinkSteady-RouteFile');$held=$false
  try{
   try{$held=$lock.WaitOne(4000)}catch [Threading.AbandonedMutexException]{$held=$true}
   if(!$held){throw '网段文件正在写入，请重试'}
   $p=Join-Path $script:BaseDir 'routes.txt'
   $routes=if(Test-Path -LiteralPath $p){@(Get-Content -LiteralPath $p -Encoding UTF8 | ForEach-Object {($_ -split '#')[0].Trim()} | Where-Object {$_} | Select-Object -Unique)}else{@()}
   $applied=@(Add-TunnelRoutes $routes $idx)
   @{ok=$true;applied=$applied;count=$applied.Count}
  }finally{if($held){$lock.ReleaseMutex()};$lock.Dispose()}
 }
 default {throw '未知操作'}
 }
}
while($null -ne ($line=[Console]::ReadLine())){
 try{$req=$line.TrimStart([char]0xFEFF)|ConvertFrom-Json;$value=Invoke-Desk $req;$reply=@{data=$value}}
 catch{$reply=@{error=$_.Exception.Message}}
 [Console]::WriteLine(($reply|ConvertTo-Json -Depth 8 -Compress))
}
