param(
 [int]$Seconds=25,
 [Parameter(Mandatory)][string]$ProcessPattern
)
$ErrorActionPreference='Stop'
# WFP event 5156 captures process name and destination IP/port for both UDP and TCP.
. (Join-Path $PSScriptRoot 'Tunnel-Audit.ps1')
$lease=$null
$start=Get-Date
try{
 $lease=Enter-TunnelAudit
 Write-Host "请在接下来 $Seconds 秒内让目标应用保持网络通信..."
 Start-Sleep -Seconds $Seconds
 $pids=@(Get-Process | Where-Object ProcessName -match $ProcessPattern | Select-Object -ExpandProperty Id)
 $out=@(foreach($conn in (Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)){
  if($conn.OwningProcess -notin $pids -or $conn.RemoteAddress -notmatch '^((\d+\.){3})\d+$'){continue}
  $prefix=$Matches[1]+'0/24'
  [pscustomobject]@{Process=(Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue).ProcessName;IP=$conn.RemoteAddress;Candidate24=$prefix;Protocol=6}
 })
 $out+=@(foreach($ev in (Get-WinEvent -FilterHashtable @{LogName='Security';Id=5156;StartTime=$start} -ErrorAction SilentlyContinue)){
  $xml=[xml]$ev.ToXml();$f=@{};foreach($v in $xml.Event.EventData.Data){$f[$v.Name]=$v.'#text'}
  if($f.Application -notmatch $ProcessPattern -or $f.Direction -ne '%%14593' -or $f.DestAddress -notmatch '^((\d+\.){3})\d+$'){continue}
  [pscustomobject]@{Process=[IO.Path]::GetFileName($f.Application);IP=$f.DestAddress;Candidate24=($Matches[1]+'0/24');Protocol=$f.Protocol}
 })
 $out | Sort-Object Process,IP,Protocol -Unique
}finally{Exit-TunnelAudit $lease}
