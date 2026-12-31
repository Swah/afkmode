Set-StrictMode -Version Latest

# Cloud execution (README.md, "Cloud execution"): an implementer round runs in the provider's own cloud
# sandbox, under the same subscription, while this host stays the control plane. Everything around the run is
# the ordinary path: Invoke-QueueWorkerRun takes the quota readings before and after it, and the host gates,
# reviews, commits and publishes the result from the task's local worktree.
#
#   start    the worktree's exact content is pushed to agent-recovery/<issue>/<run>-wip as the start commit;
#            its message carries cloud-worker.sh, which the session extracts and runs.
#   work     that script commits the sandbox's tree onto the same ref every few minutes, and the result into
#            the last commit's message. The host only polls the ref: neither provider's CLI can wait for a
#            hosted session, or return its files, in a way both share.
#   end      the difference between the start and the last commit is applied to the worktree as uncommitted
#            edits, as if the worker had run there.
#   stop     the host adds a commit of its own to the ref. Every push is fast-forward, never forced, so the
#            session's next save finds a tip it did not write and stops.
#
# Which providers: Claude Code starts a hosted session without a terminal only through a scheduled task's API
# trigger (one per repository and account) and continues it with `claude -p --cloud <session>`. Codex has
# `codex exec --cloud`. Antigravity's remote agents have no print mode and Qwen is local, so both stay local.
# Loaded by AgentQueue.Review.ps1.

$script:QueueCloudProviders = @('claude', 'codex')
$script:QueueCloudTriggerRoot = 'https://api.anthropic.com/v1/claude_code/routines'
$script:QueueCloudTriggerMaxChars = 65536
$script:QueueCloudPollSeconds = 20

# ---- Routing ------------------------------------------------------------------------------------

function Get-QueueCloudSettings {
    <# The Cloud section with every key present, whatever the caller's config holds. #>
    param($Config)
    $s = @{ Execution = @{}; Targets = @{}; LocalTaskPattern = ''; StartMinutes = 15; CheckpointMinutes = 5; SilentMinutes = 45 }
    $given = Get-QueueConfigValue -Config $Config -Name 'Cloud' -Default @{}
    if ($given -is [hashtable]) { foreach ($k in @($given.Keys)) { if ($null -ne $given[$k]) { $s[$k] = $given[$k] } } }
    return $s
}

function Get-QueueCloudTokenPath {
    <# Where the trigger token of one Claude scheduled task is kept: in the account's home, encrypted for this
       Windows user (Set-QueueCloudTrigger.ps1). #>
    param([Parameter(Mandatory)]$Account, [Parameter(Mandatory)][string]$Trigger)
    return (Join-Path $Account.Home "cloud-$Trigger.dpapi")
}

function Resolve-QueueCloudPlan {
    <# Whether this task's implementer runs in the cloud. Use is false for every ordinary local run; Why says
       what kept a wanted cloud run local (empty when nobody asked for one). Never throws. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Account, [AllowEmptyString()][string]$Body, [string]$Difficulty = 'high',
        [bool]$Worktree = $true, [switch]$NoPublish)
    $plan = [pscustomobject]@{ Use = $false; Why = ''; Target = ''; Settings = (Get-QueueCloudSettings -Config $Config)
        Evidence = $false }
    $asked = (Get-MetadataValue -Body $Body -Name 'execution').ToLowerInvariant()
    $default = if ($plan.Settings.Execution.ContainsKey($Account.Provider)) { [string]$plan.Settings.Execution[$Account.Provider] } else { 'local' }
    if ($asked -eq 'local' -or ($asked -ne 'cloud' -and $default -ne 'cloud')) { return $plan }
    $pattern = [string]$plan.Settings.LocalTaskPattern
    $broker = Get-QueueConfigValue -Config $Config -Name 'BrowserBroker' -Default @{}
    $target = if ($plan.Settings.Targets.ContainsKey([string]$Account.Key)) { $plan.Settings.Targets[[string]$Account.Key] } else { $null }
    # A Claude scheduled task fixes its model, so an account may name one per difficulty.
    if ($target -is [hashtable]) { $target = if ($target.ContainsKey($Difficulty)) { $target[$Difficulty] } else { $target['high'] } }
    $plan.Target = [string]$target
    $plan.Why = if ($Account.Provider -notin $script:QueueCloudProviders) { "$($Account.Provider) has no cloud agent the queue can start" }
        elseif (Test-QueueApiAccount $Account) { 'an API credits account runs locally only' }
        elseif (-not $plan.Target) { "Cloud.Targets does not name $($Account.Key), so it runs locally only" }
        elseif (-not $Worktree) { 'the in-checkout queue mode runs locally only' }
        elseif ($NoPublish) { 'nothing may be pushed (/no-publish), and a cloud session starts from a pushed ref' }
        elseif ($asked -ne 'cloud' -and $pattern -and $Body -match $pattern) { 'the task matches Cloud.LocalTaskPattern' }
        elseif ($asked -ne 'cloud' -and $broker -is [hashtable] -and $broker.ContainsKey('Enabled') -and [bool]$broker.Enabled) { "the project's browser broker runs on this host" }
        elseif ($Account.Provider -eq 'claude' -and $plan.Target -notmatch '^trig_[A-Za-z0-9]+$') { "Cloud.Targets for $($Account.Key) is not a scheduled task id (trig_...)" }
        elseif ($Account.Provider -eq 'claude' -and -not (Test-Path -LiteralPath (Get-QueueCloudTokenPath -Account $Account -Trigger $plan.Target) -PathType Leaf)) { "no trigger token is stored for $($plan.Target) (Set-QueueCloudTrigger.ps1)" }
        elseif ($plan.Target -notmatch '^[A-Za-z0-9_-]+$') { "Cloud.Targets for $($Account.Key) is not an environment id" }
        else { '' }
    $plan.Use = -not $plan.Why
    if ($plan.Use) { $plan.Evidence = ((Resolve-QueueEvidenceUpload -Config $Config -Repository ([string](Get-QueueConfigValue -Config $Config -Name 'Repository' -Default ''))) -eq 'issue-attach') }
    return $plan
}

