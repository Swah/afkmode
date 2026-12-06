@echo off
rem Drains the running watcher: running tasks finish, nothing new is claimed, the watcher exits.
rem Same as START_AGENT_QUEUE.cmd /stop (see that file for /pause, /resume and /stop-now).
call "%~dp0START_AGENT_QUEUE.cmd" /stop %*
exit /b %ERRORLEVEL%
