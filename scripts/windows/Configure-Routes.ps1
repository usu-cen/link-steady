$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'Route-Policy.ps1')
$c=Read-TunnelSettings
$idx=(Get-TunnelAdapter).ifIndex
$routeFile=Join-Path $script:BaseDir 'routes.txt'
$routes=@()
if(Test-Path -LiteralPath $routeFile){
 $routes=@(Get-Content -LiteralPath $routeFile -Encoding UTF8 | ForEach-Object {($_ -split '#')[0].Trim()} | Where-Object {$_} | Select-Object -Unique)
}
foreach($r in $routes){Assert-TunnelPrefix $r}
if($env:LINKSTEADY_ALLOW_ACTIVE -ne '1' -and $c.auto_apply_mode -ne 'immediate' -and (Get-RunningTargets $c.target_process_regex).Count -gt 0){
 throw '请在受监测进程退出后启动隧道，以免改变正在进行的连接路由。'
}
Set-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -NlMtuBytes 1360 -Dhcp Disabled -PolicyStore ActiveStore
New-NetIPAddress -InterfaceIndex $idx -IPAddress 10.99.0.2 -PrefixLength 32 -PolicyStore ActiveStore | Out-Null
[void](Add-TunnelRoutes $routes $idx)
