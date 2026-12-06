# Queue-native Godot may do imports, exports and state checks only. Validate BEFORE
# process creation (hiding a console cannot hide an engine-created render window).
function Assert-QueueGodotLaunch {
    param([string]$Command, [string[]]$Arguments)
    $leaf = [IO.Path]::GetFileName($Command)
    if (@($script:QueueProject.HumanLaunchers | Where-Object { $_ -and $leaf -like [string]$_ }).Count -gt 0) { throw 'Human game launcher refused in unattended queue gates.' }
    if ($leaf -match '(?i)^godot(?:_v.*)?(?:\.exe|\.ps1)?$') {
        $engine = @()
        foreach ($argument in $Arguments) {
            if ($argument -eq '--') { break }
            $engine += $argument
        }
        if ($engine -cnotcontains '--headless' -or @($engine | Where-Object { $_ -match '^--display-driver(?:=|$)' }).Count -gt 0) {
            throw 'Unsafe queued Godot launch refused before process creation: require --headless before -- and no display-driver override.'
        }
    } elseif ($leaf -match '(?i)^(powershell|pwsh|cmd|python|python3|node)(\.exe)?$') {
        # Known indirect routes. Unknown scripts still need review; this is not a
        # security boundary for arbitrary programs that can create subprocesses.
        $text = $Arguments -join ' '
        if ($text -match '(?i)godot' -or ($script:QueueProject.RefusedCommands -and $text -match $script:QueueProject.RefusedCommands)) {
            throw 'Indirect queued Godot gate refused. Configure the project''s Godot launcher directly with --headless.'
        }
    }
}