# ---- The recovery ref ---------------------------------------------------------------------------

function Push-QueueCloudCommit {
    <# Adds one commit to the run's ref and pushes it, fast-forward only. Its last parent is the ref's current
       tip, re-read when the session saved in between. Tree '' keeps the tip's tree. Returns Commit and Before
       (the tip it was added to, '' for a new ref). Throws when origin refuses it. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$Ref, [string]$Tree = '', [string[]]$Parents = @(),
        [Parameter(Mandatory)][string]$MessagePath)
    $full = "refs/heads/$Ref"
    for ($try = 1; ; $try++) {
        $local = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', $full)
        $tip = if ($local.ExitCode -eq 0) { ([string]$local.Output).Trim() } else { '' }
        $content = if ($Tree) { $Tree } else { "$tip^{tree}" }
        $treeSha = ([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('rev-parse', $content))).Trim()
        $arguments = @('commit-tree', $treeSha)
        foreach ($p in (@($Parents) + @($tip) | Where-Object { $_ } | Select-Object -Unique)) { $arguments += @('-p', $p) }
        $commit = ([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments ($arguments + @('-F', $MessagePath)))).Trim()
        $push = Invoke-QueueGit -RepoRoot $Work -Arguments @('push', 'origin', "${commit}:$full")
        if ($push.ExitCode -eq 0) {
            $null = Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('update-ref', $full, $commit)
            return [pscustomobject]@{ Commit = $commit; Before = $tip }
        }
        $null = Invoke-QueueGit -RepoRoot $Work -Arguments @('fetch', 'origin', "${full}:$full")
        $now = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', $full)
        if ($try -ge 4 -or $now.ExitCode -ne 0 -or ([string]$now.Output).Trim() -eq $tip) { throw "origin refused $Ref`: $($push.Output)" }
    }
}

function Import-QueueCloudTree {
    <# Applies the difference From -> To (commits) to the worktree as uncommitted edits. HEAD, a merge in
       progress, the real index and ignored files stay as they are. The worktree must hold From's content. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$From, [Parameter(Mandatory)][string]$To, [Parameter(Mandatory)][string]$Ref)
    $treeOf = { param($c) ([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('rev-parse', "$c^{tree}"))).Trim() }
    $have = Get-QueueContentTree -RepoRoot $Work
    $want = & $treeOf $To
    if ($have -eq $want) { return }
    if ($have -ne (& $treeOf $From)) { throw "the worktree changed while the cloud session ran; its work stays on $Ref" }
    Sync-QueueLfsObjects -RepoRoot $Work -Branch $Ref
    $index = ([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('rev-parse', '--path-format=absolute', '--git-path', 'index'))).Trim()
    $temp = "$index.cloud-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    try {
        foreach ($step in @(@('read-tree', $From), @('update-index', '-q', '--refresh'), @('read-tree', '-m', '-u', $From, $To))) {
            $r = Invoke-QueueGitIndexed -RepoRoot $Work -IndexPath $temp -Arguments $step
            # --refresh exits 1 for entries whose content differs only by its clean filter; the merge decides.
            if ($r.ExitCode -ne 0 -and $step[0] -ne 'update-index') { throw "git $($step -join ' ') failed; the work stays on $Ref`: $($r.Output)" }
        }
    }
    finally { foreach ($f in @($temp, "$temp.lock")) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
    if ((Get-QueueContentTree -RepoRoot $Work) -ne $want) { throw "the worktree does not match the cloud session's final tree; its work stays on $Ref" }
}

