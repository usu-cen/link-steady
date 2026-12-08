param([switch]$AllowActive)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Route-Policy.ps1')
. (Join-Path $PSScriptRoot 'Tunnel-Audit.ps1')
Set-Location -LiteralPath $script:BaseDir
Enter-TunnelAudit -RecoveryOnly
$c=Read-TunnelSettings
foreach($conflictName in $c.conflict_adapters){
 if((Get-NetAdapter -Name $conflictName -ErrorAction SilentlyContinue).Status -eq 'Up'){
  Write-Host "请先关闭冲突网卡 $conflictName，然后重新启动。" -ForegroundColor Yellow
  return
 }
}
if([string]::IsNullOrWhiteSpace($c.remote) -or $c.remote -match 'YOUR_RELAY_IP'){
 throw '请先在 client.json 中配置真实的中继服务器地址 remote（例如 203.0.113.10:51880）。'
}
if($c.remote -notmatch '^[^:\s]+:\d{1,5}$'){throw "中继服务器地址格式无效：$($c.remote)"}
if([string]::IsNullOrWhiteSpace($c.wifi)){throw '请先在 client.json 中配置主网卡名称 wifi。'}
if(Get-NetAdapter -Name LinkSteady -ErrorAction SilentlyContinue){throw 'LinkSteady adapter already exists'}
if($c.usb -eq $c.wifi){throw 'Secondary and primary adapters must be different'}
$allowActiveNow=$AllowActive -or ($c.auto_apply_mode -eq 'immediate')
if(!$allowActiveNow -and (Get-RunningTargets $c.target_process_regex).Count -gt 0){throw '请在受监测进程退出后启动隧道。'}
foreach($alias in @($c.wifi,$c.usb)){if($alias -match '["\r\n]'){throw 'Invalid network adapter name'}}
$keyPath=Join-Path $env:LOCALAPPDATA 'LinkSteady\linksteady.key'
if(!(Test-Path -LiteralPath $keyPath)){
 throw "未找到预共享密钥文件 $keyPath。请生成 32 字节十六进制密钥（如 openssl rand -hex 32）并同步到服务端与客户端。"
}
$clientExe=Join-Path $script:BaseDir 'link-steady-client.exe'
if(!(Test-Path -LiteralPath $clientExe)){throw "未找到客户端可执行文件 $clientExe，请先按 README 说明编译。"}
$argsList=@(
 '-remote',('"'+$c.remote+'"'),
 '-key',('"'+$keyPath+'"'),
 '-wifi',('"'+$c.wifi+'"'),
 '-stagger_ms',[int]$c.stagger_ms,
 '-dup_count',[int]$c.dup_count
)
if($c.usb){$argsList+=@('-usb',('"'+$c.usb+'"'));Write-Host "已启用可选副网卡 $($c.usb)"}else{Write-Host '单链路错峰冗余模式。'}
$client=$null;$watch=$null;$prevAllow=$env:LINKSTEADY_ALLOW_ACTIVE
try{
 if($allowActiveNow){$env:LINKSTEADY_ALLOW_ACTIVE='1'}
 $client=Start-Process -FilePath $clientExe -ArgumentList $argsList -NoNewWindow -PassThru
 if($c.auto_learn -and ![string]::IsNullOrWhiteSpace($c.target_process_regex)){
  $parentTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
  $ticks=$client.StartTime.ToUniversalTime().Ticks
  $argsWatch=@('-NoProfile','-NoLogo','-ExecutionPolicy','RemoteSigned','-File',('"'+(Join-Path $PSScriptRoot 'Watch-Routes.ps1')+'"'),$PID,$parentTicks,$client.Id,$ticks)
  $watch=Start-Process powershell.exe -ArgumentList $argsWatch -NoNewWindow -PassThru
 }
 while(!$client.WaitForExit(700)){
  if($watch -and $watch.HasExited){Write-Warning '路由发现任务已结束，当前隧道继续工作。';Enter-TunnelAudit -RecoveryOnly;$watch=$null}
 }
 if($client.ExitCode){throw "隧道退出码 $($client.ExitCode)"}
}finally{
 if($null -eq $prevAllow){Remove-Item Env:LINKSTEADY_ALLOW_ACTIVE -ErrorAction SilentlyContinue}else{$env:LINKSTEADY_ALLOW_ACTIVE=$prevAllow}
 if($client -and !$client.HasExited -and !$client.WaitForExit(3500)){$client.Kill();$client.WaitForExit()}
 if($watch -and !$watch.HasExited -and !$watch.WaitForExit(6500)){$watch.Kill();$watch.WaitForExit()}
 Enter-TunnelAudit -RecoveryOnly
}
