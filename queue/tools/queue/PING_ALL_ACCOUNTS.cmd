@echo off
setlocal
if defined AGENT_QUEUE_PROJECT_ROOT (cd /d "%AGENT_QUEUE_PROJECT_ROOT%") else (cd /d "%~dp0..\..")
title Agent queue - Ping All Subscription Accounts

where pwsh.exe >nul 2>&1
if errorlevel 1 (
    echo ERROR: PowerShell 7 ^(pwsh.exe^) is required.
    echo.
    pause
    exit /b 1
)

pwsh.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Ping-AllAccounts.ps1" %*
set "RESULT=%ERRORLEVEL%"
echo.
if not "%RESULT%"=="0" echo Some accounts could not be pinged (exit code %RESULT%).
for %%A in (%*) do if /i "%%~A"=="-NonInteractive" exit /b %RESULT%
echo Press any key to close.
pause >nul
exit /b %RESULT%