# .agent-run\cloud.json in the worktree: what the session of the current round is and how far its work is
# imported, so whoever cleans up after a killed slot can still collect it (Restore-QueueCloudProgress).
function Get-QueueCloudRecordPath { param([Parameter(Mandatory)][string]$Work) Join-Path (Get-QueueRunRoot -RepoRoot $Work) 'cloud.json' }

function Stop-QueueCloudSession {
    <# Takes the task back from a session: a host commit on its ref, which its next save finds. Returns the
       session's own last commit, read after the fence, so no save is missed. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$Ref, [Parameter(Mandatory)][string]$Why)
    $message = Join-Path (Get-QueueRunRoot -RepoRoot $Work) 'cloud-stop.txt'
    [IO.File]::WriteAllText($message, "queue-cloud-stop-v1: $Why`n", [Text.UTF8Encoding]::new($false))
    try { return (Push-QueueCloudCommit -Work $Work -Ref $Ref -MessagePath $message).Before }
    finally { Remove-Item -LiteralPath $message -Force -ErrorAction SilentlyContinue }
}

function Restore-QueueCloudProgress {
    <# For a slot that was stopped or died while its worker ran in the cloud: stops the session and brings its
       last saved work into the worktree, before that is preserved. Does nothing for a local run or a finished
       round. Never throws: what cannot be imported stays on the ref, and the warning names it. #>
    param([Parameter(Mandatory)][string]$Worktree)
    $path = Join-Path (Join-Path $Worktree '.agent-run') 'cloud.json'
    $record = Read-QueueJson -Path $path
    if ($null -eq $record -or [bool]$record.closed) { return }
    try {
        $last = Stop-QueueCloudSession -Work $Worktree -Ref ([string]$record.ref) -Why 'the queue stopped this run'
        if ($last -and $last -ne [string]$record.start) { Import-QueueCloudTree -Work $Worktree -From ([string]$record.start) -To $last -Ref ([string]$record.ref) }
        $record.closed = $true
        Write-QueueJson -Path $path -Value $record
    }
    catch { Write-Warning "The cloud session's work could not be brought back ($($_.Exception.Message)); its last checkpoint is on $([string]$record.ref)." }
}

# ---- Starting and continuing a session ----------------------------------------------------------

function Get-QueueCloudStartCommand {
    <# The session's first command: go to the task's repository (a Claude scheduled task may clone several, and
       the session then starts beside them), take the worker script out of the start commit and run it. #>
    param([Parameter(Mandatory)]$Cloud)
    $find = ''
    if ($Cloud.Repository) {
        $name = [regex]::Escape($Cloud.Repository)
        $find = 'cd "$(for d in . ./* ../* "$HOME"/*; do git -C "$d" remote get-url origin 2>/dev/null | grep -qiE ''[:/]' + $name + '(\.git)?/?$'' && { echo "$d"; break; }; done)" && '
    }
    return $find + "git fetch -q origin $($Cloud.Ref) && git show -s --format=%B $($Cloud.Start) | sed -n '/^#!/,`$p' > /tmp/afkmode-cloud.sh && bash /tmp/afkmode-cloud.sh start $($Cloud.Start)"
}

function New-QueueCloudPrompt {
    <# What the session is told: how to fetch, save and deliver, then the ordinary worker prompt with the task
       packet inline. A continued session gets the new start, the brief and the packet, which a new run may
       have rewritten (owner comments, time budget). #>
    param([Parameter(Mandatory)]$Cloud, [Parameter(Mandatory)][string]$PromptText, [Parameter(Mandatory)][string]$SchemaPath, [switch]$Continue)
    $read = { param($p) ([IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)).Replace("`r`n", "`n") }
    $path = Join-Path (Get-QueueRunRoot -RepoRoot $Cloud.Work) 'current-task.md'
    $packet = if (Test-Path -LiteralPath $path) { "`n`n# Task packet`n`n" + (& $read $path) } else { '' }
    if ($Continue) {
        return "The queue host continues this task in this session. Its state changed since your last turn, so first run:`n`n" +
            '```bash' + "`n$(Get-QueueCloudStartCommand -Cloud $Cloud)`n" + '```' +
            "`n`nThe rules of your first message still hold: checkpoint after each step, stop when a call prints STOP, and deliver with ``bash /tmp/afkmode-cloud.sh finish /tmp/afkmode-result.json``. The task packet (``.agent-run/current-task.md``) is at the end of this message.`n`n$PromptText$packet"
    }
    $evidence = if ($Cloud.Plan.Evidence) { 'Review evidence: attach screenshots and videos of your checks with `bash /tmp/afkmode-cloud.sh evidence <file>...` (PNG, JPEG, GIF, WebP, SVG up to 10 MB; MP4, MOV, WebM). The host shows them on the issue. Never add them to the repository. If it fails, say so in `limitations` and go on.' }
        else { 'Review evidence cannot be handed over from here: describe what you saw in `validation_run`, and never add screenshots or videos to the repository.' }
    $text = (& $read (Join-Path $PSScriptRoot 'cloud-prompt.md')).Replace('{PROJECT}', [string]$script:QueueProject.Name).Replace('{REF}', $Cloud.Ref).
        Replace('{START_COMMAND}', (Get-QueueCloudStartCommand -Cloud $Cloud)).Replace('{REPOSITORY}', $(if ($Cloud.Repository) { "``$($Cloud.Repository)``" } else { 'this one' })).
        Replace('{START}', $Cloud.Start).Replace('{BASE}', $Cloud.Head).Replace('{MINUTES}', [string]$Cloud.Plan.Settings.CheckpointMinutes).
        Replace('{EVIDENCE}', $evidence).Replace('{SCHEMA}', (& $read $SchemaPath).Trim())
    $text += "`n# Queue rules`n`n" + $PromptText
    $stat = Invoke-QueueGit -RepoRoot $Cloud.Work -Arguments @('diff', '--stat', $Cloud.Head, $Cloud.Start)
    if ($stat.ExitCode -eq 0 -and $stat.Output) { $text += "`n`n# Work already in the starting state (against $($Cloud.Head))`n`n``````text`n$($stat.Output)`n``````" }
    return $text + $packet
}

