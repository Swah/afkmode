Set-StrictMode -Version Latest

# Central module-loading helper for queue entry points (watcher, slots, supervisor, Agy batch,
# publication resume). Entry points dot-source the paths returned by Get-QueueModulePaths at
# their own script scope so all entry points share one canonical dependency order and cannot drift.

function Get-QueueModuleNames {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('watcher', 'watcher-slots', 'slot', 'supervise', 'batch', 'publication', 'process')]
        [string]$Profile
    )
    switch ($Profile) {
        'watcher'       { return @('Common', 'Schedule', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'DecisionVerdicts', 'Judgment', 'Process', 'Slots', 'Runtime', 'Review') }
        'watcher-slots' { return @('Worktree', 'Checkin', 'Budget', 'Handover', 'Host') }
        'slot'          { return @('Common', 'Schedule', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover') }
        'supervise'     { return @('Common', 'Schedule', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Runtime', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover') }
        'batch'         { return @('Common', 'Git', 'NativeArguments', 'Worktree', 'Task', 'Review', 'AgyValidation') }
        'publication'   { return @('Common', 'Git', 'Process', 'Completion') }
        'process'       { return @('Process') }
    }
}

function Get-QueueModulePaths {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('watcher', 'watcher-slots', 'slot', 'supervise', 'batch', 'publication', 'process')]
        [string]$Profile,
        [string]$QueueDir = $PSScriptRoot
    )
    return @(Get-QueueModuleNames -Profile $Profile | ForEach-Object { Join-Path $QueueDir "AgentQueue.$_.ps1" })
}
