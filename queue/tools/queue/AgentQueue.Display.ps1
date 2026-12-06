function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
}

function New-QueueDisplay {
    param([string]$Provider, $Schema, [datetime]$Now = [datetime]::UtcNow)
    return @{
        Provider = $Provider; Schema = $Schema; LastUpdate = $Now; Activity = 'Waiting for an agent update.'
        PublicReasoning = $false; SawReasoning = $false; UnrecognizedSummary = $false
        ToolFailures = @{}
        ProviderErrors = [Collections.Generic.Dictionary[string,datetime]]::new([StringComparer]::Ordinal)
        CodexItemTextIsPublic = $false
        ClaudeEvents = [Collections.Generic.HashSet[string]]::new()
        CodexReasoning = [Collections.Generic.List[hashtable]]::new()
    }
}

function Write-QueueNarrative {
    param($Display, [string]$Text, [datetime]$Now, [switch]$Reasoning)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if (-not $Reasoning -and $Text.Trim() -match '(?s)^(?:```(?:json)?\s*)?\{.*\}(?:\s*```)?$') {
        try {
            $result = $Text.Substring($Text.IndexOf('{'), $Text.LastIndexOf('}') - $Text.IndexOf('{') + 1) | ConvertFrom-Json -ErrorAction Stop
            $required = @(Get-Prop $Display.Schema 'required')
            if ($required.Count -gt 0 -and $null -ne $required[0] -and
                @($required | Where-Object { $null -eq $result -or $null -eq $result.PSObject.Properties[$_] }).Count -eq 0) { return }
        } catch { }
    }
    $Display.LastUpdate = $Now
    $Display.Activity = 'Waiting for an agent update.'
    if ($Reasoning) {
        $Display.SawReasoning = $true
        Write-Host "[$($Display.Provider) reasoning] $($Text.Trim([char]13, [char]10))"
    }
    else { Write-Host $Text }
}

function Show-QueueActivity {
    param($Display, [datetime]$Now = [datetime]::UtcNow)
    if (-not $Display.Activity -or ($Now - $Display.LastUpdate).TotalSeconds -lt 45) { return }
    Write-Host "[Activity] $($Display.Activity)"
    $Display.Activity = ''
    $Display.LastUpdate = $Now
}

function Set-QueueToolActivity {
    param($Display, [string]$Kind, [string]$Command)
    $validation = '(?i)' + (Join-QueueRegexAlternatives -Builtin 'Test-AgentQueue|Stop-QueueTestProcesses|godot.*--headless' -Extra ([string](Get-QueuePatternSetting 'ValidationCommands')))
    $Display.Activity = switch -Regex ($Kind) {
        '^(Bash|PowerShell|command_execution)$' {
            if ($Command -match $validation) { 'Validation tool activity.' }
            else { 'Command-line tool activity.' }
        }
        '^(Read|Grep|Glob|read_file|grep_search|glob)$' { 'File inspection.' }
        '^(Edit|Write|MultiEdit|write_file|replace|file_change)$' { 'File editing.' }
        default { 'Tool activity.' }
    }
}

function Show-QueueToolFailure {
    param($Display, [string]$Text, [string]$Fallback, [datetime]$Now)
    # A denial can explain a blocked run. Ordinary command output stays in events.jsonl.
    if ($Text -match '(?im)^.*(?:permission (?:denied|rejected)|approval (?:denied|rejected)|auto.review.{0,30}reject|blocked by|queued Godot launches require|rejected:).*$') {
        $detail = $Matches[0].Trim()
    }
    elseif ($Fallback) { $detail = "$Fallback See events.jsonl." }
    else { return }
    if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) + '...' }
    $previous = $Display.ToolFailures[$detail]
    if ($null -eq $previous -or ($Now - $previous).TotalSeconds -ge 45) {
        $Display.ToolFailures[$detail] = $Now
        Write-Host "[$($Display.Provider) tool error] $detail"
    }
}

function Write-QueueProviderError {
    param($Display, [string]$Text, [datetime]$Now)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    # Codex emits the runner's known hook-trust startup notice as an error event.
    # The notice stays in the raw log along with other provider output.
    if ($Display.Provider -eq 'Codex' -and $Text -ceq '`--dangerously-bypass-hook-trust` is enabled. Enabled hooks may run without review for this invocation.') { return }
    if ($Display.ProviderErrors.ContainsKey($Text) -and ($Now - $Display.ProviderErrors[$Text]).TotalSeconds -lt 45) { return }
    $Display.ProviderErrors[$Text] = $Now
    Write-Host "[$($Display.Provider) error] $Text"
}

