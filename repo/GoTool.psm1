#Requires -Version 7.6
<#
.SYNOPSIS
What the scripts share for running a Go tool at a pinned version as itself: built once and
kept, where `go run` checks the build each time, builds it again whenever Go's version moves
or its cache is trimmed, and turns every exit code into 1.
#>

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

function Install-GoTool {
    <#
    .SYNOPSIS
    The path of a Go tool's pinned build, built with go install first when there is none yet.

    .DESCRIPTION
    Returns the build a self-hosted runner's image holds under CI_GO_TOOLS
    (runner/toolchains.txt) when it has that version. Otherwise it returns the one in a
    folder of the version's own under the user's cache folder (LOCALAPPDATA on Windows,
    XDG_CACHE_HOME or ~/.cache elsewhere), which only the first call builds, so only that
    call needs Go. It throws when Go is missing or the build fails, and a build that fails
    or is cut off leaves nothing a later call would take for the tool.

    .PARAMETER Name
    The tool as its messages call it.

    .PARAMETER Program
    The build's name without .exe, as go install gives it: the package's last element, or
    the one before it when that is a major version.

    .PARAMETER Package
    The package go install builds.

    .PARAMETER Version
    The release, with its v.

    .EXAMPLE
    $linter = Install-GoTool -Name 'Linter' -Program linter -Package example.com/cmd/linter -Version v1.2.3
    & $linter run
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [string]$Program,
        [Parameter(Mandatory)] [string]$Package,
        [Parameter(Mandatory)] [string]$Version
    )
    $leaf = $IsWindows ? "$Program.exe" : $Program
    if ($env:CI_GO_TOOLS) {
        $baked = Join-Path -Path $env:CI_GO_TOOLS -ChildPath "$Package@$Version" -AdditionalChildPath $leaf
        if (Test-Path -LiteralPath $baked -PathType Leaf) {
            return $baked
        }
    }
    $cache = if ($IsWindows) { $env:LOCALAPPDATA } elseif ($env:XDG_CACHE_HOME) { $env:XDG_CACHE_HOME } else { Join-Path $HOME '.cache' }
    $folder = Join-Path $cache "shared-tooling/$Program/$Version"
    $path = Join-Path $folder $leaf
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        return $path
    }
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        throw "Go is not on PATH: $Name is built with go install. Install Go (https://go.dev/dl/) and try again."
    }
    Write-Host "Building $Name $Version, which later runs reuse."
    # Built beside the folder, then moved in whole, so a build cut off leaves nothing there
    # that a later run would take for the tool.
    $staging = Join-Path (Split-Path -Parent $folder) "build-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force -Path $folder, $staging | Out-Null
    $savedBin = $env:GOBIN
    $env:GOBIN = $staging
    try {
        go install "$Package@$Version"
        if ($LASTEXITCODE -ne 0) {
            throw "go install couldn't build $Name $Version (exit $LASTEXITCODE)."
        }
        # Another run may have built it meanwhile, and Windows won't replace a program that
        # is running.
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            Move-Item -LiteralPath (Join-Path $staging $leaf) -Destination $path -Force
        }
    } finally {
        $env:GOBIN = $savedBin
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
    $path
}

Export-ModuleMember -Function Install-GoTool