function Invoke-QueueCloudTrigger {
    <# Starts a Claude cloud session through a scheduled task's API trigger; returns its id and link. Not
       repeated on an error: the endpoint has no idempotency key, and a second session would work on the task
       too. The token goes to Anthropic's own host only, and no redirect is followed. #>
    param([Parameter(Mandatory)]$Account, [Parameter(Mandatory)][string]$Trigger, [Parameter(Mandatory)][string]$Text)
    if ($Text.Length -gt $script:QueueCloudTriggerMaxChars) { throw "the task prompt has $($Text.Length) characters; a cloud trigger takes $($script:QueueCloudTriggerMaxChars)" }
    Add-Type -AssemblyName System.Net.Http
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(90)
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "$($script:QueueCloudTriggerRoot)/$Trigger/fire")
    try {
        $secure = (Get-Content -Raw -LiteralPath (Get-QueueCloudTokenPath -Account $Account -Trigger $Trigger)).Trim() | ConvertTo-SecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try { $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
        $request.Headers.Add('anthropic-version', '2023-06-01')
        $request.Headers.Add('anthropic-beta', 'experimental-cc-routine-2026-04-01')
        $request.Content = [Net.Http.StringContent]::new((ConvertTo-Json -Compress -InputObject @{ text = $Text }), [Text.Encoding]::UTF8, 'application/json')
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $json = $null
        try { $json = $body | ConvertFrom-Json } catch { }
        if (-not $response.IsSuccessStatusCode) {
            $detail = try { [string]$json.error.message } catch { '' }
            throw "the cloud trigger answered HTTP $([int]$response.StatusCode)$(if ($detail) { ": $detail" })"
        }
        return [pscustomobject]@{ Session = [string]$json.claude_code_session_id; Url = [string]$json.claude_code_session_url }
    }
    finally { $request.Dispose(); $client.Dispose() }
}

function Send-QueueClaudeCloudMessage {
    <# Continues a Claude cloud session. The CLI queues the message and exits; a session that is gone, archived
       or not this account's is an error. #>
    param([Parameter(Mandatory)]$Cloud, [Parameter(Mandatory)][string]$Session, [Parameter(Mandatory)][string]$Text)
    $script:QueueCloudReply = ''
    $code = Invoke-QueueAgentProcess -FilePath (Get-ClaudeRateLimitExecutable) -Arguments @('-p', '--cloud', $Session, '--output-format', 'json') -StdinText $Text `
        -WorkingDirectory $Cloud.Work -StderrPath $Cloud.StderrPath -RunId $Cloud.Run -OwnedPrefix $Cloud.Work -MaxMinutes 3 `
        -OnLine { param($line) $script:QueueCloudReply += "$line`n" }
    $reply = $null
    try { $reply = $script:QueueCloudReply | ConvertFrom-Json } catch { }
    if ($null -eq $reply -or -not [bool](Get-QueueResultField $reply 'ok')) {
        throw "the cloud session did not take the message (exit $code): $([string](Get-QueueResultField $reply 'error'))"
    }
    return [pscustomobject]@{ Session = $Session; Url = [string](Get-QueueResultField $reply 'url') }
}

# ---- Following a session ------------------------------------------------------------------------

