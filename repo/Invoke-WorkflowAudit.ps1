#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Audits the project's workflows and actions with zizmor, under the shared settings.

.DESCRIPTION
    zizmor reads every workflow and action in the project's .github folder, not the shared
    submodule's, for what would let a job, or code it runs, reach further than it should: an
    action named by a tag its owner can move, a checkout that leaves its token on disk, a
    value from a pull request run as shell, a token with more permissions than its job uses,
    and the rest of its audits. Its settings are lint/actions/zizmor.yml.

    With a GitHub token it also asks GitHub whether each pinned commit belongs to its
    action's repo, and whether an action has a known advisory. It takes GH_TOKEN where that
    is set, as the shared docs.yml workflow sets it, and otherwise gh's own sign-in. With
    neither, those audits are left out, and it says so.

    zizmor runs through uv (uvx), at the version given. docs.yml runs this, as
    `task shared:docs:check` does.

.PARAMETER Path
    The project. Defaults to the current folder.

.PARAMETER Version
    The zizmor release.

.EXAMPLE
    pwsh shared/repo/Invoke-WorkflowAudit.ps1 -Version 1.33.1
#>
[CmdletBinding()]
param(
    [string] $Path = '.',
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string] $Version
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$folder = Join-Path -Path $Path -ChildPath '.github'
if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
    Write-Output "$Path has no .github folder, so there is nothing for zizmor to audit."
    return
}
if (-not (Get-Command uvx -ErrorAction SilentlyContinue)) {
    throw 'uvx is not on PATH: zizmor runs through uv. Install uv (https://docs.astral.sh/uv/) and try again.'
}

$token = $env:GH_TOKEN
if (-not $token -and (Get-Command gh -ErrorAction SilentlyContinue)) {
    $token = "$(gh auth token 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0) {
        $token = ''
    }
}
$config = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '../lint/actions/zizmor.yml')).ProviderPath
$arguments = @('--quiet', "zizmor@$Version", '--config', $config, '--no-progress', '--quiet')
if (-not $token) {
    Write-Output 'No GitHub token (GH_TOKEN, or a gh sign-in), so the audits that ask GitHub are left out.'
    $arguments += '--offline'
}
$arguments += $folder

# The token reaches zizmor alone, through its environment.
$saved = $env:GH_TOKEN
try {
    if ($token) {
        $env:GH_TOKEN = $token
    }
    uvx @arguments
    $code = $LASTEXITCODE
} finally {
    $env:GH_TOKEN = $saved
}
# zizmor exits 10 and above when it reports findings, and below that when it couldn't run.
if ($code -ge 10) {
    throw "zizmor found problems in $folder (exit $code): each is listed above, with how to fix it."
}
if ($code -ne 0) {
    throw "zizmor $Version couldn't audit $folder (exit $code)."
}
