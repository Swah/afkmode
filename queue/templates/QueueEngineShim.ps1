# Shim: runs the shared queue engine's script of this same name for this checkout (see Use-QueueEngine.ps1
# beside it). Every argument is passed on. Copied from the engine's templates\QueueEngineShim.ps1.
. (Join-Path $PSScriptRoot 'Use-QueueEngine.ps1')
$global:LASTEXITCODE = 0
& (Join-Path (Get-QueueEngineDir) (Split-Path -Leaf $PSCommandPath)) @args
exit $LASTEXITCODE
