#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Fails when a project's shared workflow refs don't name the release its submodule
    holds, or the submodule isn't on that release's commit.

.DESCRIPTION
    Every `uses: jwill89/shared-tooling/.github/workflows/...@<ref>` in the project's
    workflows must be v<VERSION>, where VERSION is the submodule's own file, and the
    submodule must be checked out at that tag's commit: one moved past a release keeps the
    release's VERSION, so the file alone would pass it. Otherwise CI would run one release's
    workflow against another's scripts. The shared docs.yml workflow runs this;
    `task shared:update` keeps them together.

    The tag's commit is read from the submodule's origin, since CI's submodule checkout
    fetches no tags. When origin can't be reached, the submodule's own copy of the tag is
    used, with a warning; with neither, the check fails.

    A repo that calls no shared workflow has nothing the submodule must match, so nothing
    is compared. shared-tooling itself is one: it calls its own workflows by path, and its
    HEAD moves past the last tag between releases.

.PARAMETER Path
    The project. Defaults to the current folder.

.PARAMETER Shared
    Where the submodule sits: a path from the project, or a full path. shared-tooling's
    own checks pass `.`, since the repo is its own shared folder.

.EXAMPLE
    pwsh shared/repo/Test-SharedVersion.ps1
#>
[CmdletBinding()]
param(
    [string] $Path = '.',
    [string] $Shared = 'shared'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Import-Module (Join-Path $PSScriptRoot 'Utf8Output.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Version.psm1') -Force

# The commit a tag names, read from the repo's origin, or from its own tags when origin
# can't be reached; $null when origin answers without it.
function Get-TagCommit {
    param([string] $Repo, [string] $Tag, [string] $Name)
    try {
        $lines = @(Get-GitOutput -Path $Repo -Argument 'ls-remote', 'origin', "refs/tags/$Tag", "refs/tags/$Tag^{}")
    } catch {
        $local = @(Get-GitOutput -Path $Repo -Argument 'tag', '--list', $Tag)
        if (-not $local) {
            throw "Can't read $Tag's commit: $Name's origin didn't answer ($_), and $Name has no copy of the tag."
        }
        Write-Warning "$Name's origin didn't answer ($_); checking against $Name's own copy of $Tag."
        return Get-GitOutput -Path $Repo -Argument 'rev-parse', "refs/tags/$Tag^{commit}"
    }
    $found = @{}
    foreach ($line in $lines) {
        $commit, $ref = $line -split '\s+', 2
        $found[$ref] = $commit
    }
    # An annotated tag's commit is on its peeled line, a lightweight tag's on its own.
    $found["refs/tags/$Tag^{}"] ?? $found["refs/tags/$Tag"]
}

$project = (Resolve-Path -LiteralPath $Path).ProviderPath
# A full path, as the shared task passes it, is named from the project in the messages.
if ([IO.Path]::IsPathRooted($Shared)) {
    $Shared = [IO.Path]::GetRelativePath($project, [IO.Path]::GetFullPath($Shared)) -replace '\\', '/'
}
$sharedPath = Join-Path $project $Shared
$versionFile = Join-Path $sharedPath 'VERSION'
if (-not (Test-Path -LiteralPath $versionFile)) {
    throw "No shared-tooling VERSION at $(Join-Path -Path $Path -ChildPath $Shared -AdditionalChildPath 'VERSION')."
}
$tag = 'v' + (Get-Content -Raw -LiteralPath $versionFile).Trim()

$refs = @(Get-SharedWorkflowRef -Path (Join-Path $project '.github/workflows'))
if (-not $refs) {
    if ($Shared -eq '.') {
        Write-Output "This is shared-tooling itself, at $tag by its VERSION; it calls its own workflows by path, so there are no refs to check."
    } else {
        Write-Output "No shared workflows called, so nothing has to match $Shared ($tag by its VERSION)."
    }
    exit 0
}

$problems = 0
foreach ($ref in $refs | Where-Object Ref -CNE $tag) {
    Write-Output "$($ref.File):$($ref.Line) calls $($ref.Workflow)@$($ref.Ref), but $Shared is at $tag."
    $problems++
}

$head = Get-GitOutput -Path $sharedPath -Argument 'rev-parse', 'HEAD'
$tagCommit = Get-TagCommit -Repo $sharedPath -Tag $tag -Name $Shared
if (-not $tagCommit) {
    Write-Output "$Shared's VERSION says $tag, but its origin has no such tag, so $Shared is on no release."
    $problems++
} elseif ($head -ne $tagCommit) {
    Write-Output "$Shared is at commit $($head.Substring(0, 7)), not at $tag's $($tagCommit.Substring(0, 7)), though its VERSION says $tag."
    $problems++
}

if ($problems) {
    Write-Output "Run ``task shared:update -- $tag`` (or the release you mean), and commit the result."
    exit 1
}
Write-Output "$($refs.Count) shared workflow refs match $Shared, on $tag's commit."
