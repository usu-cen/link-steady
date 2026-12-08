param(
 [string]$RelayAddr='',
 [string]$Wifi='',
 [string]$TestTargetIP='1.1.1.1',
 [string]$DirectCheckIP='8.8.8.8',
 [string]$EchoHost='api.ipify.org',
 [ValidateSet(1,2,3)][int]$DupCount=2,
 [ValidateRange(5,50)][int]$StaggerMs=15
)
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Route-Policy.ps1')
Set-Location -LiteralPath $script:BaseDir
$cfg=Read-TunnelSettings
if([string]::IsNullOrWhiteSpace($RelayAddr)){$RelayAddr=$cfg.remote}
if([string]::IsNullOrWhiteSpace($Wifi)){$Wifi=$cfg.wifi}
$relayIP=Get-RelayIPv4 $RelayAddr
if(!$relayIP){throw "RelayAddr must contain an IPv4 address (got: $RelayAddr)"}
$dir=Join-Path $env:LOCALAPPDATA 'LinkSteady'
if(!(Test-Path -LiteralPath $dir)){New-Item -ItemType Directory -Path $dir -Force | Out-Null}
$log=Join-Path $dir 'verify.log'
if(Test-Path "$dir\loss-active"){Remove-Item -LiteralPath "$dir\loss-active"}
Start-Transcript -Path $log -Force | Out-Null
$client=$null
try {
 foreach($cn in $cfg.conflict_adapters){
  if((Get-NetAdapter -Name $cn -ErrorAction SilentlyContinue).Status -eq 'Up'){throw "Conflict TUN adapter $cn is active"}
 }
 if(Get-NetAdapter -Name LinkSteady -ErrorAction SilentlyContinue){throw 'Existing LinkSteady adapter found'}
 $clientExe=Join-Path $script:BaseDir 'link-steady-client.exe'
 $argStr="-remote `"$RelayAddr`" -wifi `"$Wifi`" -dup_count $DupCount -stagger_ms $StaggerMs -trace-ping -key `"$(Join-Path $dir 'linksteady.key')`""
 $client=Start-Process -FilePath $clientExe -ArgumentList $argStr -WorkingDirectory $script:BaseDir -WindowStyle Hidden -RedirectStandardOutput "$dir\verify-client.out" -RedirectStandardError "$dir\verify-client.err" -PassThru
 $deadline=(Get-Date).AddSeconds(35)
 do{
  if($client.HasExited){Get-Content "$dir\verify-client.err";throw 'Client exited'}
  $iface=Get-NetAdapter -Name LinkSteady -ErrorAction SilentlyContinue
  if($iface -and (Select-String -Quiet -SimpleMatch 'active=1' -Path "$dir\verify-client.err")){break}
  Start-Sleep -Milliseconds 500
 }while((Get-Date) -lt $deadline)
 if(!$iface -or !(Select-String -Quiet -SimpleMatch 'active=1' -Path "$dir\verify-client.err")){throw 'Handshake timeout'}
 $tempTestRoute=$null
 if(!(Get-NetRoute -DestinationPrefix "$TestTargetIP/32" -InterfaceAlias LinkSteady -ErrorAction SilentlyContinue)){
  $tempTestRoute=New-NetRoute -DestinationPrefix "$TestTargetIP/32" -InterfaceAlias LinkSteady -NextHop 0.0.0.0 -RouteMetric 2 -PolicyStore ActiveStore
 }
 try{
  foreach($ip in $TestTargetIP,$DirectCheckIP,$relayIP){
   $best=Find-NetRoute -RemoteIPAddress $ip | Where-Object {$_.PSObject.Properties['DestinationPrefix']} | Select-Object -First 1
   Write-Output "$ip interface=$($best.InterfaceAlias) prefix=$($best.DestinationPrefix)"
   if(($ip -eq $TestTargetIP) -ne ($best.InterfaceAlias -eq 'LinkSteady')){throw "Route mismatch for $ip"}
  }
  ping.exe -4 -n 3 -w 1500 $TestTargetIP
  $echoIP=(Resolve-DnsName $EchoHost -Type A | Where-Object IPAddress | Select-Object -First 1).IPAddress
  $echoRoute=New-NetRoute -DestinationPrefix "$echoIP/32" -InterfaceAlias LinkSteady -NextHop 0.0.0.0 -RouteMetric 2 -PolicyStore ActiveStore
  try{
   $echoFile=Join-Path $dir 'exit-echo.txt'
   & curl.exe -4 --noproxy '*' --max-time 15 --silent --show-error --output $echoFile --resolve ("${EchoHost}:443:"+$echoIP) "https://$EchoHost"
   $raw=Get-Content -Encoding UTF8 -Raw -LiteralPath $echoFile
   if($LASTEXITCODE -ne 0 -or $raw -notmatch [regex]::Escape($relayIP)){throw "Exit IP verification failed for $echoIP (got: $raw)"}
   Write-Output "verified_public_ip=$relayIP target=$echoIP"
  }finally{$echoRoute | Remove-NetRoute -Confirm:$false}
  Write-Output 'WAITING_FOR_LOSS_TEST'
  $deadline=(Get-Date).AddMinutes(3)
  while(!(Test-Path "$dir\loss-active") -and (Get-Date) -lt $deadline){Start-Sleep -Milliseconds 300}
  if(!(Test-Path "$dir\loss-active")){throw 'Loss test trigger timeout'}
  ping.exe -4 -n 100 -w 1000 $TestTargetIP
 }finally{
  if($tempTestRoute){$tempTestRoute | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue}
 }
}finally{
 if($client -and !$client.HasExited){
  Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
public class LinkSteadyConsole {
 [DllImport("kernel32")]public static extern bool FreeConsole();
 [DllImport("kernel32",SetLastError=true)]public static extern bool AttachConsole(uint pid);
 [DllImport("kernel32",SetLastError=true)]public static extern bool SetConsoleCtrlHandler(System.IntPtr handler,bool add);
 [DllImport("kernel32",SetLastError=true)]public static extern bool GenerateConsoleCtrlEvent(uint type,uint group);
}
"@
  [void][LinkSteadyConsole]::FreeConsole()
  if([LinkSteadyConsole]::AttachConsole($client.Id)){
   [void][LinkSteadyConsole]::SetConsoleCtrlHandler([IntPtr]::Zero,$true)
   $ok=[LinkSteadyConsole]::GenerateConsoleCtrlEvent(0,0);Start-Sleep -Milliseconds 500
   [IO.File]::WriteAllText((Join-Path $dir 'cleanup-result.txt'),"Ctrl+C sent=$ok ")
  }
  if(!$client.WaitForExit(6000)){[IO.File]::AppendAllText((Join-Path $dir 'cleanup-result.txt'),'forced=true ');$client.Kill();$client.WaitForExit()}
 }
 Start-Sleep -Seconds 2
 [IO.File]::AppendAllText((Join-Path $dir 'cleanup-result.txt'),"remaining_adapter=$(@(Get-NetAdapter -Name LinkSteady -ErrorAction SilentlyContinue).Count) remaining_routes=$(@(Get-NetRoute -InterfaceAlias LinkSteady -ErrorAction SilentlyContinue).Count)")
 Stop-Transcript | Out-Null
}
