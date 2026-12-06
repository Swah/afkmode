[CmdletBinding(DefaultParameterSetName = 'Check')]
param(
    # Set only after confirming this CLI is signed in with included plan quota.
    [Parameter(Mandatory, ParameterSetName = 'Enable')][switch]$EnableIncludedQuota,
    [Parameter(Mandatory, ParameterSetName = 'Disable')][switch]$Disable
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Process.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Slots.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.GeminiReview.ps1')

$homePath = Get-QueueGeminiHome
$marker = Join-Path $homePath 'enabled.json'
if (-not $EnableIncludedQuota -and -not $Disable) {
    $client = Get-QueueGeminiClient
    $state = Read-QueueJson -Path $marker
    if ($state -and $state.client -ceq $client.Stamp -and $state.model -ceq $script:QueueGeminiModel) {
        Write-Host "Gemini review preflight recorded for $script:QueueGeminiModel."
    }
    else { Write-Host 'Gemini review is inactive. Run with -EnableIncludedQuota after verifying the CLI subscription.' }
    return
}
$lock = Enter-QueueGeminiReview -HomePath $homePath
if ($null -eq $lock) { throw 'A Gemini review is running. Retry after it finishes.' }
try {
    if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker }
    if ($Disable) { Write-Host 'Gemini review disabled.'; return }
    $client = Get-QueueGeminiClient
    $repo = Get-QueueRepoRoot
    $runId = 'gemini-preflight-' + [guid]::NewGuid().ToString('N')
    $receipt = [guid]::NewGuid().ToString('N')
    $prompt = @'
Independently review this small change in a read-only workspace. The requirement is to
include 3 in the printed range. The change would print 1, 2 and 3 through range(1, 4).
Read sample.txt using a file viewing tool. It contains the review receipt for this check.
Return the review JSON using the schema. Start the summary with the receipt, then one
space, then your review summary. Use no shell, network, or write tools.
'@
    $result = Invoke-QueueGeminiTurn -Client $client -HomePath $homePath -Prompt $prompt -Receipt $receipt `
        -Preflight -Seconds 60 -RunId $runId -Checkout $repo
    if ($result['Problem']) { throw ("Gemini review is inactive. Preflight failed: " + $result.Problem) }
    if ($result.Review.verdict -cne 'accept') { throw 'Gemini review is inactive. Preflight did not accept the known-good fixture.' }
    if ((Get-QueueGeminiClient).Stamp -cne $client.Stamp) { throw 'Antigravity changed during preflight.' }
    $cooldown = Join-Path $homePath 'cooldown.json'
    if (Test-Path -LiteralPath $cooldown) { Remove-Item -LiteralPath $cooldown }
    Write-QueueJson -Path $marker -Value @{ model = $script:QueueGeminiModel; client = $client.Stamp; tested = [datetime]::UtcNow.ToString('o') }
    Write-Host "$script:QueueGeminiModel returned accept in the read-only preflight. Gemini review is enabled."
}
finally { $lock.Dispose() }
