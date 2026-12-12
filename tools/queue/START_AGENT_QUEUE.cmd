@echo off
rem A project's tools\queue\START_AGENT_QUEUE.cmd: runs the shared engine's launcher. The engine is found by
rem Use-QueueEngine.ps1 (beside this file): always the launcher of queue.Engine.Checkout, which selects (by default the latest origin/main) and copies the engine.
setlocal
rem A PowerShell 7 parent leaves its PSModulePath behind, and Windows PowerShell 5.1 would load PS7 modules.
set "PSModulePath="
for %%I in ("%~dp0..\..") do set "QUEUE_PROJECT=%%~fI"
set "AQ_ENGINE="
for /f "usebackq delims=" %%I in (`powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command ". '%~dp0Use-QueueEngine.ps1'; Get-QueueEngineRootFolder"`) do set "AQ_ENGINE=%%I"
if not defined AQ_ENGINE (
    echo ERROR: the shared queue engine was not found. Set queue.Engine.Checkout in your afkmode machine configuration.
    exit /b 1
)
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%AQ_ENGINE%\Launch-AgentQueue.ps1" -Project "%QUEUE_PROJECT%" %*
exit /b %ERRORLEVEL%
