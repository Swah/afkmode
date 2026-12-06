[CmdletBinding()]
param([Parameter(Mandatory)][string]$KeyFile)

# Claude Code apiKeyHelper for the queue's API-credits account. Claude runs it from the
# per-run settings file and reads the key from stdout, so the key never sits on a command line or in
# an environment variable the agent's tools inherit. The file is DPAPI-encrypted for the Windows user
# who ran Set-QueueApiAccount.ps1; nothing else can decrypt it. Prints nothing else, ever.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try {
    $secure = (Get-Content -Raw -LiteralPath $KeyFile).Trim() | ConvertTo-SecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { [Console]::Out.Write([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    exit 0
}
catch {
    # No detail: the message could name the file's contents.
    [Console]::Error.WriteLine('The queue API key could not be read.')
    exit 1
}
