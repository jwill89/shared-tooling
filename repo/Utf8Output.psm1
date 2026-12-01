#Requires -Version 7.4
<#
.SYNOPSIS
What the scripts share for reading a native command's output: git, gh and npm write UTF-8,
which PowerShell decodes in the console's code page, so a path with a character outside
ASCII in it, such as an accented letter in a folder's name, comes back garbled.
#>

$ErrorActionPreference = 'Stop'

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

Export-ModuleMember -Function Invoke-Utf8Output
