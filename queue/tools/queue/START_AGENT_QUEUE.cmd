@echo off
setlocal
rem A PowerShell 7 parent leaves its own PSModulePath in the environment; Windows PowerShell 5.1
rem then cannot autoload Microsoft.PowerShell.Utility (Import-PowerShellDataFile missing).
rem Clearing it here (local to this setlocal scope) makes powershell.exe rebuild its defaults.
set "PSModulePath="
if defined AGENT_QUEUE_PROJECT_ROOT (cd /d "%AGENT_QUEUE_PROJECT_ROOT%") else (cd /d "%~dp0..\..")

rem ============================================================================
rem /stats reads local history only. Forward filters without the watcher argument parser.
if /i "%~1"=="/stats" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Show-QueueStats.ps1" %*
    exit /b
)
rem /dashboard opens the read-only local dashboard (started hidden if needed); /dashboard:stop, /dashboard:status.
if /i "%~1"=="/dashboard" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-QueueDashboard.ps1" -Open
    exit /b
)
if /i "%~1"=="/dashboard:stop" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-QueueDashboard.ps1" -Stop
    exit /b
)
if /i "%~1"=="/dashboard:status" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-QueueDashboard.ps1" -Status
    exit /b
)
rem Universal agent queue launcher: one entry point for the queue and its helpers.
rem
rem   START_AGENT_QUEUE.cmd [agent] [model] [thinking] [options]
rem
rem   agent      codex (chatgpt, gpt, openai), claude (anthropic), qwen, or auto
rem              default: auto - every account in the queue settings competes and the
rem              quota-aware ranking decides which CLI runs. Naming an agent narrows
rem              the ranking to that provider's accounts.
rem   model      short name or full model ID, default: chosen per task difficulty
rem   thinking   none, low, medium, high, xhigh, max; default: per task difficulty
rem
rem Short model names are per-runtime:
rem   codex    luna -> gpt-6-luna, terra -> gpt-6.1-terra, sol -> gpt-6.2-sol, astra -> gpt-6.3-astra
rem   claude   opus -> claude-opus-5-5, sonnet -> claude-sonnet-5-5, fable -> claude-fable-5-2
rem   qwen     qwen, next -> qwen3-coder-next:q4_K_M on local Ollama
rem Any other value, including a full model ID, reaches the CLI untouched.
rem
rem Options, accepted in any position:
rem   /profile:<account>  pin one account: provider:name (claude:main, codex:alpha) or a
rem                       bare name from the queue settings. Default auto. A pinned account
rem                       waits out its own limit instead of moving to another.
rem   /once               process at most one task, then exit
rem   /at:HH:mm           wait until the next occurrence of a local time
rem   /until:HH:mm        stop claiming at the next local time after start
rem   /for:6h             claim for a duration from the scheduled start (or now)
rem   /keep-awake         inhibit Windows idle sleep while waiting, working and draining
rem   /dry-run            show the next task and which account/model would run it; claims
rem                       nothing
rem   /no-publish         commit locally, push nothing
rem   /drain              spend what is left of every account (accounts about to reset): no
rem                       headroom floor, 1% reserve, emptiest account first. Combine with an
rem                       agent, e.g. "START_AGENT_QUEUE.cmd codex /drain"
rem   /poll:<seconds>     poll interval, default 60
rem   /parallel:<n>       tasks at once, each in its own worktree (default: Parallel in
rem                       the queue settings, 5); /parallel:1 is the single-slot queue
rem   /allow-stale-settings  start even when the checkout's .afkmode differs from origin's default
rem                       branch (the launcher refuses by default; it never applies to helper actions)
rem   /repo:<owner/name>  repository, default: the checkout's own
rem   /github-user:<name> GitHub account the queue acts as, default: GitHubUser in the queue settings or
rem                       the queue settings. Its GitHub CLI login is used for this queue's processes
rem                       only; the globally active gh account is neither used nor changed. Also
rem                       applies to /init and /resume-issue
rem
rem Helper actions (run instead of the watcher):
rem   /test, test         the queue checks (seconds; offline): a stranger cannot give the agent
rem                       orders, and the queue's GitHub token never reaches an agent
rem   /status             every slot of the running watcher (Supervise-AgentQueue.ps1 status)
rem   /dashboard          open the read-only local dashboard (http://127.0.0.1:8765/): every project's
rem                       runs and their complete logs; /dashboard:stop ends the server, never a task
rem   /ready              admissible issues, pick order and dependency waits (reads GitHub)
rem   /usage              print every account's real 5-hour and weekly usage; add /raw
rem                       to include the provider's raw reply
rem   /init               create the agent:* labels on the GitHub repository
rem   /stop               ask the running watcher to exit after the current task
rem   /stop-now           parallel watcher: stop every running worker now; its work is kept
rem                       on agent-recovery/<issue>/<run>, synced, gated and reviewed, and the
rem                       task is parked agent:ready with a note on where it stood
rem   /stop-now:complete  the same, then an agent of another runtime finishes each task
rem   /stop-issue:<n>     parallel watcher: stop only issue n's worker at its next tick; its
rem                       work goes to agent-recovery/<n>/<run>-stopped and the issue is parked
rem                       agent:blocked (no gates, no review); every other slot keeps running
rem   /stop-issue:<n>:discard  the same, but the run's work is deleted, not kept
rem   /resume-issue:<n>   put a stopped issue back to agent:ready; the kept work is restored
rem   /pause, /resume     keep polling but claim nothing / undo
rem
rem Live settings of the running watcher (no restart; running tasks are never interrupted).
rem Several may be combined in one call; each is checked first and nothing changes if one is
rem invalid or no watcher runs. /status shows what is in effect ("runtime").
rem   /set:parallel:<n>   parallel limit 1-16: a higher limit claims more slots within seconds;
rem                       a lower one starts no new slot until fewer run (running ones finish).
rem                       A serial watcher (Parallel 1, RunBudget off) moves to worktree slots
rem                       after its current task
rem   /set:profile:<account>  pin the next claims to one account (provider:name or a configured
rem                       name, as /profile:); /set:profile:auto removes the pin. Task account
rem                       pins still intersect with it; reserves and billing rules are unchanged
rem   /set:agent:<agent>  pin the next claims to one runtime (codex, claude, qwen, antigravity);
rem                       /set:agent:auto removes the pin
rem   /set:drain:on       drain mode for the next claims (as /drain); /set:drain:off ends it
rem   /set:reset          back to the values the watcher was started with
rem
rem Stop the watcher with "START_AGENT_QUEUE.cmd /stop": the current task finishes,
rem nothing new is claimed, and it exits (drain). Ctrl+C aborts active work now: every
rem worker is stopped at once (a commit or push in progress gets up to 30 s), its work is kept
rem on agent-recovery/<issue>/<run>-interrupted, the issue goes back to agent:ready, and the
rem watcher prints one line per worker. Closing the window or killing the watcher also ends
rem every worker (they live in the watcher's job); the next start keeps their work.
rem ============================================================================

rem `shift` also shifts %0, so capture the launcher folder first.
set "LAUNCHER_DIR=%~dp0"

set "QUEUE_AGENT="
set "QUEUE_MODEL="
set "QUEUE_THINKING="
set "QUEUE_AGENT_SET="
set "QUEUE_MODEL_SET="
set "QUEUE_THINKING_SET="
set "QUEUE_PROFILE="
set "QUEUE_REPO="
set "QUEUE_POLL="
set "QUEUE_PARALLEL="
set "QUEUE_GITHUB_USER="
set "QUEUE_ONCE="
set "QUEUE_DRYRUN="
set "QUEUE_NO_PUBLISH="
set "QUEUE_DRAIN="
set "QUEUE_ACTION=run"
set "QUEUE_RAW="
set "QUEUE_SET_ARGS="
set "AFK_QUEUE_SCHEDULE_AT="
set "AFK_QUEUE_SCHEDULE_UNTIL="
set "AFK_QUEUE_SCHEDULE_FOR="
set "AFK_QUEUE_SCHEDULE_AWAKE="

:parse
if "%~1"=="" goto :parsed
set "ARG=%~1"
if /i "%ARG%"=="/?" goto :usage
if /i "%ARG%"=="-?" goto :usage
if /i "%ARG%"=="/help" goto :usage
if /i "%ARG%"=="--help" goto :usage
if /i "%ARG%"=="/once" (set "QUEUE_ONCE=1" & shift & goto :parse)
if /i "%ARG:~0,4%"=="/at:" goto :schedule_at
if /i "%ARG:~0,7%"=="/until:" goto :schedule_until
if /i "%ARG:~0,5%"=="/for:" goto :schedule_for
if /i "%ARG%"=="/keep-awake" goto :schedule_awake
if /i "%ARG%"=="/dry-run" (set "QUEUE_DRYRUN=1" & shift & goto :parse)
if /i "%ARG%"=="/no-publish" (set "QUEUE_NO_PUBLISH=1" & shift & goto :parse)
rem /allow-stale-settings is acted on by Launch-AgentQueue.ps1 (it removes it); accepted here as a no-op if this file is run directly
if /i "%ARG%"=="/allow-stale-settings" (shift & goto :parse)
if /i "%ARG%"=="/drain" (set "QUEUE_DRAIN=1" & shift & goto :parse)
if /i "%ARG%"=="/test" (set "QUEUE_ACTION=test" & shift & goto :parse)
if /i "%ARG%"=="test" (set "QUEUE_ACTION=test" & shift & goto :parse)
if /i "%ARG%"=="/usage" (set "QUEUE_ACTION=usage" & shift & goto :parse)
if /i "%ARG%"=="/init" (set "QUEUE_ACTION=init" & shift & goto :parse)
if /i "%ARG%"=="/stop" (set "QUEUE_ACTION=stop" & shift & goto :parse)
if /i "%ARG%"=="/stop-now" (set "QUEUE_ACTION=stopnow" & shift & goto :parse)
if /i "%ARG%"=="/stop-now:complete" (set "QUEUE_ACTION=stopnowcomplete" & shift & goto :parse)
if /i "%ARG:~0,12%"=="/stop-issue:" (set "QUEUE_ACTION=stopissue" & set "QUEUE_ISSUE_ARG=%ARG:~12%" & shift & goto :parse)
if /i "%ARG:~0,14%"=="/resume-issue:" (set "QUEUE_ACTION=resumeissue" & set "QUEUE_ISSUE_ARG=%ARG:~14%" & shift & goto :parse)
if /i "%ARG%"=="/pause" (set "QUEUE_ACTION=pause" & shift & goto :parse)
if /i "%ARG%"=="/status" (set "QUEUE_ACTION=status" & shift & goto :parse)
if /i "%ARG%"=="/ready" (set "QUEUE_ACTION=ready" & shift & goto :parse)
if /i "%ARG%"=="/resume" (set "QUEUE_ACTION=resume" & shift & goto :parse)
if /i "%ARG%"=="/raw" (set "QUEUE_RAW=1" & shift & goto :parse)
if /i "%ARG:~0,9%"=="/profile:" (set "QUEUE_PROFILE=%ARG:~9%" & shift & goto :parse)
if /i "%ARG:~0,13%"=="/github-user:" (set "QUEUE_GITHUB_USER=%ARG:~13%" & shift & goto :parse)
if /i "%ARG:~0,6%"=="/poll:" (set "QUEUE_POLL=%ARG:~6%" & shift & goto :parse)
if /i "%ARG:~0,10%"=="/parallel:" (set "QUEUE_PARALLEL=%ARG:~10%" & shift & goto :parse)
if /i "%ARG:~0,6%"=="/repo:" (set "QUEUE_REPO=%ARG:~6%" & shift & goto :parse)
if /i "%ARG:~0,5%"=="/set:" goto :parse_set
if "%ARG:~0,1%"=="/" (
    echo ERROR: Unknown option: %ARG%
    echo.
    goto :usage
)
if not defined QUEUE_AGENT_SET (
    set "QUEUE_AGENT=%ARG%"
    set "QUEUE_AGENT_SET=1"
    shift
    goto :parse
)
if not defined QUEUE_MODEL_SET (
    set "QUEUE_MODEL=%ARG%"
    set "QUEUE_MODEL_SET=1"
    shift
    goto :parse
)
if not defined QUEUE_THINKING_SET (
    set "QUEUE_THINKING=%ARG%"
    set "QUEUE_THINKING_SET=1"
    shift
    goto :parse
)
echo ERROR: Unexpected argument: %ARG%
echo.
goto :usage

:parse_set
rem /set:<key>:<value> -> Supervise-AgentQueue.ps1 set -<Key> <value>; the value keeps its own colons (claude:main).
set "QUEUE_ACTION=set"
set "SET_KEY="
set "SET_VALUE="
for /f "tokens=1,* delims=:" %%a in ("%ARG:~5%") do (set "SET_KEY=%%a" & set "SET_VALUE=%%b")
if /i "%SET_KEY%"=="reset" if not defined SET_VALUE (set "QUEUE_SET_ARGS=%QUEUE_SET_ARGS% -Reset" & shift & goto :parse)
if /i "%SET_KEY%"=="drain" if not defined SET_VALUE set "SET_VALUE=on"
if not defined SET_VALUE goto :set_usage
if /i "%SET_KEY%"=="parallel" (set "QUEUE_SET_ARGS=%QUEUE_SET_ARGS% -Parallel %SET_VALUE%" & shift & goto :parse)
if /i "%SET_KEY%"=="profile" (set "QUEUE_SET_ARGS=%QUEUE_SET_ARGS% -Account %SET_VALUE%" & shift & goto :parse)
if /i "%SET_KEY%"=="account" (set "QUEUE_SET_ARGS=%QUEUE_SET_ARGS% -Account %SET_VALUE%" & shift & goto :parse)
if /i "%SET_KEY%"=="agent" (set "QUEUE_SET_ARGS=%QUEUE_SET_ARGS% -Agent %SET_VALUE%" & shift & goto :parse)
if /i "%SET_KEY%"=="drain" (set "QUEUE_SET_ARGS=%QUEUE_SET_ARGS% -Drain %SET_VALUE%" & shift & goto :parse)
:set_usage
echo ERROR: Unknown live setting: %ARG%
echo   use /set:parallel:^<1-16^>, /set:profile:^<account^|auto^>, /set:agent:^<agent^|auto^>,
echo   /set:drain:on^|off or /set:reset (several may be combined)
exit /b 1

:schedule_at
if defined AFK_QUEUE_SCHEDULE_AT goto :schedule_duplicate
set "AFK_QUEUE_SCHEDULE_AT=%ARG%"
shift
goto :parse

:schedule_until
if defined AFK_QUEUE_SCHEDULE_UNTIL goto :schedule_duplicate
set "AFK_QUEUE_SCHEDULE_UNTIL=%ARG%"
shift
goto :parse

:schedule_for
if defined AFK_QUEUE_SCHEDULE_FOR goto :schedule_duplicate
set "AFK_QUEUE_SCHEDULE_FOR=%ARG%"
shift
goto :parse

:schedule_awake
if defined AFK_QUEUE_SCHEDULE_AWAKE goto :schedule_duplicate
set "AFK_QUEUE_SCHEDULE_AWAKE=1"
shift
goto :parse

:schedule_duplicate
echo ERROR: Supply each scheduling option once.
exit /b 1

:parsed
set "QUEUE_SCHEDULE="
if defined AFK_QUEUE_SCHEDULE_AT set "QUEUE_SCHEDULE=-ScheduleFromLauncher"
if defined AFK_QUEUE_SCHEDULE_UNTIL set "QUEUE_SCHEDULE=-ScheduleFromLauncher"
if defined AFK_QUEUE_SCHEDULE_FOR set "QUEUE_SCHEDULE=-ScheduleFromLauncher"
if defined AFK_QUEUE_SCHEDULE_AWAKE set "QUEUE_SCHEDULE=-ScheduleFromLauncher"
if defined QUEUE_SCHEDULE if not "%QUEUE_ACTION%"=="run" (
    echo ERROR: Scheduling options apply to queue starts and /dry-run.
    exit /b 1
)
set "PS=powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File"
rem Started from a PowerShell 7 terminal, cmd passes PowerShell 7's module path on to Windows
rem PowerShell, which then cannot load its own modules (Import-PowerShellDataFile is missing).
rem Empty, Windows PowerShell uses its default module path.
set "PSModulePath="

rem ---- helper actions ---------------------------------------------------------
rem Plain goto labels, not parenthesized blocks: cmd expands %VAR% for a whole (...) block
rem before any set inside it runs, which would drop the arguments built here.
if /i "%QUEUE_ACTION%"=="test" goto :act_test
if /i "%QUEUE_ACTION%"=="usage" goto :act_usage
if /i "%QUEUE_ACTION%"=="init" goto :act_init
if /i "%QUEUE_ACTION%"=="stop" goto :act_stop
if /i "%QUEUE_ACTION%"=="stopnow" goto :act_stopnow
if /i "%QUEUE_ACTION%"=="stopnowcomplete" goto :act_stopnowcomplete
if /i "%QUEUE_ACTION%"=="stopissue" goto :act_stopissue
if /i "%QUEUE_ACTION%"=="resumeissue" goto :act_resumeissue
if /i "%QUEUE_ACTION%"=="pause" goto :act_pause
if /i "%QUEUE_ACTION%"=="status" goto :act_status
if /i "%QUEUE_ACTION%"=="ready" goto :act_ready
if /i "%QUEUE_ACTION%"=="resume" goto :act_resume
if /i "%QUEUE_ACTION%"=="set" goto :act_set
goto :watcher

:act_test
%PS% "%LAUNCHER_DIR%Test-AgentQueue.ps1"
exit /b %ERRORLEVEL%

:act_usage
set "USAGE_ARGS="
if defined QUEUE_RAW set "USAGE_ARGS=-Raw"
if defined QUEUE_PROFILE set "USAGE_ARGS=%USAGE_ARGS% -Account %QUEUE_PROFILE%"
%PS% "%LAUNCHER_DIR%Show-QueueUsage.ps1" %USAGE_ARGS%
exit /b %ERRORLEVEL%

:act_init
set "INIT_ARGS="
if defined QUEUE_REPO set "INIT_ARGS=-Repository %QUEUE_REPO%"
if defined QUEUE_GITHUB_USER set "INIT_ARGS=%INIT_ARGS% -GitHubUser %QUEUE_GITHUB_USER%"
%PS% "%LAUNCHER_DIR%Initialize-AgentQueue.ps1" %INIT_ARGS%
exit /b %ERRORLEVEL%

:act_stop
%PS% "%LAUNCHER_DIR%Stop-AgentQueue.ps1"
exit /b %ERRORLEVEL%

:act_stopnow
%PS% "%LAUNCHER_DIR%Stop-AgentQueue.ps1" -Now
exit /b %ERRORLEVEL%

:act_stopnowcomplete
%PS% "%LAUNCHER_DIR%Stop-AgentQueue.ps1" -Now -Complete
exit /b %ERRORLEVEL%

:act_stopissue
rem /stop-issue:<n> keeps the work; /stop-issue:<n>:discard deletes it. One slot only.
set "QUEUE_ISSUE_NUM="
set "QUEUE_ISSUE_MODE="
for /f "tokens=1,2 delims=:" %%a in ("%QUEUE_ISSUE_ARG%") do (set "QUEUE_ISSUE_NUM=%%a" & set "QUEUE_ISSUE_MODE=%%b")
set "QUEUE_DISCARD="
if /i "%QUEUE_ISSUE_MODE%"=="discard" set "QUEUE_DISCARD=-Discard"
if defined QUEUE_ISSUE_MODE if not defined QUEUE_DISCARD goto :stopissue_usage
%PS% "%LAUNCHER_DIR%Supervise-AgentQueue.ps1" stop-issue -Issue %QUEUE_ISSUE_NUM% %QUEUE_DISCARD%
exit /b %ERRORLEVEL%
:stopissue_usage
echo ERROR: use /stop-issue:^<n^> or /stop-issue:^<n^>:discard
exit /b 1

:act_resumeissue
set "RESUME_ARGS="
if defined QUEUE_REPO set "RESUME_ARGS=-Repository %QUEUE_REPO%"
if defined QUEUE_GITHUB_USER set "RESUME_ARGS=%RESUME_ARGS% -GitHubUser %QUEUE_GITHUB_USER%"
%PS% "%LAUNCHER_DIR%Supervise-AgentQueue.ps1" resume-issue -Issue %QUEUE_ISSUE_ARG% %RESUME_ARGS%
exit /b %ERRORLEVEL%

:act_status
%PS% "%LAUNCHER_DIR%Supervise-AgentQueue.ps1" status
exit /b %ERRORLEVEL%

:act_ready
set "READY_ARGS="
if defined QUEUE_REPO set "READY_ARGS=-Repository %QUEUE_REPO%"
if defined QUEUE_GITHUB_USER set "READY_ARGS=%READY_ARGS% -GitHubUser %QUEUE_GITHUB_USER%"
%PS% "%LAUNCHER_DIR%Supervise-AgentQueue.ps1" ready %READY_ARGS%
exit /b %ERRORLEVEL%

:act_pause
%PS% "%LAUNCHER_DIR%Stop-AgentQueue.ps1" -Pause
exit /b %ERRORLEVEL%

:act_resume
%PS% "%LAUNCHER_DIR%Stop-AgentQueue.ps1" -Resume
exit /b %ERRORLEVEL%

:act_set
rem Startup options would be silently ignored here: say so instead.
set "SET_CONFLICT="
if defined QUEUE_AGENT_SET set "SET_CONFLICT=1"
if defined QUEUE_PARALLEL set "SET_CONFLICT=1"
if defined QUEUE_PROFILE set "SET_CONFLICT=1"
if defined QUEUE_DRAIN set "SET_CONFLICT=1"
if defined QUEUE_ONCE set "SET_CONFLICT=1"
if defined QUEUE_DRYRUN set "SET_CONFLICT=1"
if defined QUEUE_POLL set "SET_CONFLICT=1"
if defined SET_CONFLICT goto :set_conflict
%PS% "%LAUNCHER_DIR%Supervise-AgentQueue.ps1" set %QUEUE_SET_ARGS%
exit /b %ERRORLEVEL%
:set_conflict
echo ERROR: /set changes the running watcher and takes only /set:... options. Use /set:agent:^<agent^>,
echo   /set:parallel:^<n^>, /set:profile:^<account^> and /set:drain:on^|off instead of the startup options.
exit /b 1

:watcher

rem ---- the watcher ------------------------------------------------------------
rem Normalize the agent alias.
if /i "%QUEUE_AGENT%"=="chatgpt" set "QUEUE_AGENT=codex"
if /i "%QUEUE_AGENT%"=="gpt" set "QUEUE_AGENT=codex"
if /i "%QUEUE_AGENT%"=="openai" set "QUEUE_AGENT=codex"
if /i "%QUEUE_AGENT%"=="anthropic" set "QUEUE_AGENT=claude"
if not defined QUEUE_AGENT set "QUEUE_AGENT=auto"

set "QUEUE_ARGS=-Agent %QUEUE_AGENT%"
if defined QUEUE_PROFILE set "QUEUE_ARGS=%QUEUE_ARGS% -Account %QUEUE_PROFILE%"
if defined QUEUE_MODEL set "QUEUE_ARGS=%QUEUE_ARGS% -Model %QUEUE_MODEL%"
if defined QUEUE_THINKING set "QUEUE_ARGS=%QUEUE_ARGS% -Thinking %QUEUE_THINKING%"
if defined QUEUE_POLL set "QUEUE_ARGS=%QUEUE_ARGS% -PollSeconds %QUEUE_POLL%"
if defined QUEUE_PARALLEL set "QUEUE_ARGS=%QUEUE_ARGS% -Parallel %QUEUE_PARALLEL%"
if defined QUEUE_REPO set "QUEUE_ARGS=%QUEUE_ARGS% -Repository %QUEUE_REPO%"
if defined QUEUE_GITHUB_USER set "QUEUE_ARGS=%QUEUE_ARGS% -GitHubUser %QUEUE_GITHUB_USER%"
if defined QUEUE_ONCE set "QUEUE_ARGS=%QUEUE_ARGS% -Once"
if defined QUEUE_DRYRUN set "QUEUE_ARGS=%QUEUE_ARGS% -DryRun"
if defined QUEUE_NO_PUBLISH set "QUEUE_ARGS=%QUEUE_ARGS% -NoPublish"
if defined QUEUE_DRAIN set "QUEUE_ARGS=%QUEUE_ARGS% -Drain"

echo Starting the agent queue: %QUEUE_ARGS%
%PS% "%LAUNCHER_DIR%Start-AgentQueue.ps1" %QUEUE_ARGS% %QUEUE_SCHEDULE%
exit /b %ERRORLEVEL%

:usage
echo.
echo Usage: START_AGENT_QUEUE.cmd [agent] [model] [thinking] [options]
echo.
echo   agent      auto (default), codex, claude, qwen
echo   model      short name (luna, sol, opus, sonnet, ...) or a full model id
echo   thinking   none, low, medium, high, xhigh, max
echo.
echo   /profile:^<account^>   pin one account, e.g. claude:main or codex:alpha
echo   /once                one task, then exit
echo   /at:HH:mm            wait until the next local time
echo   /until:HH:mm         stop claiming at a local time and finish active tasks
echo   /for:6h              set a claim window from start, e.g. 6h, 90m or 30s
echo   /keep-awake          inhibit Windows idle sleep for a scheduled run
echo   /dry-run             show what would run next; claim nothing
echo   /no-publish          commit locally, push nothing
echo   /drain               spend what is left of every account (no floor, 1%% reserve)
echo   /poll:^<seconds^>      poll interval (default 60)
echo   /parallel:^<n^>        tasks at once in worktrees (default 5; 1 = single slot)
echo   /repo:^<owner/name^>   repository (default: this checkout's)
echo   /github-user:^<name^>  GitHub account to act as (default: GitHubUser in the queue
echo                        config); this queue only, never gh auth switch
echo   /allow-stale-settings  start although .afkmode differs from origin's branch
echo.
echo   /test (or test)      offline queue checks (seconds)
echo   /status              the running watcher's slots
echo   /dashboard           open the local queue dashboard (/dashboard:stop ends it)
echo   /ready               admissible issues, pick order, dependency waits
echo   /usage [/raw]        each account's real 5-hour and weekly usage
echo   /init                create the agent:* labels on GitHub
echo   /stop                exit after the current task
echo   /stop-now[:complete] stop every worker now, keep and check its work, park it
echo                        (or, with :complete, have another runtime finish it)
echo   /stop-issue:^<n^>      stop only issue n's worker now, keep its work, park it
echo                        agent:blocked (append :discard to delete its work instead)
echo   /resume-issue:^<n^>    put a stopped issue back to agent:ready (work restored)
echo   /pause  /resume      keep polling but claim nothing / undo
echo.
echo   Live settings of the running watcher (no restart; running tasks continue):
echo   /set:parallel:^<n^>    parallel limit 1-16 (lower: running slots finish, none start)
echo   /set:profile:^<account^>  pin the next claims to an account; /set:profile:auto unpins
echo   /set:agent:^<agent^>   pin the next claims to codex, claude, qwen or antigravity; auto unpins
echo   /set:drain:on^|off     drain mode for the next claims
echo   /set:reset           back to the values the watcher started with
echo   e.g. START_AGENT_QUEUE.cmd /set:parallel:4 /set:profile:claude:main
echo.
echo See docs\queue.md. Open the header of this file for details.
exit /b 1
