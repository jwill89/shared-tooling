#Requires -Version 7.4
<#
.SYNOPSIS
What the scripts share for reading a native command's output: git, gh and npm write UTF-8,
which PowerShell decodes in the console's code page, so a path with a character outside
ASCII in it, such as an accented letter in a folder's name, comes back garbled.
#>

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Invoke-Utf8Output {
    <#
    .SYNOPSIS
    Runs a script block with the output of the native commands in it read as UTF-8.

    .DESCRIPTION
    Sets the console's output encoding to UTF-8, runs the block, and sets the encoding back
    to what it was, even when the block throws. The console is shared with the shell that
    started the script, which would otherwise keep UTF-8 after the script ends.

    The block runs as if inline: it sees the caller's variables, its redirections apply to
    the commands in it, its output is the function's output, and $LASTEXITCODE is the last
    native command's exit code.

    .PARAMETER ScriptBlock
    The commands whose output is read.

    .PARAMETER ArgumentList
    Values for the block's own parameters, in order.

    .EXAMPLE
    $tracked = Invoke-Utf8Output { git -C $root -c core.quotePath=false ls-files }

    .EXAMPLE
    Invoke-Utf8Output -ArgumentList $Shell, $Command -ScriptBlock { param($Program, $Text) & $Program -c $Text }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @()
    )
    $console = [Console]::OutputEncoding
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    try {
        & $ScriptBlock @ArgumentList
    } finally {
        [Console]::OutputEncoding = $console
    }
}

function Get-GitOutput {
    <#
    .SYNOPSIS
    Runs git and returns its output's lines, read as UTF-8 with paths unquoted, and throws
    when git fails.

    .DESCRIPTION
    Runs git with core.quotePath off and reads what it writes as UTF-8, so a path with a
    character outside ASCII comes back as it is, neither garbled nor quoted. git starts as a
    process of its own, in PowerShell's current folder, with each argument as it is: as a
    native command off Windows, PowerShell would first expand a pattern such as '*.ps1'
    against that folder's files, and git would list only those. What git writes to stderr is
    kept out of the lines returned. When git exits non-zero, it throws with git's arguments,
    its exit code and its stderr, so a git that can't read the repo (a dubious ownership, no
    repo at the path) never reads as an empty listing.

    .PARAMETER Argument
    git's arguments after its global options, such as ls-files, '*.ps1'.

    .PARAMETER Path
    The folder git runs in, passed as -C; the current folder when not given.

    .EXAMPLE
    $tracked = Get-GitOutput -Argument ls-files

    .EXAMPLE
    $configs = Get-GitOutput -Path $root -Argument ls-files, '--', '*osv-scanner.toml'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string[]]$Argument,
        [string]$Path
    )
    $gitArguments = @(if ($Path) { '-C', $Path }) + @('-c', 'core.quotePath=false') + $Argument
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $start = [System.Diagnostics.ProcessStartInfo]::new('git')
    foreach ($item in $gitArguments) { $start.ArgumentList.Add($item) }
    $start.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $code = $process.ExitCode
        $out = $stdout.GetAwaiter().GetResult()
        $err = $stderr.GetAwaiter().GetResult()
    } finally {
        $process.Dispose()
    }
    if ($code -ne 0) {
        $detail = if ($err.Trim()) { ': ' + (($err.Trim() -split '\r?\n' | ForEach-Object { $_.Trim() }) -join ' ') } else { '' }
        throw "git $($gitArguments -join ' ') failed (exit $code)$detail"
    }
    # Each line as PowerShell gives a native command's, with no empty line after the last.
    if (-not $out) { return }
    $lines = $out -split '\r?\n'
    if ($lines[-1] -eq '') { $lines = $lines[0..($lines.Count - 2)] }
    $lines
}

Export-ModuleMember -Function Invoke-Utf8Output, Get-GitOutput
