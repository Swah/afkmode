@echo off
rem Asks the watcher to exit after the current task. Use "STOP_AGENT_QUEUE.cmd -Pause" / "-Resume" to pause.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Stop-AgentQueue.ps1" %*
