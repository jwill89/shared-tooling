#Requires -Version 7.4
<#
.SYNOPSIS
What the suites share for a scratch folder: saving and restoring environment variables, git
that reads none of this machine's settings, scratch repos, and native commands that stop the
suite when they fail.

.DESCRIPTION
A script under test runs in the suite's own scope, where its stand-ins and mocks are, so each
suite runs it itself; only the setup around it lives here.
#>

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# The variables git reads that this machine's shell might set, and the identity it commits as.
$script:GitVariable = @(
    'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME',
    'GIT_COMMITTER_EMAIL', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_CEILING_DIRECTORIES'
)

function Save-Environment {
    <#
    .SYNOPSIS
    The current values of the named environment variables, $null for each one not set.
    #>
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] [string[]]$Name)
    $saved = @{}
    foreach ($item in $Name) {
        $saved[$item] = [Environment]::GetEnvironmentVariable($item)
    }
    $saved
}

function Restore-Environment {
    <#
    .SYNOPSIS
    Puts back the environment variables Save-Environment read, removing those that weren't set.
    #>
    param([Parameter(Mandatory)] [hashtable]$Saved)
    foreach ($item in $Saved.Keys) {
        Write-EnvironmentVariable -Name $item -Value $Saved[$item]
    }
}

function Write-EnvironmentVariable {
    <#
    .SYNOPSIS
    Sets an environment variable, or removes it for $null: PowerShell hands .NET an empty
    string for $null, which would leave the variable set and empty.
    #>
    param([Parameter(Mandatory)] [string]$Name, [object]$Value)
    if ($null -eq $Value) {
        Remove-Item -LiteralPath "Env:$Name" -ErrorAction SilentlyContinue
    } else {
        Set-Item -LiteralPath "Env:$Name" -Value ([string]$Value)
    }
}

function Enter-ScratchGit {
    <#
    .SYNOPSIS
    Makes git read an empty global config in the folder and no system config, and commit as a
    made-up author; returns what Exit-ScratchGit puts back.
    #>
    [OutputType([hashtable])]
    param([Parameter(Mandatory)] [string]$Folder)
    $saved = Save-Environment -Name $script:GitVariable
    $null = New-Item -ItemType Directory -Force -Path $Folder
    $config = Join-Path $Folder 'gitconfig'
    [IO.File]::WriteAllText($config, "[init]`n`tdefaultBranch = main`n")
    foreach ($item in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_CEILING_DIRECTORIES') {
        Write-EnvironmentVariable -Name $item -Value $null
    }
    $env:GIT_CONFIG_GLOBAL = $config
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_AUTHOR_NAME = $env:GIT_COMMITTER_NAME = 'Test'
    $env:GIT_AUTHOR_EMAIL = $env:GIT_COMMITTER_EMAIL = 'test@example.com'
    $saved
}

function Exit-ScratchGit {
    <#
    .SYNOPSIS
    Puts back git's environment as Enter-ScratchGit found it.
    #>
    param([Parameter(Mandatory)] [hashtable]$Saved)
    Restore-Environment -Saved $Saved
}

function Invoke-Checked {
    <#
    .SYNOPSIS
    Runs a native command, and stops the suite when it fails.
    #>
    param([Parameter(Mandatory)] [scriptblock]$Command)
    $output = & $Command
    if ($LASTEXITCODE) {
        throw "{$Command} failed (exit $LASTEXITCODE): $output"
    }
    $output
}

function Initialize-ScratchRepo {
    <#
    .SYNOPSIS
    A git repo on main at the path, holding the files given (relative path to text, written
    with LF endings), committed when any are given; returns its full path.

    .PARAMETER Origin
    The URL the origin remote names, which nothing fetches unless a test points it somewhere real.
    #>
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [System.Collections.IDictionary]$File = @{},
        [string]$Origin = 'https://github.com/owner/app.git'
    )
    $null = New-Item -ItemType Directory -Force -Path $Path
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    Invoke-Checked { git -C $full init --quiet -b main }
    if ($Origin) {
        Invoke-Checked { git -C $full remote add origin $Origin }
    }
    if ($File.Count) {
        Add-ScratchFile -Repo $full -File $File
        Invoke-Checked { git -C $full add -A }
        Invoke-Checked { git -C $full commit --quiet -m 'First commit' }
    }
    $full
}

function Add-ScratchFile {
    <#
    .SYNOPSIS
    Writes files into a folder, each relative path to its text, with LF endings and UTF-8.
    #>
    param(
        [Parameter(Mandatory)] [string]$Repo,
        [Parameter(Mandatory)] [System.Collections.IDictionary]$File
    )
    foreach ($item in $File.GetEnumerator()) {
        $target = Join-Path $Repo $item.Key
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target)
        [IO.File]::WriteAllText($target, ([string]$item.Value -replace "`r`n", "`n"), [Text.UTF8Encoding]::new($false))
    }
}

function Get-ScratchFolder {
    <#
    .SYNOPSIS
    A path for a new folder under the temp folder, its name holding a space and a letter outside
    ASCII, and not there yet.
    #>
    [OutputType([string])]
    param([Parameter(Mandatory)] [string]$Name)
    Join-Path ([IO.Path]::GetTempPath()) ('{0} r{1}sum{1} {2}' -f $Name, [char]0xE9, [guid]::NewGuid().ToString('N').Substring(0, 12))
}

function Find-Bash {
    <#
    .SYNOPSIS
    The bash a check runs in: on Windows the one Git ships, since the bash first on PATH may be
    WSL's; elsewhere the one on PATH. Nothing when there is none.
    #>
    [OutputType([string])]
    param()
    if (-not $IsWindows) {
        return (Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    }
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $folder = if ($git) { Split-Path -Parent $git.Source }
    while ($folder) {
        foreach ($candidate in 'bin/bash.exe', 'usr/bin/bash.exe') {
            $path = Join-Path $folder $candidate
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                return $path
            }
        }
        $folder = Split-Path -Parent $folder
    }
}

Export-ModuleMember -Function Find-Bash, Save-Environment, Restore-Environment, Write-EnvironmentVariable, Enter-ScratchGit, Exit-ScratchGit, Invoke-Checked, Initialize-ScratchRepo, Add-ScratchFile, Get-ScratchFolder
