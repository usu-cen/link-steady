@echo off
set "LINKSTEADY_SCRIPT=%~dp0Start-Tunnel.ps1"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "try { $q=[char]34; $p=$env:LINKSTEADY_SCRIPT; if(-not (Test-Path -LiteralPath $p)){ throw ('Not found: ' + $p) }; Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList ('-NoProfile -NoExit -ExecutionPolicy Bypass -File ' + $q + $p + $q) } catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }"
if errorlevel 1 pause