function Show-QueueClaudeStyleEvent {
    param($Display, $Event, [datetime]$Now)
    $uuid = [string](Get-Prop $Event 'uuid')
    if ($uuid -and -not $Display.ClaudeEvents.Add($uuid)) { return }
    $message = Get-Prop $Event 'message'
    switch ([string](Get-Prop $Event 'type')) {
        'assistant' {
            $thinkingDisplay = [string](Get-Prop $Event 'thinking_display')
            foreach ($block in @(Get-Prop $message 'content')) {
                switch ([string](Get-Prop $block 'type')) {
                    'text' { Write-QueueNarrative $Display ([string](Get-Prop $block 'text')) $Now }
                    'thinking' {
                        if ($Display.PublicReasoning -and $thinkingDisplay -in @('', 'summarized')) {
                            Write-QueueNarrative $Display ([string](Get-Prop $block 'thinking')) $Now -Reasoning
                        }
                    }
                    'tool_use' {
                        $name = [string](Get-Prop $block 'name')
                        if ($name -ne 'StructuredOutput') {
                            Set-QueueToolActivity $Display $name ([string](Get-Prop (Get-Prop $block 'input') 'command'))
                        }
                    }
                }
            }
        }
        'user' {
            foreach ($block in @(Get-Prop $message 'content')) {
                if ((Get-Prop $block 'type') -ne 'tool_result' -or -not (Get-Prop $block 'is_error')) { continue }
                $content = Get-Prop $block 'content'
                $detail = if ($content -is [string]) { $content } else {
                    (@($content) | ForEach-Object { Get-Prop $_ 'text' }) -join [Environment]::NewLine
                }
                Show-QueueToolFailure $Display $detail 'A tool reported an error.' $Now
            }
        }
        'result' {
            $Display.Activity = ''
            if (Get-Prop $Event 'is_error') {
                $details = @(Get-Prop $Event 'errors') -join [Environment]::NewLine
                if (-not $details) { $details = [string](Get-Prop (Get-Prop $Event 'error') 'message') }
                if (-not $details) { $details = [string](Get-Prop $Event 'result') }
                Write-QueueProviderError $Display "$(Get-Prop $Event 'subtype') $details" $Now
            }
            foreach ($denial in @(Get-Prop $Event 'permission_denials')) {
                if ($null -ne $denial) { Write-Host "[$($Display.Provider) tool error] Permission denied for $(Get-Prop $denial 'tool_name'). See events.jsonl." }
            }
        }
        'error' { Write-QueueProviderError $Display ([string](Get-Prop $Event 'message')) $Now }
    }
}

function Test-QueueCodexFlatSummary {
    param($Flat, $Parts)
    if ($Flat.Count -ne 1 -or $Parts.Count -le 1 -or -not $Flat['0']) { return $false }
    $escaped = @($Parts.Keys | Sort-Object { [int]$_ } | ForEach-Object { [regex]::Escape($Parts[$_]) })
    return $Flat['0'] -cmatch ('\A' + ($escaped -join '\s*') + '\z')
}

function Show-QueueCodexReasoning {
    param($Display, $Item, [string]$Source, [datetime]$Now, [switch]$AllowText)
    if (-not $Display.PublicReasoning) { return }
    $id = [string](Get-Prop $Item 'id')
    if (-not $id) { $id = [string](Get-Prop $Item 'item_id') }
    $summary = @(Get-Prop $Item 'summary')
    $offset = 0
    if ($AllowText -and ($summary.Count -eq 0 -or ($summary.Count -eq 1 -and $null -eq $summary[0]))) {
        $summary = @((Get-Prop $Item 'text'))
        $offset = [int](Get-Prop $Item 'summary_index')
    }
    $texts = [ordered]@{}
    for ($index = 0; $index -lt $summary.Count; $index++) {
        $entry = $summary[$index]
        if ($null -eq $entry) { continue }
        $kind = [string](Get-Prop $entry 'type')
        if ($kind -and $kind -ne 'summary_text') {
            $Display.UnrecognizedSummary = $true
            continue
        }
        $text = if ($entry -is [string]) { $entry } else { [string](Get-Prop $entry 'text') }
        if ($entry -isnot [string] -and $null -eq (Get-Prop $entry 'text')) { $Display.UnrecognizedSummary = $true }
        if (-not [string]::IsNullOrWhiteSpace($text)) { $texts[[string]($index + $offset)] = $text }
    }
    if ($texts.Count -eq 0) { return }

    $record = $null
    $exact = @()
    $prefix = @()
    foreach ($candidate in $Display.CodexReasoning) {
        if ($candidate.Sources.ContainsKey($Source)) {
            if ($id -and $candidate.Sources[$Source] -ceq $id) { $record = $candidate; break }
            continue
        }
        if ($id -and $candidate.Sources.ContainsValue($id)) { $record = $candidate; break }
        # Exec can flatten summary[] into one item.text. Count that as a complete mirror.
        if ((Test-QueueCodexFlatSummary $texts $candidate.Texts) -or (Test-QueueCodexFlatSummary $candidate.Texts $texts)) {
            $exact += $candidate
            continue
        }
        $overlap = $false
        $exactParts = 0
        foreach ($key in $texts.Keys) {
            $previous = [string]$candidate.Texts[$key]
            if (-not $previous) { continue }
            $text = $texts[$key]
            if ($text -ceq $previous) { $exactParts++ }
            $overlap = $text.StartsWith($previous, [StringComparison]::Ordinal) -or
                $previous.StartsWith($text, [StringComparison]::Ordinal)
            if (-not $overlap) { break }
        }
        if ($overlap) {
            $prefix += $candidate
            if ($exactParts -eq $texts.Count -and $exactParts -eq $candidate.Texts.Count) { $exact += $candidate }
        }
    }
    if ($null -eq $record) {
        if ($exact.Count -eq 1) { $record = $exact[0] }
        elseif ($exact.Count -eq 0 -and $prefix.Count -eq 1) { $record = $prefix[0] }
    }
    if ($null -eq $record) {
        $record = @{ Sources = @{}; Texts = @{} }
        $Display.CodexReasoning.Add($record)
    }
    $record.Sources[$Source] = $id
    if (Test-QueueCodexFlatSummary $record.Texts $texts) {
        foreach ($key in $texts.Keys) { $record.Texts[$key] = $texts[$key] }
        return
    }
    if (Test-QueueCodexFlatSummary $texts $record.Texts) { return }
    foreach ($key in $texts.Keys) {
        $text = $texts[$key]
        $previous = [string]$record.Texts[$key]
        if ($previous.StartsWith($text, [StringComparison]::Ordinal)) { continue }
        $newText = $text
        if ($text.StartsWith($previous, [StringComparison]::Ordinal)) { $newText = $text.Substring($previous.Length) }
        $record.Texts[$key] = $text
        Write-QueueNarrative $Display $newText $Now -Reasoning
    }
}