function Add-QueueCloudEvent {
    <# A line in the run's events.jsonl in Claude's shape, so check-ins, hand-over briefs and the context
       reading see a cloud session's progress like a local one's. #>
    param([Parameter(Mandatory)]$Cloud, [Parameter(Mandatory)][string]$Text, [long]$Context = 0)
    $message = [ordered]@{ role = 'assistant'; content = @(@{ type = 'text'; text = $Text }) }
    if ($Context -gt 0) { $message.usage = @{ input_tokens = $Context } }
    $Cloud.Writer.WriteLine((ConvertTo-Json -Compress -Depth 6 -InputObject ([ordered]@{ type = 'assistant'; message = $message; timestamp = [datetime]::UtcNow.ToString('o') })))
    Write-Host ("{0:HH:mm:ss} [cloud] {1}" -f (Get-Date), $Text)
}

function Write-QueueCloudNote {
    <# What the worker itself said, in the slot log's line for progress notes. The next run of the task reads
       its notes there when this session cannot go on (AgentQueue.EarlierRuns.ps1). One line, so text from a
       sandbox cannot pass for another line of the log. #>
    param([Parameter(Mandatory)]$Cloud, [AllowEmptyString()][AllowNull()][string]$Text)
    $line = ($Text -replace '[\s\x00-\x1f]+', ' ').Trim()
    if ($line) { Write-Host "[$($Cloud.Speaker) reasoning] $($line.Substring(0, [Math]::Min(2000, $line.Length)))" }
}

function Update-QueueCloudProgress {
    <# One look at the run's ref: fetches what the session saved since the last one, reads its messages, and
       decides when to give up on it (GiveUp). A network failure only waits for the next look. #>
    param([Parameter(Mandatory)]$Cloud)
    $Cloud.LastPoll = Get-Date
    $full = "refs/heads/$($Cloud.Ref)"
    $listed = Invoke-QueueGit -RepoRoot $Cloud.Work -Arguments @('ls-remote', 'origin', $full)
    if ($listed.ExitCode -eq 0) {
        $sha = [regex]::Match([string]$listed.Output, '(?m)^([0-9a-f]{40,64})\s').Groups[1].Value
        if (-not $sha) { $Cloud.GiveUp = "its recovery ref $($Cloud.Ref) was deleted" }
        # Without a leading +, git itself refuses a history that does not contain the last tip.
        elseif ($sha -ne $Cloud.Tip -and (Invoke-QueueGit -RepoRoot $Cloud.Work -Arguments @('fetch', 'origin', "${full}:$full")).ExitCode -eq 0) {
            $old = $Cloud.Tip
            $Cloud.Tip = ([string](Invoke-QueueGitChecked -RepoRoot $Cloud.Work -Arguments @('rev-parse', $full))).Trim()
            $Cloud.LastSave = Get-Date
            $log = [string](Invoke-QueueGitChecked -RepoRoot $Cloud.Work -Arguments @('log', '--reverse', '--first-parent', '--format=%H%x1f%B%x1e', "$old..$($Cloud.Tip)"))
            foreach ($entry in ($log -split [char]0x1e)) {
                $commit, $message = $entry.Trim() -split [char]0x1f, 2
                if (-not $commit -or $Cloud.ResultCommit) { continue }
                Read-QueueCloudMessage -Cloud $Cloud -Commit $commit -Message ([string]$message).Trim()
            }
        }
    }
    $now = Get-Date
    if (-not $Cloud.GiveUp -and -not $Cloud.ResultCommit) {
        if (-not $Cloud.Started) {
            if (($now - $Cloud.Begin).TotalMinutes -ge [double]$Cloud.Plan.Settings.StartMinutes) { $Cloud.GiveUp = "it did not report within $($Cloud.Plan.Settings.StartMinutes) min" }
        }
        elseif (($now - $Cloud.LastSave).TotalMinutes -ge [double]$Cloud.Plan.Settings.SilentMinutes) { $Cloud.GiveUp = "it saved nothing for $($Cloud.Plan.Settings.SilentMinutes) min" }
    }
    if ($Cloud.StatusPath) {
        # The heartbeat a local run's process writes itself (AgentQueue.Process.ps1).
        $utc = { param([datetime]$t) $t.ToUniversalTime().ToString('o') }
        Write-QueueJson -Path $Cloud.StatusPath -Value ([ordered]@{ updated = (& $utc $now); agent_alive = $true; host_phase = 'following the cloud session'; last_output = (& $utc $Cloud.LastSave) })
    }
}

