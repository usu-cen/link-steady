$auditDir=Join-Path $env:LOCALAPPDATA 'LinkSteady'
$auditStateFile=Join-Path $auditDir 'wfp-audit-original.txt'
if(!('LinkSteadyConnectionAudit' -as [type])){
 Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.ComponentModel;
public static class LinkSteadyConnectionAudit {
 [StructLayout(LayoutKind.Sequential)] struct Policy { public Guid Id; public uint Flags; public Guid Category; }
 static Guid Id = new Guid("0CCE9226-69AE-11D9-BED3-505054503030");
 [DllImport("advapi32",SetLastError=true)] static extern bool AuditQuerySystemPolicy(ref Guid id,uint count,out IntPtr data);
 [DllImport("advapi32")] static extern void AuditFree(IntPtr data);
 static Policy Read(){IntPtr ptr;if(!AuditQuerySystemPolicy(ref Id,1,out ptr))throw new Win32Exception();try{return (Policy)Marshal.PtrToStructure(ptr,typeof(Policy));}finally{AuditFree(ptr);}}
 public static uint Get(){return Read().Flags;}
}
"@
}
function Restore-TunnelAudit {
 if(Test-Path -LiteralPath $auditStateFile){
  $original=[uint32][IO.File]::ReadAllText($auditStateFile)
  & auditpol.exe /set '/subcategory:{0CCE9226-69AE-11D9-BED3-505054503030}' /success:disable | Out-Null
  if($LASTEXITCODE){throw '无法恢复 WFP 成功审计'}
  for($i=0;$i -lt 20 -and [LinkSteadyConnectionAudit]::Get() -ne $original;$i++){Start-Sleep -Milliseconds 100}
  if([LinkSteadyConnectionAudit]::Get() -ne $original){throw "WFP 审计原值 $original 尚未恢复"}
  [IO.File]::Delete($auditStateFile)
 }
}
function Enter-TunnelAudit([switch]$RecoveryOnly){
 if(!(Test-Path -LiteralPath $auditDir)){New-Item -ItemType Directory -Path $auditDir -Force | Out-Null}
 $lock=[Threading.Mutex]::new($false,'Global\LinkSteady-WfpAudit')
 try {$held=$lock.WaitOne(0)}catch [Threading.AbandonedMutexException]{$held=$true}
 if(!$held){$lock.Dispose();if($RecoveryOnly){return};throw '已有 WFP 捕获任务正在运行'}
 try {
  Restore-TunnelAudit
  if(!$RecoveryOnly){
   $original=[LinkSteadyConnectionAudit]::Get()
   if(($original -band 1) -eq 0){
    $tmp=$auditStateFile+'.new'
    [IO.File]::WriteAllText($tmp,[string]$original)
    [IO.File]::Move($tmp,$auditStateFile)
    & auditpol.exe /set '/subcategory:{0CCE9226-69AE-11D9-BED3-505054503030}' /success:enable | Out-Null
    if($LASTEXITCODE){throw '无法开启 WFP 成功审计'}
    for($i=0;$i -lt 20 -and (([LinkSteadyConnectionAudit]::Get() -band 1) -eq 0);$i++){Start-Sleep -Milliseconds 100}
    if(([LinkSteadyConnectionAudit]::Get() -band 1) -eq 0){throw 'WFP 成功审计尚未开启'}
   }
   return $lock
  }
 }catch{try{Restore-TunnelAudit}finally{$lock.ReleaseMutex();$lock.Dispose()};throw}
 $lock.ReleaseMutex();$lock.Dispose()
}
function Exit-TunnelAudit($Lock){
 if($Lock){try{Restore-TunnelAudit}finally{$Lock.ReleaseMutex();$Lock.Dispose()}}
}