function Show-QueueCodexEvent {
    param($Display, $Event, [datetime]$Now)
    $type = [string](Get-Prop $Event 'type')
    switch -Regex ($type) {
        '^turn\.started$' { $Display.CodexReasoning.Clear() }
        '^item\.(started|updated|completed)$' {
            $item = Get-Prop $Event 'item'
            $kind = [string](Get-Prop $item 'type')
            switch ($kind) {
                'agent_message' {
                    if ($type -eq 'item.completed') { Write-QueueNarrative $Display ([string](Get-Prop $item 'text')) $Now }
                }
                { $_ -in @('reasoning', 'reasoning_summary', 'reasoning-summary') } {
                    Show-QueueCodexReasoning $Display $item 'item' $Now -AllowText:($kind -ne 'reasoning' -or $Display.CodexItemTextIsPublic)
                }
                { $_ -in @('command_execution', 'file_change', 'mcp_tool_call', 'web_search', 'collab_tool_call') } {
                    Set-QueueToolActivity $Display $kind ([string](Get-Prop $item 'command'))
                    if ($type -ne 'item.completed') { break }
                    $code = Get-Prop $item 'exit_code'
                    if ($null -ne $code -and $code -ne 0) {
                        Show-QueueToolFailure $Display ([string](Get-Prop $item 'aggregated_output')) "Command exited with code $code." $Now
                    }
                    elseif ((Get-Prop $item 'status') -eq 'failed') {
                        Show-QueueToolFailure $Display ([string](Get-Prop (Get-Prop $item 'error') 'message')) 'A tool reported an error.' $Now
                    }
                }
                'error' {
                    if ($type -eq 'item.completed') { Write-QueueProviderError $Display ([string](Get-Prop $item 'message')) $Now }
                }
            }
        }
        '^response_item$' {
            $item = Get-Prop $Event 'payload'
            if ((Get-Prop $item 'type') -eq 'reasoning') {
                # The underlying response item may carry raw or encrypted data. Only summary[] is public.
                Show-QueueCodexReasoning $Display $item 'response' $Now
            }
        }
        '^(reasoning_summary|reasoning-summary|reasoning_summary_text|response\.reasoning_summary_text\.done)$' {
            Show-QueueCodexReasoning $Display $Event 'summary' $Now -AllowText
        }
        '^agent_message$' {
            $text = [string](Get-Prop $Event 'text')
            if (-not $text) { $text = [string](Get-Prop $Event 'message') }
            Write-QueueNarrative $Display $text $Now
        }
        '^error$' { Write-QueueProviderError $Display ([string](Get-Prop $Event 'message')) $Now }
        '^turn\.failed$' {
            $Display.Activity = ''
            Write-QueueProviderError $Display ([string](Get-Prop (Get-Prop $Event 'error') 'message')) $Now
        }
        '^turn\.completed$' { $Display.Activity = '' }
    }
}

function Show-QueueProviderEvent {
    param($Display, $Event, [datetime]$Now = [datetime]::UtcNow)
    if ($Display.Provider -eq 'Codex') { Show-QueueCodexEvent $Display $Event $Now }
    else { Show-QueueClaudeStyleEvent $Display $Event $Now }
    Show-QueueActivity $Display $Now
}
