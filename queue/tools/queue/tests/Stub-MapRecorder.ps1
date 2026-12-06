# A stand-in for tools/record_levels.py in the queue's offline checks: no engine.
# Run by Invoke-QueueHostArtifact through Invoke-QueueGate, in the checkout (the working directory).
#   import            the import step: exits 0.
#   record [-- --report=<path>]
# MP_TEST_DIR holds mode.txt and runs.txt. Modes: pass (writes the artifact from the proof inputs and a
# proved report), unproved (a no_proof report, exit 2, nothing written), slow (sleeps past any test
# timeout), lie (exits 0 with no report and no artifact).
$dir = $env:MP_TEST_DIR
if ($args.Count -gt 0 -and $args[0] -eq 'import') { exit 0 }
Add-Content -LiteralPath (Join-Path $dir 'runs.txt') -Value 'run'
$mode = ([IO.File]::ReadAllText((Join-Path $dir 'mode.txt'))).Trim()
$report = ''
foreach ($a in $args) { if ([string]$a -like '--report=*') { $report = ([string]$a).Substring(9) } }
$key = 'fake|0|5/12'
$read = { param($p) if (Test-Path -LiteralPath $p) { ([IO.File]::ReadAllText($p)).Trim() } else { '' } }
$entry = [ordered]@{ key = $key; seed = 0; mode = 'fake'; theme = 'Alpha'; ms = 5; attempts_tried = 1; recorded_attempt = -1 }
switch ($mode) {
    'pass' {
        $plan = [ordered]@{ gen = (& $read 'src\sim\gen.py'); other = (& $read 'src\sim\other.py') }
        $maps = [ordered]@{ maps = [ordered]@{ $key = [ordered]@{ attempt = 3; plan = $plan } } }
        [IO.File]::WriteAllText((Join-Path (Get-Location) 'data\levels\levels.json'), ($maps | ConvertTo-Json -Depth 6).Replace("`r`n", "`n") + "`n")
        $entry.verdict = 'proved'; $entry.attempt = 3; $entry.kept_recorded = $false
        [IO.File]::WriteAllText($report, ([ordered]@{ verdict = 'proved'; detail = 'all 1 expected maps proved'; written = $true; expected = @($key); maps = @($entry); skipped = @() } | ConvertTo-Json -Depth 6))
        exit 0
    }
    'unproved' {
        $entry.verdict = 'no_proof'; $entry.detail = 'reasons: insufficient_supply x512; first failing stages: stage 4 (threshold 46.8) x512; missing Live answers: 0'
        [IO.File]::WriteAllText($report, ([ordered]@{ verdict = 'no_proof'; detail = 'not written: 0 of 1 expected maps proved'; written = $false; expected = @($key); maps = @($entry); skipped = @() } | ConvertTo-Json -Depth 6))
        exit 2
    }
    'slow' { Start-Sleep -Seconds 60; exit 0 }
    default { exit 0 }
}
