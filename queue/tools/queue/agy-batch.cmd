@echo off
setlocal
where pwsh.exe >nul 2>&1
if %ERRORLEVEL%==0 (
    pwsh.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-AgyBatchStep.ps1" %*
) else (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-AgyBatchStep.ps1" %*
)
exit /b %ERRORLEVEL%