function Read-QueueCloudMessage {
    param([Parameter(Mandatory)]$Cloud, [Parameter(Mandatory)][string]$Commit, [AllowEmptyString()][string]$Message)
    $decode = { param($name) $m = [regex]::Match($Message, "(?m)^queue-cloud-$name-v1:(\S+)"); if ($m.Success) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Groups[1].Value)) } else { '' } }
    if ($Message -match '^queue-cloud-start-v1:(\S*)') {
        $Cloud.Started = $true
        if ($Matches[1] -and -not $Cloud.Session) { $Cloud.Session = $Matches[1] }
        Add-QueueCloudEvent -Cloud $Cloud -Text 'The cloud session checked out the task and started.'
        Write-QueueStep -Step 'working in a cloud session' -Detail $(if ($Cloud.Url) { $Cloud.Url } else { "$($Cloud.Plan.Target) environment" })
        return
    }
    if ($Message -match '(?m)^queue-cloud-result-v1:') {
        try { $Cloud.Result = & $decode 'result' } catch { $Cloud.Result = '' }
        $Cloud.ResultCommit = $Commit
        $context = [regex]::Match($Message, '(?m)^queue-cloud-context-v1:(\d+)')
        if ($context.Success) { $Cloud.Context = [long]$context.Groups[1].Value }
        try {
            foreach ($line in ((& $decode 'evidence') -split "`n")) {
                # Only GitHub's own attachment links: this is text a sandbox wrote, and the host posts it.
                if ($line -match '^(https://github\.com/user-attachments/assets/[0-9a-f-]{36}) ([A-Za-z0-9._-]{1,120})\s*$') { $Cloud.Evidence += [pscustomobject]@{ Url = $Matches[1]; Name = $Matches[2] } }
            }
        }
        catch { Write-Warning "The cloud session's evidence list is unreadable: $($_.Exception.Message)" }
        Add-QueueCloudEvent -Cloud $Cloud -Text 'The cloud session delivered its result.' -Context $Cloud.Context
        return
    }
    $files = @(([string](Invoke-QueueGit -RepoRoot $Cloud.Work -Arguments @('diff', '--name-only', $Cloud.Start, $Commit)).Output) -split "`n" | Where-Object { $_ }).Count
    $note = [regex]::Match($Message, '(?s)^cloud checkpoint: (.*)$')
    if ($note.Success) { Write-QueueCloudNote -Cloud $Cloud -Text $note.Groups[1].Value }
    $first = ($Message -split "`n")[0]
    Add-QueueCloudEvent -Cloud $Cloud -Text ("{0} ({1} file(s) changed)" -f $first.Substring(0, [Math]::Min(200, $first.Length)), $files)
}

