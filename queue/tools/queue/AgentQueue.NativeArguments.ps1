function ConvertTo-NativeArgument {
    <# Quotes one argument for CreateProcess by the rules every Microsoft C runtime parses back. #>
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($char in $Value.ToCharArray()) {
        if ($char -eq '\') { $slashes++; continue }
        if ($char -eq '"') { [void]$builder.Append('\' * ($slashes * 2 + 1)).Append('"') }
        else { [void]$builder.Append('\' * $slashes).Append($char) }
        $slashes = 0
    }
    [void]$builder.Append('\' * ($slashes * 2)).Append('"')
    return $builder.ToString()
}

function Start-QueueNativeWithoutInput {
    <# Starts StartInfo with an empty, closed stdin. A Start-Job helper's own stdin is the pipe its host keeps
       reading, and a child that inherits it (git, Python) blocks forever while it starts up. #>
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo)
    $StartInfo.RedirectStandardInput = $true
    $process = [Diagnostics.Process]::Start($StartInfo)
    try { $process.StandardInput.Close() } catch [IO.IOException] { }   # it ended first
    return $process
}
