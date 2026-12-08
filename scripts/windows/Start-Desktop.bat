@echo off
setlocal
set "DESK_EXE=%~dp0..\..\link-steady-desktop.exe"
if not exist "%DESK_EXE%" set "DESK_EXE=%~dp0link-steady-desktop.exe"
powershell.exe -NoProfile -Command "$p=[IO.Path]::GetFullPath($env:DESK_EXE); if(-not (Test-Path -LiteralPath $p)){ throw ('Not found: ' + $p) }; Start-Process -Verb RunAs -FilePath $p -WorkingDirectory ([IO.Path]::GetDirectoryName($p))"
if errorlevel 1 pause