function Invoke-QueueCloudRun {
    <# One implementer round in the cloud: starts (or, with ResumeSession, continues) a session on the exact
       content of Work, follows it and imports its work. Files as for a local run: prompt.md, events.jsonl,
       stderr.log, the result. Returns Started, ExitCode, Problem, Session, Url and Evidence. Started = $false
       means no session took the task: the ref is fenced off, the worktree is untouched, and the caller may
       run the round another way. #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)]$Account, [Parameter(Mandatory)]$Model, [Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$PromptText,
        [Parameter(Mandatory)][string]$SchemaPath, [Parameter(Mandatory)][string]$ResultPath, [string]$ResumeSession = '')
    $utf8 = [Text.UTF8Encoding]::new($false)
    $repo = [string](Get-Variable Repository -ValueOnly -ErrorAction SilentlyContinue)
    if ($repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') { $repo = '' }
    $queueCloud = @{ Repository = $repo; Work = $Work; Run = $RunId; Plan = $Plan; Speaker = $(if ($Account.Provider -eq 'claude') { 'Claude' } else { 'Codex' }); Ref = "agent-recovery/$IssueNumber/$RunId-wip"; Head = ''; Start = ''; Tip = ''
        StderrPath = (Join-Path $Dir 'stderr.log'); StatusPath = $(if ($Account.Provider -eq 'claude') { Join-Path $Dir 'status.json' } else { '' })
        Session = $ResumeSession; Url = ''; Started = $false; Result = ''; ResultCommit = ''; Context = [long]0; Evidence = @(); GiveUp = ''
        Begin = (Get-Date); LastSave = (Get-Date); LastPoll = [datetime]::MinValue; Writer = $null }
    $problem = ''
    $pushed = $false
    $recordPath = Get-QueueCloudRecordPath -Work $Work
    $record = [ordered]@{ issue = $IssueNumber; run = $RunId; provider = $Account.Provider; account = $Account.Key; ref = $queueCloud.Ref; start = ''; session = $ResumeSession; url = ''; closed = $false }
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    [IO.File]::WriteAllText($queueCloud.StderrPath, '', $utf8)
    $queueCloud.Writer = [IO.StreamWriter]::new((Join-Path $Dir 'events.jsonl'), $false, $utf8)
    $queueCloud.Writer.AutoFlush = $true
    try {
        # ---- The start commit: this worktree as it is, with the worker script in its message.
        Write-QueueStep -Step 'starting a cloud session' -Detail "$($Account.Provider), from $($queueCloud.Ref)"
        $repositoryId = '0'
        if ($Plan.Evidence) {
            $id = Invoke-Native -File 'gh' -Arguments @('api', "repos/$repo", '--jq', '.id')
            if ($id.ExitCode -eq 0 -and ([string]$id.Output).Trim() -match '^\d+$') { $repositoryId = ([string]$id.Output).Trim() }
        }
        $script = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'cloud-worker.sh'), [Text.Encoding]::UTF8).Replace("`r`n", "`n").
            Replace('{REF}', $queueCloud.Ref).Replace('{EVERY_MINUTES}', "$([Math]::Max(1, [int]$Plan.Settings.CheckpointMinutes))").Replace('{REPOSITORY_ID}', $repositoryId)
        $messagePath = Join-Path $Dir 'start-message.txt'
        [IO.File]::WriteAllText($messagePath, "WIP for issue #$IssueNumber ($RunId): cloud session start`n`n$script", $utf8)
        $queueCloud.Head = ([string](Invoke-QueueGitChecked -RepoRoot $Work -Arguments @('rev-parse', 'HEAD'))).Trim()
        $parents = @($queueCloud.Head)
        $merge = Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')
        if ($merge.ExitCode -eq 0) { $parents += ([string]$merge.Output).Trim() }
        $queueCloud.Start = (Push-QueueCloudCommit -Work $Work -Ref $queueCloud.Ref -Tree (Get-QueueContentTree -RepoRoot $Work) -Parents $parents -MessagePath $messagePath).Commit
        $queueCloud.Tip = $queueCloud.Start
        $pushed = $true
        $record.start = $queueCloud.Start
        Write-QueueJson -Path $recordPath -Value $record

        # ---- The session.
        $text = New-QueueCloudPrompt -Cloud $queueCloud -PromptText $PromptText -SchemaPath $SchemaPath -Continue:([bool]$ResumeSession)
        [IO.File]::WriteAllText((Join-Path $Dir 'prompt.md'), $text, $utf8)
        $queueCloud.Begin = Get-Date
        $queueCloud.LastSave = Get-Date
        if ($Account.Provider -eq 'claude') {
            $sent = if ($ResumeSession) { Send-QueueClaudeCloudMessage -Cloud $queueCloud -Session $ResumeSession -Text $text } else { Invoke-QueueCloudTrigger -Account $Account -Trigger $Plan.Target -Text $text }
            $queueCloud.Session = $sent.Session
            $queueCloud.Url = $sent.Url
            $queueCloud.Writer.WriteLine((ConvertTo-Json -Compress -InputObject ([ordered]@{ type = 'system'; subtype = 'cloud'; session_id = $sent.Session; url = $sent.Url })))
            Write-Host "Cloud session: $($sent.Url)"
            $record.session = $sent.Session
            $record.url = $sent.Url
            Write-QueueJson -Path $recordPath -Value $record
            while (-not $queueCloud.ResultCommit -and -not $queueCloud.GiveUp) {
                Start-Sleep -Seconds $script:QueueCloudPollSeconds
                Update-QueueCloudProgress -Cloud $queueCloud
            }
        }
        else {
            # Model only: with --cloud the CLI refuses a local effort override, and a resumed thread keeps its model.
            $arguments = if ($ResumeSession) { @('exec', 'resume', $ResumeSession, '--cloud', '--json', '-') }
                else { @('exec', '--cloud') + $(if ($Plan.Target -ne 'default') { @('--env', $Plan.Target) }) + $(if ($Model.Model) { @('--model', [string]$Model.Model) }) + @('--json', '-') }
            $cli = if ($env:CODEX_CLI_PATH) { $env:CODEX_CLI_PATH } else { [string](Get-Command codex -ErrorAction Stop).Source }
            $runCli = { param($arguments) Invoke-QueueAgentProcess -FilePath $cli -Arguments $arguments -StdinText $text -WorkingDirectory $Work -StderrPath $queueCloud.StderrPath `
                -RunId $RunId -OwnedPrefix $Work -StatusPath (Join-Path $Dir 'status.json') -ProcessLogPath (Join-Path $Dir 'processes.log') -QuietNoticeMinutes 0 `
                -FinishedGraceSeconds 60 -OnLine {
                    param($line)
                    $queueCloud.Writer.WriteLine($line)
                    if (-not $queueCloud.Session -and $line -match '"thread_id"\s*:\s*"([^"]+)"') { $queueCloud.Session = $Matches[1] }
                    if ($line -match '"type"\s*:\s*"item\.completed"' -and $line -match '"type"\s*:\s*"(agent_message|reasoning)"') {
                        try { Write-QueueCloudNote -Cloud $queueCloud -Text ([string](Get-QueueResultField ($line | ConvertFrom-Json).item 'text')) } catch { }
                    }
                } `
                -Done { [bool]($queueCloud.ResultCommit -or $queueCloud.GiveUp) } `
                -OnIdle { if (((Get-Date) - $queueCloud.LastPoll).TotalSeconds -ge $script:QueueCloudPollSeconds) { Update-QueueCloudProgress -Cloud $queueCloud } } }
            $code = & $runCli $arguments
            if (-not $queueCloud.ResultCommit) { Update-QueueCloudProgress -Cloud $queueCloud }
            if ($code -ne 0 -and $queueCloud.Session -and -not $queueCloud.ResultCommit -and -not $queueCloud.GiveUp) {
                $lost = 'stream (disconnected|ended)'
                if ([IO.File]::ReadAllText($queueCloud.StderrPath) -match '(?i)outcome (may be )?unknown') {
                    # The service did not confirm the start. A thread runs one turn at a time, so asking it again cannot put two at work.
                    Write-Host 'Codex did not confirm the start; asking the same cloud session again.'
                    Start-Sleep -Seconds $script:QueueCloudPollSeconds
                    $code = & $runCli @('exec', 'resume', $queueCloud.Session, '--cloud', '--json', '-')
                    $lost += '|already has an active turn'
                }
                # The CLI can lose its connection while the session works on. The work arrives on the ref either way.
                if ($code -ne 0 -and [IO.File]::ReadAllText($queueCloud.StderrPath) -match "(?i)$lost") {
                    Write-Host 'The connection to the cloud session was lost; still following its work.'
                    $queueCloud.StatusPath = Join-Path $Dir 'status.json'
                    while (-not $queueCloud.ResultCommit -and -not $queueCloud.GiveUp) {
                        Start-Sleep -Seconds $script:QueueCloudPollSeconds
                        Update-QueueCloudProgress -Cloud $queueCloud
                    }
                }
                elseif (-not $queueCloud.ResultCommit) { Update-QueueCloudProgress -Cloud $queueCloud }
            }
            if (-not $queueCloud.ResultCommit -and -not $queueCloud.GiveUp) { $queueCloud.GiveUp = "codex ended without delivering a result (exit $code)" }
        }
        $problem = $queueCloud.GiveUp
    }
    catch {
        if (Test-QueueStopClaimedError $_) { throw }
        $problem = $_.Exception.Message
    }
    finally { $queueCloud.Writer.Dispose() }

    # ---- Collect. Without a result the session is stopped first, so nothing is saved after the import.
    if ($queueCloud.ResultCommit -and -not $queueCloud.Result) { $problem = 'its result was unreadable' }
    $last = $queueCloud.ResultCommit
    if ($pushed -and $problem) {
        try { $last = Stop-QueueCloudSession -Work $Work -Ref $queueCloud.Ref -Why 'the queue took this task back' }
        catch { $last = $queueCloud.Tip; Write-Warning "Could not stop the cloud session of #$IssueNumber`: $($_.Exception.Message)" }
    }
    if ($queueCloud.Started -and $last) {
        try { Import-QueueCloudTree -Work $Work -From $queueCloud.Start -To $last -Ref $queueCloud.Ref }
        catch { $problem = (@($problem, $_.Exception.Message) | Where-Object { $_ }) -join '; ' }
    }
    if ($pushed) { $record.closed = $true; $record.session = $queueCloud.Session; Write-QueueJson -Path $recordPath -Value $record }
    if (-not $problem) { [IO.File]::WriteAllText($ResultPath, $queueCloud.Result, $utf8) }
    else {
        $problem = "Cloud session: $problem"
        [IO.File]::AppendAllText($queueCloud.StderrPath, "$problem`n", $utf8)
        Write-Host $problem
    }
    return [pscustomobject]@{ Started = [bool]$queueCloud.Started; ExitCode = $(if ($problem) { 1 } else { 0 }); Problem = $problem
        Session = $queueCloud.Session; Url = $queueCloud.Url; Evidence = @($queueCloud.Evidence) }
}

function Add-QueueCloudEvidenceComment {
    <# Shows on the issue what the cloud worker attached: the files are already GitHub attachments of this
       repository, so nothing is downloaded or committed. Best effort, like all evidence uploads. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$IssueNumber, [object[]]$Evidence = @())
    $Evidence = @($Evidence | Where-Object { $_ })
    if ($Evidence.Count -eq 0) { return }
    $body = "<!-- $script:QueueMarkerPrefix-evidence -->`n**Review evidence** (attached by the cloud worker)`n"
    foreach ($item in $Evidence) {
        # A video plays when its link stands alone in a paragraph.
        $body += "`n``$($item.Name)```n`n" + $(if ($item.Name -match '\.(mp4|mov|webm)$') { $item.Url } else { "![$($item.Name)]($($item.Url))" }) + "`n"
    }
    try { Add-QueueIssueComment -Repository $Repository -Number $IssueNumber -Body $body }
    catch { Write-Warning "Could not show the cloud worker's evidence on #$IssueNumber`: $($_.Exception.Message)" }
}
