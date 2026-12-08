$ErrorActionPreference='Stop'
$a=Get-NetAdapter -Name LinkSteady -ErrorAction SilentlyContinue
if(!$a){Write-Output 'LinkSteady already removed';return}
if($a.InterfaceDescription -notmatch 'LinkSteady|Wintun'){throw 'Unexpected adapter type'}
if(Get-Process link-steady-client -ErrorAction SilentlyContinue){throw 'Stop link-steady-client before cleanup'}
Get-NetRoute -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object Protocol -eq NetMgmt | Remove-NetRoute -Confirm:$false
$nic=Get-CimInstance Win32_NetworkAdapter -Filter ("InterfaceIndex="+$a.ifIndex)
if($nic.PNPDeviceID -like 'SWD\WINTUN\*'){
 & pnputil.exe /remove-device $nic.PNPDeviceID
 if($LASTEXITCODE){throw "Cannot remove $($nic.PNPDeviceID)"}
}
