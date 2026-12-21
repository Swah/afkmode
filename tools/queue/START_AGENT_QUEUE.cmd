@echo off
rem A project's tools\queue\START_AGENT_QUEUE.cmd: runs the shared engine's launcher. The engine is found by
rem Use-QueueEngine.ps1 (beside this file): always the launcher of queue.Engine.Checkout, which selects (by default the latest origin/main) and copies the engine.
setlocal
rem A PowerShell 7 parent leaves its PSModulePath behind, and Windows PowerShell 5.1 would load PS7 modules.
set "PSModulePath="
for %%I in ("%~dp0..\..") do set "QUEUE_PROJECT=%%~fI"
rem The folder reaches PowerShell through the environment, so no character in it (a quote, an apostrophe) can
rem break the command. Only the line tagged AQ_ENGINE= is taken: in a console, Windows PowerShell writes errors
rem to stdout when stdout is captured, and an untagged error line must never become the engine path.
set "AQ_SHIM_DIR=%~dp0"
set "AQ_ENGINE="
for /f "usebackq tokens=1,* delims==" %%A in (`powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "try { . (Join-Path $env:AQ_SHIM_DIR 'Use-QueueEngine.ps1'); [Console]::Out.WriteLine('AQ_ENGINE=' + (Get-QueueEngineRootFolder)) } catch { [Console]::Error.WriteLine('ERROR: ' + $_.Exception.Message); exit 1 }"`) do if "%%A"=="AQ_ENGINE" set "AQ_ENGINE=%%B"
if not defined AQ_ENGINE (
    1>&2 echo ERROR: the shared queue engine could not be resolved. See the message above, and "Setting up a machine" in the queue README of afkmode.
    exit /b 1
)
if not exist "%AQ_ENGINE%\Launch-AgentQueue.ps1" (
    1>&2 echo ERROR: the shared queue engine was resolved to "%AQ_ENGINE%", which has no Launch-AgentQueue.ps1. Check queue.Engine.Checkout in machine.yml.
    exit /b 1
)
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%AQ_ENGINE%\Launch-AgentQueue.ps1" -Project "%QUEUE_PROJECT%" %*
exit /b %ERRORLEVEL%
